# k8s-fleet

This repository holds everything that runs on `homelab`, an RKE2 cluster built from VPSs at several providers. The cluster exists to host tenants: each one gets a namespace and deploys from its own git repository, while all of them share the same nodes. [k8s-infra](https://github.com/nathansiegfrid/k8s-infra) builds the nodes and bootstraps Flux. After that, Flux keeps the cluster in sync with this repository's `main` branch.

## Layout

```
clusters/homelab/      the cluster's FluxInstance and a Flux Kustomization per directory below
platform/<component>/  namespace, chart source and version, HelmRelease, values
policies/<policy>/     cluster-wide policies: the host firewall, pods' denied egress, tenant admission, admin access
tenants/               the tenant-system namespace, tenant roles, and the sync of k8s-tenants (inputs/)
tenants/<provider>/    per provider label (tenant, tenant-namespace): its ResourceSet, the chart it installs, an example input
```

Flux runs in multitenant mode. Cross-namespace references are turned off, and any Kustomization or HelmRelease that doesn't name a ServiceAccount impersonates `<namespace>:flux`. Tenant namespaces have no `flux` ServiceAccount: each namespace's sync runs from `tenant-system` as a ServiceAccount of its own.

## For tenants

A tenant needs only a git repository to run on the cluster. The platform handles the parts a tenant would otherwise have to set up and secure on its own: TLS certificates, DNS records, ingress from the internet, and network isolation.

### Joining

A tenant is a person or customer with one or several namespaces, with each namespace sourced from a repository. Tenants are listed in k8s-tenants, a private repository, so tenant details stay out of this one. k8s-tenants defines the tenant's domains and VPN devices ([example](tenants/tenant/example-input.yaml)), and its namespaces ([example](tenants/tenant-namespace/example-input.yaml)).

The platform creates each namespace and keeps it in sync with its source repository. The namespace's Flux sync applies what the tenant commits with `admin` rights in that namespace, except over what the platform manages there (network policies, quota). The admin also hands the tenant a kubeconfig that has `edit` in the tenant's own namespaces and no access outside them. The kubeconfig's token lasts 30 days.

Like any two namespaces, a tenant's namespaces can't reach each other by default. The tenant can open a path with a network policy on each side. Every namespace that belongs to a tenant can serve that tenant's domains.

To share a namespace with another tenant, list that tenant under `access.edit` or `access.view` in the namespace's provider. `edit` can change objects and read Secrets. `view` can read every object except Secrets. Both roles include HTTPRoutes, CiliumNetworkPolicies, and ObjectStores.

Private repositories and SOPS encryption are both supported. Each namespace's deploy key or age key is stored encrypted in k8s-tenants and kept outside the namespace, so neither the tenant nor anyone it shares the namespace with can read the keys. From then on, the tenant deploys by pushing to the namespace's repository, and checks that the push applied with `kubectl -n tenant-system get kustomization <namespace>`. The repository holds plain manifests or a Kustomize overlay. Flux objects committed to it, such as a HelmRelease, don't run.

### Serving a site

Two shared Gateways take traffic from outside the cluster, and each runs a pod on every worker that k8s-infra puts in `k8s_gateway_nodes`:

- `public-gateway` serves behind an OCI load balancer that forwards to those workers.
- `private-gateway` serves on those workers' WireGuard IPs to VPN clients.

A tenant serves its sites on its own domain, on any DNS provider, without sharing any credentials. To achieve this, two CNAME records are required from the tenant:

- `*.<domain>` (or each subdomain), pointing to `public-gateway.siegfrid.org`
- `_acme-challenge.<domain>`, pointing to `<domain>.acme.siegfrid.org`

`public-gateway.siegfrid.org` is the Gateway's own DNS name. Its A record holds the load balancer's public IP and is defined in [`dns-endpoint.yaml`](platform/gateway/public-gateway/dns-endpoint.yaml), so when a gateway worker changes, every tenant's domain follows without needing a DNS change on the tenant's side.

cert-manager follows the `_acme-challenge` CNAME to siegfrid.org and writes the DNS-01 challenge record there. For each domain listed in the tenant's provider, it then issues a Let's Encrypt certificate and adds a listener to the Gateways, which accepts routes only from the tenant's namespaces.

To publish a site, a tenant only needs an HTTPRoute. The certificate renews on its own, and plain HTTP redirects to HTTPS.

### Opening the network

By default, a tenant's pods can reach only their own namespace and `kube-dns`. Internet access is granted per namespace through its provider in k8s-tenants, which the platform manages. `egress.hosts` is an allowlist of hosts the namespace may reach on port 443.

Some addresses, including the VPN clients and the cloud metadata service, are always blocked, even if a tenant's own policies try to allow them.

### Sharing the workers

Each tenant namespace gets a fixed share of the worker nodes. By default, that's 1 CPU of requests, 4Gi of memory limits, 20Gi of volume claims, 20 pods, and 5 volumes. A ResourceQuota enforces this share. The tenant can read it but not change it. To give a namespace more, set the quota field in its provider. Any container that doesn't declare its resources gets a default request of 10m CPU and 64Mi of memory, plus a memory limit of 256Mi. CPU has no default limit, so an app can use spare CPU whenever the node has some.

### Running PostgreSQL

The CloudNativePG operator runs on the masters, so a tenant runs PostgreSQL by adding a `Cluster` to its repository. Volumes are local-path, on one worker's disk, so a database dies with its worker unless it's backed up. Backups go through CloudNativePG's Barman Cloud plugin to an S3-compatible bucket the tenant brings: an `ObjectStore` with the bucket and its SOPS-encrypted credentials, the plugin in the `Cluster`, a `ScheduledBackup`, and egress to the bucket on 443. k8s-apps' [`postgres/`](https://github.com/nathansiegfrid/k8s-apps/tree/main/postgres) is a working example, with a restore test.

Turning backups on for a running `Cluster` restarts its pod, and a backup that starts in that moment fails; the next one succeeds. Alertmanager emails the admin when a `Cluster`'s backup or WAL archiving fails.

### Leaving

To remove a tenant or namespace, delete its provider from k8s-tenants. Deleting a tenant's provider stops the tenant's VPN access and revokes the tenant's kubeconfig, and deleting a namespace's provider stops the sync. The namespace itself and everything running inside stays, along with the network policy, quota, certificates and listeners. Deleting them is a separate step that someone has to take on purpose, so a mistake in k8s-tenants can't destroy a tenant's data or take its sites down.

## Security choices

Tenants have `admin` rights in their namespaces, and their pods share nodes with no sandbox between them. So every choice below starts from the same assumption: any tenant's pod, or the app inside it, may be compromised.

### A default network policy in every namespace

We have `default-network-policy`, which allows pods to accept connections only from other pods in their own namespace. Without it, any pod, a tenant's included, could read every flow in the cluster from Hubble Relay, which has no login, list every Service through istiod's plaintext port, and reach other tenants' pods directly instead of going through the Gateways. All of those connections now time out. Traffic that crosses namespaces on purpose, such as webhooks, probes and the Gateways, is allowed by exceptions in each namespace's policy. The `tenant-platform-resources` admission policy prevents tenants from modifying or deleting it.

### Egress closed by default, and some addresses closed for good

In tenant namespaces, `default-network-policy` also denies egress by default, so tenant pods can connect only to their own namespace and `kube-dns`.

The platform opens internet hosts from each namespace's provider. Traffic to them passes through a shared Istio ambient waypoint in the `egress` namespace (`platform/egress`): for each namespace, the `tenant-namespace` chart writes a ServiceEntry and an AuthorizationPolicy there, and the waypoint admits a connection only if its TLS server name is listed in the namespace's `egress.hosts`. Filtering by address alone isn't enough, because a CDN such as Cloudflare serves every site it fronts from each of its addresses, so allowing one address would allow them all. Tenants don't write ServiceEntries themselves: ambient mode ignores `exportTo`, so one tenant's ServiceEntry would take over that host for every tenant.

A tenant can still open other in-cluster services with its own network policies, such as another app's API, but not the internet: `policies/pod-egress` denies tenant pods every address outside the cluster, so the waypoint is their only way out. It adds Cilium deny rules for the VPN clients and the cloud metadata service too. A Cilium deny wins over any allow, including the tenant's.

### A host firewall, since every node faces the internet

Every node is a VPS with a public IP, and the providers share no private network or firewall, so each node should expose only what the mesh needs. Cilium's host firewall, in policies/host-firewall, admits only ping and WireGuard from the internet. VPN clients get a separate range, 10.0.3.0/24, distinct from the nodes' range, 10.0.0.0/24, and can reach only the Kubernetes API and the Gateway pods. The exception is the admin's machine, 10.0.3.3, which can also connect over SSH. etcd accepts connections only from the masters. HTTP and HTTPS ports are not opened: Cilium's load balancer sends that traffic directly to the Gateway pods, and their NetworkPolicies decide what gets through. As a result, a connection from the internet to port 80 on a master times out, and the nodes can't even SSH to one another.

### Each VPN device reaches only what it needs

Tenants' devices join the VPN alongside the admin's, so access is restricted per device at two layers: At the network layer, the host firewall lets every VPN client reach the Kubernetes API but limits SSH to the admin's primary machine. On the API, a tenant authenticates with its own kubeconfig, and RBAC confines the tenant to its own namespaces and the namespaces shared with it. At the application layer, the private Gateway preserves each client's source IP, and an AuthorizationPolicy lists the hostnames each device may reach. Envoy answers any other request with a 403. So a tenant's device can be limited to their own domains.

### Admission rules for what Pod Security doesn't cover

Pod Security's `restricted` level blocks root and privileged pods, but it doesn't control where a pod runs, how a Service is exposed, or whether a tenant can tamper with platform-managed resources in its own namespace. All of those matter here. The masters run external-dns, whose Cloudflare token can rewrite every record in the zone; a Service with external IPs can take over a node's address and port, including the Gateway's (CVE-2020-8554); and a tenant's `admin` role can otherwise delete `default-network-policy`. Three ValidatingAdmissionPolicies in `policies/tenants` close these gaps: tenant pods can't choose a node or tolerate the masters' taint, tenant Services can only be `ClusterIP`, and platform-managed resources (`siegfrid.org/managed-by: platform`) can't be modified or deleted by tenants. Tenant pods now run only on the workers.

### Keys and identities out of the tenants' reach

Anyone who can create a pod in a namespace can read every Secret in that namespace, and RBAC can't deny single Secrets. So each tenant namespace's deploy key and age key stay in `tenant-system`, together with the GitRepository and Kustomization that read them, and the ServiceAccount the Kustomization applies as. Tenants have no rights in `tenant-system`, beyond reading their own namespaces' sync status. The tenants' kubectl ServiceAccounts live there too, so only the admin can issue their tokens, with `scripts/tenant-kubeconfig.sh`. Each token lasts 30 days. k8s-tenants can write Secrets in `tenant-system`, and a ServiceAccount token Secret would get a token that never expires. A fourth ValidatingAdmissionPolicy, `tenant-system-tokens`, rejects those Secrets in `tenant-system`.

## Monitoring

Prometheus scrapes the nodes, Kubernetes, istiod, every node's ztunnel, both Gateways, and every CloudNativePG Cluster. The Grafana dashboards are stored in this repository. Alertmanager sends an email when a node or a platform scrape target goes down, a disk fills up, memory runs low, a pod is crash-looping, a tenant's Postgres backup or WAL archiving fails, a proxy stops getting istiod's config, or one of Flux's platform objects fails to reconcile.

### Logging in to Kiali

Kiali is accessible at `https://kiali.siegfrid.org` over the VPN. It's read-only and asks for a token of the custom `kiali-login` ServiceAccount, which excludes Secrets. Create a long-lived token and keep it in a password manager:

```sh
kubectl -n monitoring create token kiali-login --duration=87600h
```

To revoke every token, delete and recreate the ServiceAccount.

Because a port-forward bypasses NetworkPolicies, it is removed from Kiali's role. As a result, Kiali's proxy sync status and ztunnel views are disabled. You can get the same information from your own machine with `istioctl proxy-status` and `istioctl ztunnel-config`, and Grafana's Istio Control Plane dashboard shows istiod's health. Port-forward to the `gateway` namespace is explicitly allowed for the Gateways' Envoy tab.

### Previewing dashboards

Grafana doesn't save edits to the dashboards it loads from this repository. To check an edit before committing it, run `./scripts/preview-dashboards.sh`. It uploads a copy of every dashboard to a "Dashboard Previews" folder, and needs the VPN and kubectl access to the `grafana-admin` Secret.

## Secrets

Secrets are encrypted with [SOPS](https://getsops.io/) and age for two keys: the admin's, to edit them, and the cluster's, so Flux can decrypt them. k8s-infra gives the cluster's age key to Flux during bootstrap.

## Bootstrap

Flux needs a CNI to run, so Cilium has to be installed before Flux. k8s-infra installs Cilium and Flux Operator with Helm, then applies the FluxInstance. It reads all of these from this repository:

| File | What k8s-infra reads from it |
| --- | --- |
| `platform/<component>/namespace.yaml` | The namespace, with its Pod Security labels |
| `platform/<component>/oci-repository.yaml` | Chart URL and version |
| `platform/<component>/helm-release.yaml` | Release name and namespace |
| `platform/<component>/values.yaml` | Values |
| `clusters/homelab/flux-instance.yaml` | The FluxInstance, applied as is |

Moving or renaming these files breaks the next bootstrap. Once the cluster is up, Flux adopts both Helm releases.

## Upgrades

[Renovate](https://docs.renovatebot.com/) opens a pull request for each new chart version. A new Gateway API release waits for approval in the Dependency Dashboard, because its version has to match the one Istio is built against.

## Validating

```sh
./scripts/validate.sh
```

The script builds every kustomization, the two tenant ResourceSets (with the example inputs) and the charts they install, validates the output against the Kubernetes and CRD schemas, checks Prometheus's rules, and fails if any `*.sops.yaml` file isn't encrypted. CI runs it on every push to `main` and on pull requests. It needs kustomize or kubectl, [kubeconform](https://github.com/yannh/kubeconform), the [flux-operator CLI](https://github.com/controlplaneio-fluxcd/flux-operator/releases), helm, yq and promtool.
