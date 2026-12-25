#!/usr/bin/env bash
# =============================================================================
# validate.sh — full local validation: Terraform (fmt/validate/tests),
# config-sync GitOps checks, YAML structural checks, and script syntax.
# Read-only; no GCP contact (tests use a mocked provider).
# =============================================================================
set -euo pipefail
cd "$(dirname "$0")/.."

fail=0
step() { echo; echo "==> $1"; }

step "Terraform: fmt check"
terraform -chdir=terraform fmt -check -recursive . || fail=1

step "Terraform: init (offline) + validate"
terraform -chdir=terraform init -input=false >/dev/null 2>&1 || { echo "init failed"; fail=1; }
terraform -chdir=terraform validate || fail=1

step "Terraform: module tests (mocked provider — no GCP contact)"
for module in networking gke fleet security service-mesh config-management observability; do
  # terraform test requires init inside each module dir (provider download +
  # lock file) — the root init does NOT cover standalone module runs.
  terraform -chdir="terraform/modules/$module" init -input=false >/dev/null 2>&1
  terraform -chdir="terraform/modules/$module" test 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'Success!|Failure!' || fail=1
done

step "Terraform: root tests"
terraform -chdir=terraform test 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'Success!|Failure!' || fail=1

step "Config Sync: selector validation"
python3 scripts/validate-config-sync.py || fail=1

step "WIF: OIDC claim fixture matching (Stage 11 trust semantics)"
python3 scripts/test-wif-matching.py || fail=1

step "Kubernetes manifests: YAML structural validation (ruby)"
ruby -ryaml -e '
ok = 0; failed = 0
Dir.glob("config-sync/namespaces/*/*.yaml").sort.each do |f|
  begin
    YAML.load_stream(File.read(f)).each do |d|
      next if d.nil? || d.empty?
      raise "no apiVersion/kind" unless d["apiVersion"] && d["kind"]
      raise "no metadata.name" unless d.dig("metadata", "name")
    end
    ok += 1
  rescue => e
    puts "FAIL #{f}: #{e.message}"; failed += 1
  end
end
puts "YAML: #{ok} valid, #{failed} invalid"
exit(failed.zero? ? 0 : 1)
' || fail=1

step "Scripts: bash syntax"
for script in scripts/*.sh; do
  bash -n "$script" && echo "  OK $script" || { echo "  FAIL $script"; fail=1; }
done

echo
if [[ $fail -eq 1 ]]; then
  echo "RESULT: validation FAILED"; exit 1
fi
echo "RESULT: all validation PASSED"
