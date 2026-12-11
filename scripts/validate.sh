#!/usr/bin/env bash
# Check what Flux will apply:
#   1. every *.sops.yaml file is actually encrypted, and
#   2. every kustomization builds and matches the Kubernetes and CRD schemas,
#   3. every ResourceSet renders to objects that match them too, and
#   4. every Prometheus rule file passes promtool.
# Needs kustomize (or kubectl), kubeconform, the flux-operator CLI and promtool.

set -euo pipefail
cd "$(dirname "$0")/.."

status=0

echo "==> SOPS files"
while IFS= read -r file; do
  if ! grep -q '^sops:' "$file" || ! grep -q 'ENC\[' "$file"; then
    echo "not encrypted: $file" >&2
    status=1
  fi
done < <(find . -name '*.sops.yaml' -not -name .sops.yaml -not -path './.git/*')

build() {
  if command -v kustomize >/dev/null; then kustomize build "$1"; else kubectl kustomize "$1"; fi
}

schemas=(
  -schema-location default
  -schema-location 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'
)

# Encrypted Secrets carry a `sops` block the Secret schema doesn't know.
while IFS= read -r file; do
  dir=$(dirname "$file")
  echo "==> $dir"
  build "$dir" | kubeconform -strict -summary -skip Secret "${schemas[@]}" || status=1
done < <(find . -name kustomization.yaml -not -path './.git/*' | sort)

# kubeconform only sees the ResourceSet itself, not what it generates.
# The tenant ResourceSets read providers from a separate k8s-tenants repo,
# so we render them with sample inputs here.
while IFS= read -r file; do
  echo "==> $file (rendered)"
  args=(-f "$file")
  [[ $file == tenants/tenants.yaml ]] && args+=(--inputs-from-provider tenants/sample-tenant.yaml)
  [[ $file == tenants/tenant-namespaces.yaml ]] && args+=(--inputs-from-provider tenants/sample-namespace.yaml)
  flux-operator build resourceset "${args[@]}" | kubeconform -strict -summary "${schemas[@]}" || status=1
done < <(grep -rl --include='*.yaml' '^kind: ResourceSet$' clusters platform policies tenants | sort)

echo "==> Prometheus rules"
while IFS= read -r file; do
  promtool check rules "$file" >/dev/null || { echo "invalid rules: $file" >&2; status=1; }
done < <(find platform -path '*/prometheus/rules/*.yaml' | sort)

exit "$status"
