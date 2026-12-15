#!/usr/bin/env bash
# Writes a kubeconfig for a tenant, such as tenant-01, to a file, for the admin
# to hand to the tenant. The token belongs to the tenant's ServiceAccount in
# tenant-system and lasts 30 days, so issue a new file before then.
#
# The tenant gets `edit` in its own namespaces, and `edit` or `view` in any
# namespace whose provider lists it under `access`. To revoke every token the
# tenant has, delete its ServiceAccount: kubectl -n tenant-system delete sa <tenant>
#
# The file holds the token, so the script never prints it, and it's readable
# only by you. Needs kubectl with the cluster as the current context.

set -euo pipefail

tenant=${1:?usage: $0 <tenant> <namespace> <file>, such as tenant-01 tenant-01-apps tenant-01.kubeconfig}
namespace=${2:?usage: $0 <tenant> <namespace> <file>}
file=${3:?usage: $0 <tenant> <namespace> <file>}

# Uses the same server and CA as the admin's own kubeconfig, which the
# tenant's machine reaches over WireGuard.
server=$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.server}')
ca=$(kubectl config view --minify --raw -o jsonpath='{.clusters[0].cluster.certificate-authority-data}')

token=$(kubectl -n tenant-system create token "$tenant" --duration=720h)

# Written with a heredoc rather than `kubectl config set-credentials --token`,
# so the token never appears in a process's arguments.
umask 077
cat > "$file" <<EOF
apiVersion: v1
kind: Config
clusters:
  - name: homelab
    cluster:
      server: $server
      certificate-authority-data: $ca
users:
  - name: $tenant
    user:
      token: $token
contexts:
  - name: homelab
    context:
      cluster: homelab
      user: $tenant
      namespace: $namespace
current-context: homelab
EOF

kubectl --kubeconfig "$file" auth whoami
echo "Wrote $file. The token expires in 30 days."
