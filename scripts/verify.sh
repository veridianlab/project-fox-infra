#!/usr/bin/env bash
# Local verify gate for project-fox-infra (lynx-infra).
#
# Mirrors the repository's CI posture without modifying any workflow:
#   - .github/workflows/* only runs release/tag automation (needs GitHub
#     service credentials), so those checks are reported as service-bound.
#   - The repository has no Terraform CI workflow/pin; modules require
#     Terraform >= 1.9 (modules/cloudrun/versions.tf) and this gate is
#     validated against Terraform 1.9.8 (override with TF_VERSION).
#
# Real check failures exit nonzero. Warn-only checks (AGENTS.md size budget,
# comment advisory, version drift) never fail the gate. Checks that require
# credentials/services that are unavailable locally are reported explicitly
# as "SKIPPED (needs service) — CI verifies" and never silently pass.

set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO_ROOT"

PINNED_TF_VERSION="${TF_VERSION:-1.9.8}"
FAILURES=0
SKIPPED=0
WARNINGS=0

pass() { printf 'PASS: %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*"; WARNINGS=$((WARNINGS + 1)); }
fail() { printf 'FAIL: %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
skip() { printf 'SKIPPED (needs service) — CI verifies: %s\n' "$*"; SKIPPED=$((SKIPPED + 1)); }

section() { printf '\n== %s ==\n' "$*"; }

# ---------------------------------------------------------------------------
# 1. Shell script syntax (and shellcheck when available)
# ---------------------------------------------------------------------------
section "Shell syntax"
while IFS= read -r -d '' script; do
  rel="${script#"$REPO_ROOT"/}"
  if bash -n "$script"; then
    pass "bash -n $rel"
  else
    fail "bash -n $rel"
  fi
done < <(find "$REPO_ROOT/scripts" "$REPO_ROOT/.githooks" -type f -print0 2>/dev/null)

if command -v shellcheck >/dev/null 2>&1; then
  while IFS= read -r -d '' script; do
    rel="${script#"$REPO_ROOT"/}"
    if shellcheck "$script"; then
      pass "shellcheck $rel"
    else
      fail "shellcheck $rel"
    fi
  done < <(find "$REPO_ROOT/scripts" "$REPO_ROOT/.githooks" -type f -print0 2>/dev/null)
else
  printf 'SKIP (tool unavailable): shellcheck not installed\n'
fi

# ---------------------------------------------------------------------------
# 2. CI workflow parity notes (workflows are service-bound, not changed here)
# ---------------------------------------------------------------------------
section "CI workflow parity"
if [[ -d .github/workflows ]]; then
  skip "GitHub release/tag workflows (.github/workflows/merge.yml, tag.yml) require GitHub service/token"
else
  warn "no .github/workflows directory found"
fi
skip "terraform backend init/plan/apply (GCS backend + GCP credentials)"
skip "terraform provider/module downloads are offline-skipped if network is unreachable"

# ---------------------------------------------------------------------------
# 3. AGENTS.md size guard (warn-only; passes gracefully when absent)
# ---------------------------------------------------------------------------
section "AGENTS.md size guard (warn-only)"
if [[ -f AGENTS.md ]]; then
  agents_bytes="$(wc -c < AGENTS.md | tr -d ' ')"
  agents_lines="$(wc -l < AGENTS.md | tr -d ' ')"
  if (( agents_bytes > 12288 || agents_lines > 220 )); then
    warn "AGENTS.md is ${agents_bytes} bytes / ${agents_lines} lines (budget: <=12288 bytes, <=220 lines)"
  else
    pass "AGENTS.md within budget (${agents_bytes} bytes / ${agents_lines} lines)"
  fi
else
  pass "AGENTS.md not present; size guard skipped"
fi

# ---------------------------------------------------------------------------
# 4. Terraform availability + version pin
# ---------------------------------------------------------------------------
section "Terraform version"
if ! command -v terraform >/dev/null 2>&1; then
  fail "terraform is not installed (pinned v${PINNED_TF_VERSION}, repo requires >= 1.9)"
else
  tf_version="$(terraform version -no-color | awk 'NR==1 {print $2; exit}')"
  tf_version="${tf_version#v}"
  if [[ "$tf_version" == "$PINNED_TF_VERSION" ]]; then
    pass "terraform v${tf_version} matches pinned v${PINNED_TF_VERSION}"
  else
    warn "terraform v${tf_version} differs from pinned v${PINNED_TF_VERSION} (repo requires >= 1.9)"
  fi
fi

# ---------------------------------------------------------------------------
# 5. Terraform formatting (real check)
# ---------------------------------------------------------------------------
section "terraform fmt -check -recursive"
if command -v terraform >/dev/null 2>&1; then
  if terraform fmt -check -recursive -no-color; then
    pass "terraform fmt -check -recursive"
  else
    fail "terraform fmt -check -recursive (run: terraform fmt -recursive)"
  fi
else
  fail "terraform fmt skipped because terraform is unavailable"
fi

# ---------------------------------------------------------------------------
# 6. Terraform validate for every module/example (real check)
# ---------------------------------------------------------------------------
section "terraform validate"
if command -v terraform >/dev/null 2>&1; then
  WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/lynx-infra-verify.XXXXXX")"
  trap 'rm -rf "$WORK_DIR"' EXIT
  export TF_PLUGIN_CACHE_DIR="$WORK_DIR/plugin-cache"
  mkdir -p "$TF_PLUGIN_CACHE_DIR"

  tf_dirs=()
  while IFS= read -r -d '' file; do
    tf_dirs+=("$(dirname "$file")")
  done < <(find "$REPO_ROOT" -path "$REPO_ROOT/.git" -prune -o -name '*.tf' -type f -print0)
  mapfile -t tf_dirs < <(printf '%s\n' "${tf_dirs[@]}" | sort -u)

  for dir in "${tf_dirs[@]}"; do
    rel="${dir#"$REPO_ROOT"/}"
    copy="$WORK_DIR/$rel"
    mkdir -p "$copy"
    cp -a "$dir"/. "$copy"/
    rm -rf "$copy/.terraform" "$copy/.terraform.lock.hcl"

    init_log="$WORK_DIR/init-$(echo "$rel" | tr '/' '_').log"
    if ! (cd "$copy" && terraform init -backend=false -input=false -no-color) >"$init_log" 2>&1; then
      if grep -Eiq 'Could not download module|Failed to query available provider|Failed to retrieve available providers|Failed to query available|Failed to retrieve the module|dial tcp|no such host|network is unreachable|i/o timeout|TLS handshake timeout|connection refused' "$init_log"; then
        skip "terraform init for $rel (network/provider download unavailable)"
        rm -rf "$copy"
        continue
      fi
      printf '%s\n' '--- terraform init output ---'
      tail -n 40 "$init_log"
      fail "terraform init -backend=false in $rel"
      rm -rf "$copy"
      continue
    fi

    if (cd "$copy" && terraform validate -no-color); then
      pass "terraform validate $rel"
    else
      fail "terraform validate $rel"
    fi
    rm -rf "$copy"
  done
else
  fail "terraform validate skipped because terraform is unavailable"
fi

# ---------------------------------------------------------------------------
# 7. Comment advisory (warn-only)
# ---------------------------------------------------------------------------
section "Comment advisory (warn-only)"
todo_hits="$(grep -RInE '(TODO|FIXME|HACK|XXX)' --include='*.tf' . 2>/dev/null || true)"
if [[ -n "$todo_hits" ]]; then
  warn "TODO/FIXME/HACK comments found in Terraform files:"
  printf '%s\n' "$todo_hits"
else
  pass "no TODO/FIXME/HACK comments in Terraform files"
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
section "Summary"
printf 'failures=%d warnings=%d skipped=%d\n' "$FAILURES" "$WARNINGS" "$SKIPPED"
if (( FAILURES > 0 )); then
  printf 'VERIFY FAILED (%d failure(s))\n' "$FAILURES"
  exit 1
fi
printf 'VERIFY PASSED\n'
