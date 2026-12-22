# Load Balancer + Cloud Armor Module

Global external HTTPS Load Balancer with a Cloud Armor policy fronting a Cloud Run service.

## Features

- Global external HTTPS LB with a reserved static IPv4 address
- Serverless NEG pointing at a Cloud Run service
- Optional API routing: a second serverless NEG + backend service behind a `/api/*` path matcher on the same URL map, guarded by the SAME Cloud Armor policy — one IP allow-list, both doors
- Cloud Armor policy: default deny 403 (allow rules are managed by the application at runtime)
- Google-managed SSL certificate (multi-domain / SAN supported)
- Backend service logging at 100% sample rate (denied and allowed requests show up in Logs Explorer)

## How It Works

1. Client hits `https://<domain>/` → DNS resolves to the LB's static IP.
2. Global forwarding rule (port 443) → target HTTPS proxy → URL map → backend service.
3. Cloud Armor evaluates the source IP against the policy rules. The Terraform-managed baseline is default-deny only (GCP implicit rule); the application populates allow rules at runtime via the IP whitelist sync. Until the app has synced at least one allow rule after apply, all traffic is denied with 403.
4. Allowed requests forward via the serverless NEG to Cloud Run.
5. When `api_backend` is set, requests to `/api/*` are routed by a path matcher to a second backend service (serverless NEG → API Cloud Run service) that carries the SAME Cloud Armor policy — so the IP allow-list guards the API as well as the frontend. Everything else falls through to the frontend backend service (the path matcher's `default_service`, unchanged from today's URL-map default).
6. Cloud Run is set to `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` so the `*.run.app` URL can't be used to bypass the LB.

## Usage

```hcl
module "api_lb" {
  source = "git::https://github.com/veridianlab/project-fox-infra.git//modules/lb-cloud-armor?ref=v2.2.0"

  project_id  = "project-fox-staging"
  region      = "asia-southeast1"
  lb_name     = "lynx-haven-lb-staging"
  environment = "staging"

  cloudrun_service_name     = module.backend_service.service_name
  cloudrun_service_location = module.backend_service.service_location

  domains = ["api.staging.example.com"]
}

output "lb_ip" {
  value = module.api_lb.lb_ip_address
}
```

With the API routed through the same LB + Cloud Armor policy (`/api/*` → API backend service; the frontend stays the default service):

```hcl
module "api_lb" {
  source = "git::https://github.com/veridianlab/project-fox-infra.git//modules/lb-cloud-armor?ref=v2.2.0"

  # ... as above ...

  api_backend = {
    cloudrun_service_name     = module.backend_api.service_name
    cloudrun_service_location = module.backend_api.service_location
  }
}
```

Pair with Cloud Run:

```hcl
module "backend_service" {
  source = "git::https://github.com/veridianlab/project-fox-infra.git//modules/cloudrun?ref=v2.2.0"

  # ...
  ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"
}
```

## Inputs

| Name                      | Description                                    | Type           | Default | Required |
| ------------------------- | ---------------------------------------------- | -------------- | ------- | -------- |
| project_id                | GCP project ID                                 | `string`       | -       | yes      |
| region                    | GCP region (parity only; not used by global LB resources) | `string` | -       | yes      |
| lb_name                   | Name prefix for all LB resources               | `string`       | -       | yes      |
| environment               | Environment name                               | `string`       | -       | yes      |
| cloudrun_service_name     | Name of the Cloud Run service behind the LB   | `string`       | -       | yes      |
| cloudrun_service_location | Region of the Cloud Run service (NEG region)   | `string`       | -       | yes      |
| domains                   | Domains for the managed SSL cert (1-100 SANs)  | `list(string)` | -       | yes      |
| bootstrap_allow_ranges    | Transitional allow-list for zero-downtime migration to app-managed rules. Terraform auto-removes the rule when cleared. | `list(string)` | `[]`    | no       |
| api_backend               | Optional API Cloud Run service (`cloudrun_service_name`, `cloudrun_service_location`) routed via a `/api/*` path matcher with the SAME Cloud Armor policy. `null` keeps the frontend-only resource set unchanged. Values must be known at plan time — pass literals or the `cloudrun` module's `service_name`/`service_location` outputs, not values derived from `id`/`uri`. | `object({cloudrun_service_name, cloudrun_service_location})` | `null` | no |

## Outputs

| Name                 | Description                                     |
| -------------------- | ----------------------------------------------- |
| lb_ip_address        | Static IPv4 address — point DNS A records here |
| backend_service_id   | ID of the backend service                       |
| api_backend_service_id | ID of the API backend service behind the `/api/*` path matcher (null when `api_backend` is unset) |
| security_policy_id   | ID of the Cloud Armor security policy           |
| security_policy_name | Name of the Cloud Armor security policy         |
| ssl_certificate_id   | ID of the Google-managed SSL certificate        |
| url_map_id           | ID of the URL map                               |

## Notes

1. **DNS must be in place before the cert activates.** Google-managed certs only provision after the cert's domains resolve to this LB's IP. Expect 15–60 minutes after DNS is live (sometimes up to 24h). Check status with `gcloud compute ssl-certificates describe <name>`.
2. **Restrict Cloud Run ingress.** The IP allowlist is only enforced for traffic through the LB. If Cloud Run ingress stays `INGRESS_TRAFFIC_ALL`, clients can hit `https://<service>-<hash>-<region>.run.app` directly and bypass Cloud Armor entirely. Set `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` on the cloudrun module.
3. **Allow rules are managed by the application.** The Cloud Armor policy deployed here contains only the default deny rule. IP allow rules are added and managed by the application at runtime, not via Terraform.
4. **Default deny rule.** A standalone `google_compute_security_policy_rule` resource enforces `deny(403)` at priority 2147483647. This resource is independent of the parent policy's `ignore_changes = [rule]`, so Terraform will create and drift-correct it on every plan. No manual gcloud step is needed.
5. **Drift monitoring.** Because `ignore_changes = [rule]` suppresses drift detection for inline rules, consider a Cloud Monitoring alert on security policy mutations (`log filter: resource.type="gce_security_policy"`). The standalone default-deny and bootstrap resources are tracked normally; this alert covers any unexpected changes to app-managed rules at priorities 1000+.
6. **Changing `domains` recreates the cert.** The cert name carries a `random_id` suffix keyed on the domain list, and the resource uses `create_before_destroy`, so the new cert is provisioned before the old one is removed. Expect a fresh provisioning wait whenever domains change.
7. **Cost.** Global LB, static IP, and Cloud Armor all have ongoing costs — see GCP pricing pages.
8. **Breaking change (v1.2.0).** The `allowed_ip_ranges` variable has been removed. IP allowlisting is now handled entirely by the application at runtime. If upgrading from a previous version, remove `allowed_ip_ranges` from your module block and migrate any static IPs to the application's IP whitelist settings page.
9. **The Armor policy guards both doors (v2.2.0).** When `api_backend` is set, the `/api/*` path matcher routes to a second backend service that carries the SAME Cloud Armor policy — the IP allow-list covers the API, not just static assets. No new forwarding rule, certificate, or IP is created; only the URL map gains a path matcher and a free second backend service/NEG are added. The allow-list guards the API door only once the API service's direct `*.run.app` door is closed with `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` (see note 10). Note what that ingress value does *not* close: it still admits requests originating inside the project's VPC / a VPC-SC perimeter, and those bypass the LB and this policy entirely — so the allow-list governs public callers, not in-VPC ones.
10. **Apply ordering matters.** Add and verify the `/api/*` route BEFORE closing the API's direct door (switching the API service to `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` in the `cloudrun` module). Otherwise the API goes dark mid-apply. The staging rehearsal gate — meaningful only at/after the ingress flip, since before it the checks pass trivially — asserts: (i) `/api/*` through the LB works, (ii) the backend's direct `*.run.app` URL is no longer served from the public internet, (iii) Cloud Scheduler token warming still succeeds, (iv) the in-VPC bypass is measured once — the `tailscale-exit-node` VM runs in the production project's VPC and dev traffic (superuser sessions included) egresses through it, so test after the flip whether that VM can still reach the backend's `*.run.app` URL directly; if it can, that path is *not* covered by the IP allow-list (same-project traffic reaches Cloud Run without traversing the LB or this policy), and in-VPC reach needs its own control before production.
11. **Authenticated API callers (keep Cloud Scheduler on the direct `*.run.app` URL).** Per-identity `roles/run.invoker` grants (e.g. Cloud Scheduler's service account) are separate IAM members on the same policy and stay untouched by the module's `allUsers` member. The ingress flip does **not** break that path, so leave the Scheduler job targeting the service's direct `*.run.app` URL and confirm once in staging after the flip. Doc basis: Cloud Run's ingress reference (`cloud.google.com/run/docs/securing/ingress`) lists Cloud Scheduler among the Google Cloud products whose requests are admitted by the "Internal" setting "if they're in the same project or VPC Service Controls perimeter as your Cloud Run service and if they're using the default `run.app` URL and not a custom domain" — those requests "stay within the Google network, even if they access your service at the `run.app` URL" — and `INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER` ("Internal and Cloud Load Balancing") "allows requests from the resources allowed by the more restrictive 'internal' setting" plus the external ALB. Two conditions must hold for that to stay true: the OIDC/`roles/run.invoker` grant stays intact, and the service keeps its default `run.app` URL — disabling it (`default_uri_disabled` / `--no-default-url`) is documented on that same page to stop Cloud Scheduler (and other default-URL callers) from working. **Do not retarget Scheduler at the LB.** The Armor policy is default-deny and Scheduler's egress addresses are not on the application-managed allow-list, so LB-routed warm-up calls would be denied 403 — the LB is the door for allow-listed humans, not for first-party scheduled traffic.

### Migration from v1.1.x to v1.2.0

Use `bootstrap_allow_ranges` for a zero-downtime transition:

```hcl
# Step 1: Add the bootstrap variable with your current CIDRs
module "api_lb" {
  source = "git::https://github.com/veridianlab/project-fox-infra.git//modules/lb-cloud-armor?ref=v1.2.0"

  # ... other variables ...

  bootstrap_allow_ranges = ["203.0.113.10/32", "198.51.100.0/24"]  # your current IPs
}
```

Apply, then deploy the application with the runtime IP whitelist sync enabled. Verify rules exist:

```bash
gcloud compute security-policies describe <POLICY_NAME>
```

Once the app has synced its allow rules, set `bootstrap_allow_ranges = []` and apply again. The bootstrap rule is a standalone `google_compute_security_policy_rule` resource, so Terraform will remove it automatically when the list is cleared.
