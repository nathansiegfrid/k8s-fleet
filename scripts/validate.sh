#!/usr/bin/env bash
# Check what Flux will apply:
#   1. every *.sops.yaml file is actually encrypted,
#   2. every kustomization builds and matches the Kubernetes and CRD schemas,
#   3. each tenants/<provider>/ ResourceSet, and the chart it installs,
#      render from the example input to objects that match them too, and
#   4. every Prometheus rule file passes promtool.
# Needs kustomize (or kubectl), kubeconform, the flux-operator CLI, helm, yq
# and promtool.

set -euo pipefail
cd "$(dirname "$0")/.."

status=0
tmp_values=$(mktemp)
trap 'rm -f "$tmp_values"' EXIT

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

# kubeconform only sees a ResourceSet itself, not what it generates. Each
# tenants/<provider>/ folder holds a ResourceSet, the chart it installs, and
# an example input, since the real inputs live in k8s-tenants. Render the
# ResourceSet with the example, then render the chart with the values the
# example's HelmRelease passes. helm checks those values against the chart's
# schema.
for dir in tenants/*/; do
  dir=${dir%/}
  [[ -f $dir/resourceset.yaml ]] || continue
  echo "==> $dir (rendered from example-input.yaml)"
  rendered=$(flux-operator build resourceset -f "$dir/resourceset.yaml" \
    --inputs-from-provider "$dir/example-input.yaml") || { status=1; continue; }
  kubeconform -strict -summary "${schemas[@]}" <<<"$rendered" || status=1

  spec=$(yq 'select(.kind == "HelmRelease") | .spec' <<<"$rendered")
  yq '.values' <<<"$spec" >"$tmp_values"
  helm lint --quiet "$dir/chart" -f "$tmp_values" >/dev/null || status=1
  helm template "$(yq '.releaseName' <<<"$spec")" "$dir/chart" \
    -n "$(yq '.targetNamespace' <<<"$spec")" -f "$tmp_values" \
    | kubeconform -strict -summary "${schemas[@]}" || status=1
done

echo "==> Prometheus rules"
while IFS= read -r file; do
  promtool check rules "$file" >/dev/null || { echo "invalid rules: $file" >&2; status=1; }
done < <(find platform -path '*/prometheus/rules/*.yaml' | sort)

exit "$status"
