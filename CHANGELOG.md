# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [2.2.0] - 2026-12-09

Route the API through the same LB + Cloud Armor policy (project-fox-infra#6): the Cloud Armor IP allow-list now guards both the frontend and the backend API instead of static assets only.

### Breaking Changes

- **`modules/cloudrun` now requires Terraform >= 1.9** (new `modules/cloudrun/versions.tf`). The `allow_unauthenticated` validation reads `var.ingress`, and cross-variable validation is a Terraform 1.9 feature — on 1.0–1.8 the module fails at `terraform init` with `Unsupported Terraform Core version`. Raise the consumer root's `required_version` to `>= 1.9` (the generic snippets in `QUICKSTART.md` and `MIGRATION.md` still say `>= 1.0`). The module also now declares `hashicorp/google >= 5.0`; raise any root still pinned to 4.x.

### Added

- `api_backend` optional input in `lb-cloud-armor` module (`cloudrun_service_name`, `cloudrun_service_location`). When set: a second serverless NEG and a second backend service carrying the SAME Cloud Armor policy are created, and the URL map gains a `/api/*` path matcher routing to the API backend service. `default_service` stays the frontend backend service. With the default `null`, the module produces exactly the same resources as before (no diff for frontend-only consumers). No new forwarding rule, certificate, or IP — only existing objects are reused.
- `allow_unauthenticated` variable in `cloudrun` module (default `true` — today's behavior) guarding the `allUsers` `roles/run.invoker` IAM member with `count`. Setting it `false` opts into authenticated-only invocation; explicit per-identity grants (e.g. Cloud Scheduler's service account) are separate IAM members and are unaffected.
- Validation in `cloudrun` module: `allow_unauthenticated = false` requires `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` so an authenticated-only service can't sit on open ingress. Requires Terraform >= 1.9 (cross-variable validation).

### Changed

- `google_cloud_run_service_iam_member.public_access` in `modules/cloudrun` is now created with `count`, so its address becomes `...public_access[0]` while `allow_unauthenticated` stays at its default `true`. Terraform migrates the pre-existing un-keyed object automatically: the plan reads `# ... has moved to ...public_access[0]` with **0 to add, 0 to change, 0 to destroy** (verified on Terraform 1.9.8), so the `allUsers` binding is not revoked and no `moved` block or `terraform state mv` is needed. The resource's content is unchanged.

### Consumers / apply order (gated)

- lynx-haven environment wiring (separate PR): backend module call gains `ingress = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"` and the LB `api_backend` wiring — the backend keeps its `allUsers` invoker (required for external-LB serverless-NEG backends), and the ingress flip closes the direct `*.run.app` door so every request must traverse the LB + Armor policy. Staging rehearsal gate, meaningful only at/after the ingress flip (before it the checks pass trivially): (i) `/api/*` through the LB works, (ii) the backend's direct `*.run.app` URL is no longer served from the public internet, (iii) Cloud Scheduler token warming still succeeds — the Scheduler job stays on the service's direct `*.run.app` URL and is not retargeted to the LB (Cloud Run's internal ingress modes admit same-project Scheduler calls; the default-deny Armor policy would 403 them — see `modules/lb-cloud-armor/README.md` note 11), and (iv) the in-VPC bypass is measured once: the `tailscale-exit-node` VM lives in the production project's VPC and dev traffic (superuser sessions included) egresses through it, so test whether that VM can still reach the backend's `*.run.app` URL directly after the flip — if it can, that path is not covered by the IP allow-list. Rehearsal first; production only after the deploy hold is lifted.
- project-fox-fe (separate PR): deploy workflows point `VITE_API_BASE_URL` at the LB origin; FE module calls keep the default `allow_unauthenticated = true` (external-LB serverless NEG requires `allUsers`).

## [1.2.0] - 2026-05-29

### Breaking Changes

- **Removed `allowed_ip_ranges` variable from `lb-cloud-armor` module.** IP allowlisting is no longer managed via Terraform. The Cloud Armor policy deployed by this module contains only the default-deny rule. IP allow rules are now populated at runtime by the application's IP whitelist sync. Until the application has synced at least one allow rule after `terraform apply`, all inbound traffic will be denied with a 403. If upgrading from a previous version, remove `allowed_ip_ranges` from your module block and migrate any static IPs to the application's IP whitelist configuration.

### Added

- `bootstrap_allow_ranges` variable in `lb-cloud-armor` module for zero-downtime migration from Terraform-managed to app-managed IP rules.
- `lifecycle { ignore_changes = [rule] }` on Cloud Armor policy to prevent Terraform from removing runtime-managed allow rules.
- Standalone `google_compute_security_policy_rule` resources for default-deny enforcement (`default_deny`) and bootstrap allow rules (`bootstrap_allow`), ensuring drift-correction independent of `ignore_changes`.
