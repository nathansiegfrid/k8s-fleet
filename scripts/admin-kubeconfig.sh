#!/usr/bin/env bash
# Creates a client certificate for an admin user, such as admin-1, and adds
# the user to ~/.kube/config as the homelab context.
#
# The key is generated on this machine and never leaves it. The masters'
# kubectl submits and approves the CertificateSigningRequest. The certificate
# lasts 90 days, and a run after its first 30 days renews it. The user gets its
# access from the cluster-admins binding in
# policies/admin-access/cluster-admins.yaml, so add the user there first.
# Needs SSH to the first master over WireGuard, and openssl.

set -euo pipefail

user=${1:?usage: $0 <user>, such as admin-1}
csr=$user-$(date +%Y%m%d-%H%M%S)

# Skips the user if the kubeconfig already has a working certificate for the
# user that is valid for at least 60 more days. A certificate from an older
# cluster CA fails the whoami check, so it gets replaced.
cert=$(kubectl config view --raw -o jsonpath="{.users[?(@.name==\"$user\")].user.client-certificate-data}")
if [[ -n $cert ]] &&
  base64 -d <<<"$cert" | openssl x509 -noout -checkend $((60 * 86400)) >/dev/null &&
  [[ $(kubectl --cluster homelab --user "$user" --request-timeout 10s auth whoami \
    -o jsonpath='{.status.userInfo.username}' 2>/dev/null) == "$user" ]]; then
  echo "$user already has a working certificate valid for at least 60 more days, so nothing changed"
  exit 0
fi

umask 077
dir=$(mktemp -d)
trap 'rm -rf "$dir"' EXIT
cd "$dir"

openssl ecparam -genkey -name prime256v1 -noout -out "$user.key"
openssl req -new -key "$user.key" -subj "/CN=$user" -out "$user.csr"

ssh 10.0.0.1 kubectl apply -f - <<EOF
apiVersion: certificates.k8s.io/v1
kind: CertificateSigningRequest
metadata:
  name: $csr
spec:
  request: $(base64 < "$user.csr" | tr -d '\n')
  signerName: kubernetes.io/kube-apiserver-client
  expirationSeconds: 7776000
  usages: [client auth]
EOF
ssh 10.0.0.1 kubectl certificate approve "$csr"

# Waits for the controller-manager to sign the request, which happens a moment
# after the approval.
for _ in {1..10}; do
  cert=$(ssh 10.0.0.1 kubectl get csr "$csr" -o jsonpath='{.status.certificate}')
  [[ -n $cert ]] && break
  sleep 1
done
if [[ -z $cert ]]; then
  echo "CertificateSigningRequest $csr has no certificate after 10 seconds" >&2
  exit 1
fi
base64 -d <<<"$cert" > "$user.crt"

ssh 10.0.0.1 sudo cat /var/lib/rancher/rke2/server/tls/server-ca.crt > server-ca.crt

kubectl config set-cluster homelab --server=https://10.0.0.1:6443 --certificate-authority=server-ca.crt --embed-certs
kubectl config set-credentials "$user" --client-certificate="$user.crt" --client-key="$user.key" --embed-certs
kubectl config set-context homelab --cluster=homelab --user="$user"
kubectl config use-context homelab
kubectl auth whoami
