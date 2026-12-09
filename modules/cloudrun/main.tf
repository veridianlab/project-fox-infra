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

# allUsers invoker, on by default (allow_unauthenticated defaults to true,
# preserving unconditional public access). A global external LB invoking
# through a serverless NEG cannot present an invoker identity to Cloud Run,
# so allUsers is required for services fronted by one; ingress
# (INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER), not this IAM member, is the
# boundary that closes the direct *.run.app door. Setting false opts into
# authenticated-only invocation, paired with that ingress. Explicit
# per-identity grants (e.g. the Cloud Scheduler service account's
# roles/run.invoker member) are separate IAM member resources in the
# consumer config and are unaffected by this count.
resource "google_cloud_run_service_iam_member" "public_access" {
  count = var.allow_unauthenticated ? 1 : 0

  project  = var.project_id
  service  = google_cloud_run_v2_service.default.name
  location = var.region
  role     = "roles/run.invoker"
  member   = "allUsers"
}
