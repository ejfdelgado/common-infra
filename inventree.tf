# InvenTree on a single Compute Engine VM (Container-Optimized OS) running the
# Docker-in-Docker image built from ../inventree/compose (see publish.sh there).
#
# Traffic: HTTPS LB (managed cert) -> instance group -> VM:80 -> container:80 (Caddy)
#
# Remember:
# Get the Load Balancer frontend IP from the "inventree_lb_ip" output:
#   terraform output inventree_lb_ip
# Add an A record on the DNS:  gsb (pro) / gsb-stg (stg)  ->  <frontend_ip>
# The check:
#   dig gsb.pais.tv +short
# The managed certificate stays PROVISIONING until the DNS points to the LB.
#
# Required secrets in ../common-secrets/pro.json:
#   "inventree": {
#     "db_password": "...",
#     "admin_user": "...", "admin_password": "...", "admin_email": "..."
#   }
# Values must not contain single quotes (') because they are written quoted into the .env file.

locals {
  inventree_domain = var.environment == "pro" ? "gsb.pais.tv" : "gsb-stg.pais.tv"

  # Device name of the data disk -> /dev/disk/by-id/google-<name> inside the VM
  inventree_data_device = "inventree-data"

  # .env consumed by docker-compose inside the container (mounted at /app/.env)
  inventree_env = <<-EOT
    COMPOSE_PROJECT_NAME=inventree
    INVENTREE_TAG=stable
    INVENTREE_SITE_URL="https://${local.inventree_domain}"
    INVENTREE_PROXY_ADDRESS=":80"
    INVENTREE_WEB_PORT=8000
    INVENTREE_USE_X_FORWARDED_HOST=True
    INVENTREE_USE_X_FORWARDED_PORT=True
    INVENTREE_USE_X_FORWARDED_PROTO=True
    INVENTREE_EXT_VOLUME=./inventree-data
    INVENTREE_LOG_LEVEL=WARNING
    INVENTREE_PLUGINS_ENABLED=True
    INVENTREE_AUTO_UPDATE=True
    INVENTREE_ADMIN_USER='${local.secrets.inventree.admin_user}'
    INVENTREE_ADMIN_PASSWORD='${local.secrets.inventree.admin_password}'
    INVENTREE_ADMIN_EMAIL='${local.secrets.inventree.admin_email}'
    INVENTREE_DB_ENGINE=postgresql
    INVENTREE_DB_NAME=inventree
    INVENTREE_DB_HOST=inventree-db
    INVENTREE_DB_PORT=5432
    INVENTREE_DB_USER=pguser
    INVENTREE_DB_PASSWORD='${local.secrets.inventree.db_password}'
    INVENTREE_CACHE_ENABLED=True
    INVENTREE_CACHE_HOST=inventree-cache
    INVENTREE_CACHE_PORT=6379
    INVENTREE_GUNICORN_TIMEOUT=90
  EOT

  # Runs on every boot
  inventree_startup_script = <<-EOT
    #!/bin/bash

    # COS guest firewall drops everything except 22 by default: open port 80
    for port in 22 80; do
      iptables -C INPUT -p tcp --dport $port -j ACCEPT 2>/dev/null || \
        iptables -A INPUT -p tcp --dport $port -j ACCEPT
    done

    # Mount the independent data disk (format only the first time)
    DEV=/dev/disk/by-id/google-${local.inventree_data_device}
    MNT=/mnt/disks/inventree
    until [ -e $DEV ]; do sleep 1; done
    if ! blkid $DEV >/dev/null 2>&1; then
      mkfs.ext4 -m 0 -E lazy_itable_init=0,lazy_journal_init=0,discard $DEV
    fi
    mkdir -p $MNT
    mountpoint -q $MNT || mount -o discard,defaults $DEV $MNT
    mkdir -p $MNT/data

    # Write the compose .env (base64 avoids any shell quoting issue)
    CONF=/mnt/stateful_partition/inventree
    mkdir -p $CONF
    echo '${base64encode(local.inventree_env)}' | base64 -d > $CONF/.env
    chmod 600 $CONF/.env

    # Wait for the Docker daemon
    until docker info &>/dev/null; do sleep 1; done

    # HOME=/root is read-only on COS; redirect to writable partition for docker config
    export HOME=/mnt/stateful_partition
    mkdir -p $HOME/.docker
    docker-credential-gcr configure-docker --registries us-central1-docker.pkg.dev || true

    docker pull ${var.inventree_image}
    docker rm -f inventree 2>/dev/null || true

    # --restart=on-failure (not always): on reboot Docker must NOT start the
    # container before this script has mounted the data disk.
    docker run \
      --name=inventree \
      --detach \
      --privileged \
      --restart=on-failure \
      --log-driver=gcplogs \
      --publish 80:80 \
      --volume $CONF/.env:/app/.env:ro \
      --volume $MNT/data:/app/inventree-data \
      --volume inventree-docker:/var/lib/docker \
      ${var.inventree_image}

    # Remove old outer images (the running one is in use and is kept)
    docker image prune -af || true
  EOT
}

# ---------------------------------------------------------------------------
# Service account
# ---------------------------------------------------------------------------

resource "google_service_account" "inventree" {
  account_id   = "${var.environment}-inventree-sa"
  display_name = "InvenTree VM Service Account"
}

resource "google_project_iam_member" "inventree_sa_roles" {
  for_each = toset([
    "roles/logging.logWriter",
    "roles/monitoring.metricWriter",
    "roles/artifactregistry.reader",
  ])

  project = var.project_name
  role    = each.value
  member  = "serviceAccount:${google_service_account.inventree.email}"
}

# ---------------------------------------------------------------------------
# Independent data disk (survives VM recreation)
# ---------------------------------------------------------------------------

resource "google_compute_disk" "inventree_data" {
  name = "${var.environment}-inventree-data"
  type = "pd-balanced"
  size = 10
  zone = var.zone

  labels = {
    environment = var.environment
    application = "inventree"
    managed-by  = "terraform"
  }
}

# ---------------------------------------------------------------------------
# VM
# ---------------------------------------------------------------------------

resource "google_compute_firewall" "inventree_lb" {
  name    = "${var.environment}-inventree-lb"
  network = "default"

  allow {
    protocol = "tcp"
    ports    = ["80"]
  }

  # Google Cloud Load Balancer + health check ranges only
  source_ranges = ["130.211.0.0/22", "35.191.0.0/16"]
  target_tags   = ["inventree-server"]
}

resource "google_compute_instance" "inventree" {
  name                      = "${var.environment}-inventree"
  machine_type              = var.inventree_machine_type
  zone                      = var.zone
  allow_stopping_for_update = true

  boot_disk {
    auto_delete = true
    device_name = "${var.environment}-inventree"

    initialize_params {
      image = "cos-cloud/cos-stable"
      size  = 30
      type  = "pd-balanced"
    }

    mode = "READ_WRITE"
  }

  attached_disk {
    source      = google_compute_disk.inventree_data.id
    device_name = local.inventree_data_device
    mode        = "READ_WRITE"
  }

  can_ip_forward      = false
  deletion_protection = false
  enable_display      = false

  labels = {
    environment = var.environment
    application = "inventree"
    service     = "${var.environment}-inventree"
    managed-by  = "terraform"
  }

  metadata = {
    google-logging-enabled    = "true"
    google-monitoring-enabled = "true"
    startup-script            = local.inventree_startup_script
  }

  network_interface {
    network = "default"
    # Ephemeral public IP: needed to pull images (no Cloud NAT) and for SSH
    access_config {
      network_tier = "PREMIUM"
    }
    stack_type = "IPV4_ONLY"
  }

  scheduling {
    automatic_restart   = true
    on_host_maintenance = "MIGRATE"
    preemptible         = false
    provisioning_model  = "STANDARD"
  }

  service_account {
    email  = google_service_account.inventree.email
    scopes = ["https://www.googleapis.com/auth/cloud-platform"]
  }

  shielded_instance_config {
    enable_integrity_monitoring = true
    enable_secure_boot          = false
    enable_vtpm                 = true
  }

  tags = [
    "inventree-server",
  ]

  depends_on = [google_project_iam_member.inventree_sa_roles]
}

# ---------------------------------------------------------------------------
# HTTPS Load Balancer
# ---------------------------------------------------------------------------

resource "google_compute_instance_group" "inventree" {
  name      = "${var.environment}-inventree-group"
  zone      = var.zone
  instances = [google_compute_instance.inventree.self_link]

  named_port {
    name = "http"
    port = "80"
  }
}

resource "google_compute_health_check" "inventree" {
  name               = "${var.environment}-inventree-health-check"
  timeout_sec        = 10
  check_interval_sec = 20

  http_health_check {
    # Host must be in Django's ALLOWED_HOSTS (derived from INVENTREE_SITE_URL)
    port         = 80
    host         = local.inventree_domain
    request_path = "/api/system/health/"
  }

  log_config {
    enable = false
  }
}

resource "google_compute_backend_service" "inventree" {
  name        = "${var.environment}-inventree-bksrv"
  protocol    = "HTTP"
  port_name   = "http"
  timeout_sec = 300
  enable_cdn  = false

  backend {
    group = google_compute_instance_group.inventree.self_link
  }

  health_checks = [google_compute_health_check.inventree.self_link]
}

resource "google_compute_url_map" "inventree" {
  name            = "${var.environment}-inventree-map"
  default_service = google_compute_backend_service.inventree.id
}

resource "google_compute_managed_ssl_certificate" "inventree" {
  name = "${var.environment}-inventree-cert"
  managed {
    domains = ["${local.inventree_domain}."]
  }
}

resource "google_compute_target_https_proxy" "inventree" {
  name             = "${var.environment}-inventree-proxy"
  url_map          = google_compute_url_map.inventree.id
  ssl_certificates = [google_compute_managed_ssl_certificate.inventree.id]
}

# Static frontend IP, so the DNS A record never changes
resource "google_compute_global_address" "inventree" {
  name = "${var.environment}-inventree-ip"
}

resource "google_compute_global_forwarding_rule" "inventree_https" {
  name       = "${var.environment}-inventree-https"
  target     = google_compute_target_https_proxy.inventree.id
  ip_address = google_compute_global_address.inventree.id
  port_range = "443"
}

# Port 80: redirect everything to HTTPS
resource "google_compute_url_map" "inventree_http_redirect" {
  name = "${var.environment}-inventree-http-redirect"

  default_url_redirect {
    https_redirect         = true
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
    strip_query            = false
  }
}

resource "google_compute_target_http_proxy" "inventree_http" {
  name    = "${var.environment}-inventree-http"
  url_map = google_compute_url_map.inventree_http_redirect.id
}

resource "google_compute_global_forwarding_rule" "inventree_http" {
  name       = "${var.environment}-inventree-http"
  target     = google_compute_target_http_proxy.inventree_http.id
  ip_address = google_compute_global_address.inventree.id
  port_range = "80"
}

# Configure at:
# https://admin.google.com/ac/domains/manage
# Seleccionar "Ver detalles" y Iniciar sesión en la consola de DNS
output "inventree_lb_ip" {
  description = "Create the DNS A record gsb / gsb-stg pointing to this IP"
  value       = google_compute_global_address.inventree.address
}
