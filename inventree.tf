# InvenTree on a single Compute Engine VM (Container-Optimized OS) running the
# Docker-in-Docker image built from ../inventree/compose (see publish.sh there).
#
# Traffic: Internet -> VM static IP :80/:443 -> container -> Caddy (Let's Encrypt cert)
# No load balancer: Caddy obtains and renews the certificate itself and stores it
# on the data disk (inventree-data/caddy), so it survives VM recreation.
#
# Remember:
# Get the VM static IP from the "inventree_ip" output:
#   terraform output inventree_ip
# Add an A record on the DNS:  gsb (pro) / gsb-stg (stg)  ->  <vm_ip>
# The check:
#   dig gsb.pais.tv +short
# Caddy keeps retrying the certificate until the DNS points to the VM.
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

  # Boot disk size in GB. 10 GB is the COS minimum. It only holds the OS and
  # Docker images (~0.5 GB outer image + ~3 GB inner images); data lives on the
  # data disk. GCE disks cannot shrink, so changing this recreates the VM (see
  # terraform_data.inventree_boot_disk). That is safe: the data disk and the
  # static IP are separate resources.
  inventree_boot_disk_size = 30

  # .env consumed by docker-compose inside the container (mounted at /app/.env)
  inventree_env = <<-EOT
    COMPOSE_PROJECT_NAME=inventree
    INVENTREE_TAG=stable
    INVENTREE_SITE_URL="https://${local.inventree_domain}"
    INVENTREE_PROXY_ADDRESS="${local.inventree_domain}"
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

    # COS guest firewall drops everything except 22 by default: open 80 and 443
    for port in 22 80 443; do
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
    # Retry: on a fresh VM the SA's logging.logWriter role may not have
    # propagated yet, and the gcplogs driver then refuses to start the container.
    for attempt in $(seq 1 30); do
      docker rm -f inventree 2>/dev/null || true
      docker run \
        --name=inventree \
        --detach \
        --privileged \
        --restart=on-failure \
        --log-driver=gcplogs \
        --publish 80:80 \
        --publish 443:443 \
        --volume $CONF/.env:/app/.env:ro \
        --volume $MNT/data:/app/inventree-data \
        --volume inventree-docker:/var/lib/docker \
        ${var.inventree_image} && break
      echo "docker run failed (attempt $attempt), retrying in 20s"
      sleep 20
    done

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

# Static IP so the DNS A record never changes
resource "google_compute_address" "inventree" {
  name   = "${var.environment}-inventree-vm-ip"
  region = var.region
}

resource "google_compute_firewall" "inventree_web" {
  name    = "${var.environment}-inventree-web"
  network = "default"

  allow {
    protocol = "tcp"
    # 80 is needed by Let's Encrypt (HTTP-01 challenge) and redirects to 443
    ports = ["80", "443"]
  }

  source_ranges = ["0.0.0.0/0"]
  target_tags   = ["inventree-server"]
}

# Changing the boot disk size changes this resource, which replaces the VM
# (via replace_triggered_by) instead of trying an in-place resize, which GCE
# rejects when the new size is smaller.
resource "terraform_data" "inventree_boot_disk" {
  input = local.inventree_boot_disk_size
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
      size  = local.inventree_boot_disk_size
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
    access_config {
      nat_ip       = google_compute_address.inventree.address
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

  lifecycle {
    replace_triggered_by = [terraform_data.inventree_boot_disk]
  }
}

# Configure at:
# https://admin.google.com/ac/domains/manage
# Seleccionar "Ver detalles" y Iniciar sesión en la consola de DNS
output "inventree_ip" {
  description = "Create the DNS A record gsb / gsb-stg pointing to this IP"
  value       = google_compute_address.inventree.address
}
