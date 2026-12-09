resource "google_cloud_run_v2_service" "default" {
  name     = var.service_name
  location = var.region
  ingress  = var.ingress

  template {
    service_account = var.service_account_email

    scaling {
      min_instance_count = var.min_instances
      max_instance_count = var.max_instances
    }

    dynamic "vpc_access" {
      for_each = var.vpc_connector_name != null ? [1] : []
      content {
        connector = var.vpc_connector_name
        egress    = var.vpc_egress
      }
    }

    containers {
      image = var.image

      ports {
        container_port = var.port
      }

      resources {
        limits = {
          cpu    = var.cpu_limit
          memory = var.memory_limit
        }
        cpu_idle = var.cpu_idle
      }

      dynamic "env" {
        for_each = var.env_vars
        content {
          name  = env.key
          value = env.value
        }
      }

      dynamic "env" {
        for_each = var.secrets
        content {
          name = env.key
          value_source {
            secret_key_ref {
              secret  = env.value.secret_name
              version = env.value.version
            }
          }
        }
      }
    }
  }

  traffic {
    type    = "TRAFFIC_TARGET_ALLOCATION_TYPE_LATEST"
    percent = 100
  }

  labels = {
    environment = var.environment
    managed-by  = "terraform"
  }
}

# Public access is opt-in. When allow_unauthenticated = true the EXTERNAL_MANAGED
# LB pattern keeps working (the global external LB invokes the service through a
# serverless NEG without an invoker identity, so allUsers is required). When
# false (default), only explicitly granted identities can invoke — e.g. a Cloud
# Scheduler service account's own roles/run.invoker member, which is a separate
# IAM member resource in the consumer config and is unaffected by this count.
resource "google_cloud_run_service_iam_member" "public_access" {
  count = var.allow_unauthenticated ? 1 : 0

  project  = var.project_id
  service  = google_cloud_run_v2_service.default.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}
