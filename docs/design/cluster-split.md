# Design: two-cluster plane split

Implementation plan for [ADR-0022](../../../framework/decisions/0022-two-cluster-plane-split.md).
Promotes the `plane: business` label boundary ([ADR-0013](../../../framework/decisions/0013-control-plane-business-plane-split.md),
[ADR-0017](../../../framework/decisions/0017-tekton-build-platform.md)) to a cluster edge.

**Locked decisions (2026-08-26):** new business cluster only, personal k3s untouched ·
Talos Linux on Proxmox via CAPMOX · two GitOps repos · evidence store on a
business-cluster SeaweedFS · no Harbor · Gitea stays personal-plane.

**Locked decisions (2026-09-07):** Proxmox CSI for business-cluster PVCs, not `local-path`
(§2.2) · node and storage sizing measured, not estimated (§2.1) · Terraform owns the Proxmox
substrate and API tokens, CAPMOX owns cluster lifecycle (§2.3) · Gateway API `HTTPRoute` for
business ingress and a MetalLB VIP instead of a pinned `hostPort` replica (§2.4) · the
business repo is `Corey-Alan-Consulting/business-infra` (§4.1) · cluster CIDRs deliberately
disjoint from the personal cluster's (§2.5).

---

## 1. What moves, what stays

The existing four-node k3s cluster (`blacktalon`, `yellowtalon`, `redtalon`, `greytalon`)
keeps everything it runs today **except** the business and staging estates, which are
rebuilt on the new cluster. (The personal side later consolidates onto `blacktalon` alone
and moves to Talos — see [`personal-cluster-consolidation.md`](personal-cluster-consolidation.md).
That changes the node count, not the workload split described here.) Nothing is migrated in place — the business workloads are
stateless or trivially re-seeded, which is exactly why this side moves and the media side
does not.

| Component | Today | After |
|---|---|---|
| Media stack (Plex, Jellyfin, \*arr, Tdarr, SABnzbd, Transmission) | k3s | **k3s, untouched** |
| Immich, Paperless, Karakeeper, Kavita, Matrix, Homer, IT-Tools | k3s | **k3s, untouched** |
| Gitea | k3s (`redtalon`) | **k3s** — gains the mirror + registry roles (§7) |
| Authelia, Traefik, CoreDNS, cert-manager, CNPG, Redis, SeaweedFS | k3s | **k3s** — plus a second instance of each on Talos |
| Tekton (operator, config, PaC, MAG, RuntimeClasses) | k3s | **Talos** |
| `*-builds-{trusted,untrusted}`, `build-catalog/`, `build-targets/` | k3s | **Talos** |
| `build-registry-proxy` (Verdaccio, Maven, Prisma mirrors) | k3s | **Talos** |
| ARC (`arc-systems`, `arc-runners`) | k3s | **Talos** |
| `staging-apps/*` (6 charts) + `staging` namespace | k3s | **Talos** |
| Kratix, Restate, Metacontroller, provisioning engine, scaffolder | k3s | **Talos** |
| Port exporters (`port-k8s-exporter`, `port-ocean-argocd`) | k3s | **both** — one pair per cluster, not a move (§4) |
| `capturly-live` (coturn, signaling, web) | k3s | **Talos** — follows the staging estate |
| kube-prometheus-stack, Loki, Grafana | k3s | **both** — separate instances, no cross-plane scrape |
| Tetragon, Trivy Operator, Kyverno, policy-reporter | k3s | **both** |

The migration is therefore a **rebuild on the new cluster followed by a delete on the old
one**, not a live move. The only stateful business-side items are the staging databases
(re-seeded by the existing `db-init` jobs) and Tekton Results history (accept the reset, or
export first — see Phase 4).

---

## 2. Topology

```
                    Proxmox host(s)
                    ├── talos-cp-{1..3}      control plane
                    └── talos-worker-{1..N}  workers (gVisor + Kata extensions)
                              ▲
                              │ CAPMOX (cluster-api-provider-proxmox)
                              │
                    management cluster ── kind (bootstrap) ─▶ pivoted onto talos-cp
```

**Talos node images** are built through the Image Factory with the system extensions baked
into the installer, replacing `node-bootstrap/`:

| Was | Becomes |
|---|---|
| `node-bootstrap/gvisor/install-runsc.sh` | `siderolabs/gvisor` system extension |
| `node-bootstrap/kata/install-kata.sh` | `siderolabs/kata-containers` system extension |

The `RuntimeClass` objects in `tekton/runtimeclasses/` stay as they are — they reference
handlers (`runsc`, `kata`) that the extensions register. This removes the non-GitOps
bootstrap prerequisite ADR-0017 recorded as an accepted cost.

**Kata note:** ADR-0017 chose Kata for native/NDK channels partly because bare-metal nodes
run it without nested virtualisation. On Proxmox VMs that no longer holds — the VMs need
nested virt enabled on the Proxmox host (`kvm_intel.nested=1` / `kvm_amd.nested=1`, CPU
type `host`). Verify this before committing the Android channel to the new cluster; it is a
Phase 1 gate, not an afterthought.

### 2.1 Sizing

Measured on the running k3s cluster (2026-09-07), not estimated. The untrusted tier is the
workload that actually needs headroom — parallel PR builds under gVisor — so worker count
stays the scaling knob.

| Group | CPU | Memory |
|---|---|---|
| Business workloads that move (17 namespaces, ~41 pods) | 258m | **3.5 GiB** |
| Platform services needing a second instance | 1818m | **8.3 GiB** |
| One untrusted Android build pod (gVisor) | **4 vCPU** | **4 GiB** |

Platform is dominated by monitoring (877m / 5.0 GiB) and ArgoCD (721m / 1.3 GiB); the rest
are hundreds of MiB each. ARC's cap (`maxRunners` in `arc-scaleset-staging.yaml`) is 10, but
most runners are staging-track jobs that poll Argo CD and wait. The burst is the smoke runs:
about 3 at once at 4 vCPU / 4 GiB each is about 12 vCPU / 12 GiB.

**Control plane — 3 x `talos-cp`:** 4 vCPU, 8 GiB, 100 GiB NVMe. etcd stays small at this
app count; the disk wants low latency more than capacity.

**Workers — 2 x `talos-worker`:** 8 vCPU, **24 GiB minimum / 32 GiB comfortable**, 500 GiB.

The worker figure is ~3.5 GiB business + ~7.3 GiB platform + ~2 GiB kubelet and system =
**~13 GiB steady**, plus ~10 GiB of build burst = **~23 GiB peak across both**. At 24 GiB
each a worker can be lost and the cluster still runs; at 16 GiB each it cannot, which
matters because §2.2 makes worker replacement routine.

**Proxmox host:** 28 vCPU and 88 GiB allocated, so size the box at roughly **32 threads,
128 GiB RAM, 1.5 TB NVMe**. Memory is the binding constraint — vCPU oversubscribes fine at
2:1 because builds are bursty, memory does not.

**Storage**, right-sized from measured usage rather than current requests:

| Volume | Actual today | Allocate |
|---|---|---|
| Prometheus | 40.3 G | 50 GiB |
| Loki | 17 G | 50 GiB |
| SeaweedFS (evidence store + staging) | 43 M | 100 GiB — the growth area |
| CNPG staging databases | — | 20 GiB |
| Build caches (gradle) | — | 40 GiB |
| Ephemeral PipelineRun workspaces | — | 50 GiB churn |
| Restate / Redis / Grafana | 155 M / — / 30 M | 25 GiB |
| **PVC subtotal** | | **~335 GiB** |
| Talos OS + image cache, per worker | | 60-80 GiB |

Do not port the current numbers across: the personal cluster requests ~438 GiB of
business-side PVC against ~58 GiB of real data, roughly 7x over-provisioned. Prometheus is
the only volume anywhere near its request.

### 2.2 Storage: Proxmox CSI, not local-path

**Decided 2026-09-07.** Business-cluster PVCs are backed by the Proxmox CSI plugin against
Proxmox storage. `local-path` is not carried over from the personal cluster.

CAPMOX makes workers cattle — replacing one is meant to be a routine, uninteresting
operation. `local-path` pins a PVC to the node that first bound it, which turns every
worker replacement into a data-loss event for whatever was scheduled there. Prometheus,
Loki, SeaweedFS and CNPG all have to survive a worker being recycled, and the evidence
store (§5) is the one thing on this cluster that genuinely cannot be re-seeded.

This is the one place the business cluster deliberately diverges from the personal one
rather than mirroring it. The alternative considered and rejected was pinning stateful
workloads to a single designated worker, which reintroduces exactly the pet node the split
is meant to remove.

### 2.3 IaC layering: what Terraform owns, what CAPMOX owns

Two APIs at two levels, and both are needed:

| API | Port | Creates | Driven by |
|---|---|---|---|
| Proxmox | 8006 | the VM — CPU, RAM, disk, boot image | CAPMOX controllers, or Terraform |
| Talos | 50000 (gRPC, mTLS) | the OS config inside it | CABPT/CACPPT, or `talosctl` |

Talos has no SSH and no shell. A machine config is the only interface, applied over its own
API once the VM boots — so Proxmox builds the box and Talos configures itself. Neither API
substitutes for the other.

**CAPMOX owns cluster lifecycle.** The cluster is declared as Kubernetes objects — `Cluster`,
`ProxmoxMachineTemplate`, `TalosControlPlane`, `MachineDeployment` — and the controllers call
both APIs. Scaling a worker is editing `replicas`; replacing one is a rolling
`MachineDeployment` operation rather than a hand-run procedure. That is what makes the cattle
claim in §2.2 true rather than aspirational, and it is why the Proxmox CSI decision has to
hold: PVCs must outlive the machines.

**Terraform (via the existing Atlantis in `platform-infra`) owns the substrate Cluster API
cannot reach:** Proxmox storage pools, bridges and VLANs, DNS, and the API tokens and roles —
**including the dedicated token the Proxmox CSI plugin authenticates with**. Creating that
token from the cluster that depends on it is a bootstrap cycle; it belongs in Terraform.

The boundary is worth stating plainly because it is otherwise re-litigated at build time:

| Concern | Owner |
|---|---|
| Proxmox host, storage pools, network, nested-virt flags | Terraform |
| Proxmox API tokens + roles (incl. CSI) | Terraform |
| Control plane and worker machines, scaling, upgrades | CAPMOX |
| Talos machine config (audit policy §5.1, logging §5.2) | CAPMOX templates |
| Everything running *on* the cluster | ArgoCD |

**Two consequences to record.** The Image Factory schematic ID (§2) that pins the
gVisor/Kata extension set behaves as a version — it lives in git and changing it is a node
image change, not a config tweak. And after `clusterctl move` the management cluster is
self-hosted on `talos-cp`, so recovering a lost cluster means re-bootstrapping a `kind`
cluster first. That sharpens the single-host failure domain already noted in §10 rather than
adding a new one.

### 2.4 Ingress: Gateway API, and a VIP instead of a pet node

**Decided 2026-09-07.** The business cluster routes with Gateway API `HTTPRoute`, and its
Traefik is a `LoadBalancer` behind a floating VIP rather than a single replica pinned to one
node.

**Why Gateway API on this cluster and not the personal one.** The personal cluster has 56
`IngressRoute` objects and works; rewriting them buys nothing. The business cluster is
greenfield, so it can start on the surface the ecosystem standardised on. Traefik v3
implements Gateway API v1.2.1 and publishes a conformance report, and the chart already has
the provider behind `providers.kubernetesGateway.enabled` (off by default).

The estate that actually moves is **HTTP-only** — three `IngressRoute` files (the
`staging-app` base chart, `provisioning/`, `tekton/pac/`). The single `IngressRouteTCP` in
the repo is `staging-k8s-api`, which exists to expose the k3s API to prod GKE ArgoCD and
retires in Phase 6 along with the registration it serves (§10). So the **Standard channel is
sufficient**; `TCPRoute`/`TLSRoute` remain Experimental and are not needed here.

**What Gateway API does and does not buy, stated honestly.** Routing becomes portable: an
`HTTPRoute` is the same object whether the implementation is Traefik, Envoy or Cilium.
Policy does not. Traefik middlewares are reached through an `ExtensionRef` filter:

```yaml
filters:
  - type: ExtensionRef
    extensionRef:
      group: traefik.io
      kind: Middleware
      name: authelia-forwardauth
```

which means the Kubernetes CRD provider stays enabled alongside the Gateway provider, and
the middleware objects remain Traefik-shaped. The win is that the *routing* layer stops
being vendor-specific and the vendor surface shrinks to a named reference. Anyone reading
this expecting full portability should know the boundary sits there.

**Deployment model.** The personal cluster runs one Traefik replica pinned to `yellowtalon`
with `hostPort` 80/443 and `updateStrategy: Recreate`. That is deliberate and documented in
its values — RollingUpdate deadlocks because the new pod cannot bind ports the old one still
holds — but it makes every Traefik upgrade a short ingress outage and makes one node a single
point of failure for all inbound traffic.

The business cluster does not inherit it. Traefik runs as a `LoadBalancer` service with more
than one replica, addressed by a VIP:

| Concern | Mechanism |
|---|---|
| Control-plane endpoint | Talos' native VIP (`machine.network.interfaces[].vip`) |
| Ingress service address | MetalLB in L2 mode, allocating from a Proxmox VLAN range |

That gives rolling Traefik upgrades with no ingress gap, survives losing a worker, and
removes the pet-node property §2.2 removes for storage. The address MetalLB allocates is the
"business Traefik" that §3.1 points the `staging.*` names at.

### 2.5 Addressing

Decided up front because Terraform (node addresses, §2.3) and the Talos machine config (the
VIP, §2.4) both consume it, and because two of these choices are expensive to revisit.

Existing LAN is `10.20.0.0/24`, gateway `.1`, with the current nodes on `.210`, `.230`,
`.240`, `.250`. The new cluster takes a block well clear of them:

| Purpose | Address |
|---|---|
| `talos-cp-1..3` | `10.20.0.11–13` |
| `talos-worker-1..2` | `10.20.0.21–22` |
| Control-plane VIP | `10.20.0.10` |
| MetalLB pool | `10.20.0.30–39` |
| Pod CIDR | `10.44.0.0/16` |
| Service CIDR | `10.45.0.0/16` |

**Provisional on the host addresses.** `.10`–`.39` is confirmed outside DHCP today and is
fine to build against, but the block can move if the LAN gets rearranged; nothing depends on
these specific numbers except Terraform and the machine config, and both are in git.

**Not provisional: the CIDRs.** The personal cluster uses `10.42.0.0/16` and `10.43.0.0/16`,
so the business cluster deliberately does not. Talos defaults land near that range, so this
has to be set explicitly rather than accepted. The two planes never talk by design (§3), but
overlapping CIDRs would turn that policy choice into a permanent physical one — no route
between them would be possible even for a migration or a debugging session. Keeping them
distinct costs nothing and keeps the option.

The MetalLB pool is a range rather than a single address so that ingress is not the only
thing that can ever have a `LoadBalancer`. It is the address §3.1 points the `staging.*`
names at.

---

## 3. The dependency-direction rule, made concrete

> The business plane may depend on nothing in the personal plane. The reverse is permitted.

| Service | Personal (k3s) | Business (Talos) | Notes |
|---|---|---|---|
| ArgoCD | existing, `cd.authoritah.com` | new instance, own hostname | **No hub-and-spoke.** A hub with credentials to both clusters rebuilds the blast radius the split breaks. |
| External Secrets | existing `ClusterSecretStore` | new install | **Separate Bitwarden machine account per cluster**, scoped to that cluster's projects only. |
| cert-manager | existing | new install | Both HTTP-01; each cluster's ingress must be reachable for its own domains. |
| Traefik | `yellowtalon` hostPorts | new ingress on Talos | Second address in CoreDNS (§3.1). |
| PostgreSQL | existing CNPG | new CNPG | Staging databases move off the shared `postgres-rw`. This is the co-tenancy the split exists to end. |
| Redis | existing `redis-apps` | new instance | The staging apps point at `redis-apps.redis.svc.cluster.local` today — the same co-tenancy as PostgreSQL, and the name stops resolving the moment they move. Rebuilt as the same standalone AOF instance for prod parity. |
| SeaweedFS | `s3.authoritah.com` | new instance | Business instance backs staging app storage *and* the evidence store (§5). |
| Monitoring | existing stack | own stack | Business metrics/logs never land in the personal stack. |
| Authelia | existing, personal SSO | **not deployed** | Business surfaces use oauth2-proxy + Google OIDC per [ADR-0018](../../../framework/decisions/0018-control-plane-target-stack.md). Sharing Authelia would violate the rule. |
| Gitea | existing | **not deployed** | §7. |

### 3.1 CoreDNS

`coredns/configmap.yaml` currently points every hostname — personal `.tv` media and
`staging.capturly.app` alike — at `10.43.5.100`. It splits by plane:

- `authoritah.{com,io,tv,click,photo}` → personal Traefik
- `staging.*` (`staging.coreyalan.com`, `staging.showcase.coreyalan.com`,
  `staging.jlshawconsulting.com`, `staging.dispatchr.social`, `staging.capturly.app`,
  `staging.blue-skysolutions.com`) → business Traefik
- `live.capturly.app`, `wss.live.capturly.app`, `turn.live.capturly.app` → business Traefik.
  `capturly-live` moves with the staging estate (§1), so its entries move with it. Note the
  TURN listener uses `hostNetwork` and `hostPort` rather than going through Traefik, so the
  `turn.` record points at a node address, not the ingress VIP — check it against the
  MetalLB range in §2.4 rather than assuming it follows the other two.

Each cluster keeps its own CoreDNS with its own rewrites. cert-manager HTTP-01 self-checks
depend on this being right — an entry pointing at the wrong cluster fails issuance rather
than failing quietly.

### 3.2 Checking the rule

The rule is only useful if a violation is visible. Two mechanisms:

- The business cluster's egress NetworkPolicies already deny RFC1918 for the untrusted
  tier (ADR-0017). Extend a default-deny-egress-to-homelab-subnet posture to the rest of
  the business namespaces, so a workload reaching for `postgres-rw.default.svc` or
  `s3.authoritah.com` fails at connect time rather than silently succeeding.
- A Kyverno policy requiring `plane: business` on every namespace in the business cluster,
  so the §8 labelling gap cannot recur.

---

## 4. Repo split

`homelab-infra` becomes two repositories. Proposed division:

| Business repo | Personal repo (`homelab-infra`) |
|---|---|
| `tekton/`, `build-catalog/`, `build-targets/`, `build-registry-proxy/` | `helm-charts/*` (media, Immich, Paperless, Matrix, Gitea, …) |
| `staging/`, `staging-apps/` | `argocd/applications/*` for the personal set |
| `business-plane/`, `kyverno-policies-business/` | `kyverno-policies.yaml`, `authelia-manifests/`, `monitoring-manifests/` |
| `kratix/`, `provisioning/`, `scaffolder/` | `traefik/`, `traefik-manifests/`, `coredns/`, `multus/`, `port-*` |
| `allowlist-reconciler/`, `ar-token-refresher/` | `secrets/`, `bootstrap/`, `node-bootstrap/` (retire) |
| its own `argocd/`, `bootstrap/`, `charts/` | `scripts/`, `docs/` |

Shared-by-copy: `charts/` base charts and `renovate.json` are duplicated rather than
cross-referenced, so neither repo depends on the other.

Use `git filter-repo` per path set to preserve history on both sides. The `.github/workflows/`
split needs care: `gitops-staging-update.yml` and `staging-promote.yml` follow the staging
estate into the business repo, which means the `GITOPS_APP_ID` and `GITOPS_APP_PRIVATE_KEY`
secrets are re-created there and
`STAGING_GITHUB_REPO` in `gitops-trigger`'s values (platform-infra) is re-pointed. **This is
the one change that can break the promotion path — do it in Phase 4, after the new ArgoCD
is healthy, and keep the old workflow disabled rather than deleted until a promotion has
succeeded end to end.**

The exposure this closes: `build-catalog/` is pulled into the **trusted** build tier by git
resolver from the same repository as the personal media charts.

### 4.1 The business repo: `business-infra`

Three repositories once the split lands, not two. `platform-infra` already exists and is
**not** this repo — its README scopes it to the GKE production cluster
(`platform-infra-prod`), a different plane on a different target.

| Repo | Owner | Cluster | Holds |
|---|---|---|---|
| `homelab-infra` | `NX211` | personal k3s | media, Immich, Paperless, Matrix, Gitea, Homer |
| `platform-infra` | `Corey-Alan-Consulting` | **GKE prod** | prod business apps, Terraform + Atlantis, GCP surfaces |
| **`business-infra`** | **`Corey-Alan-Consulting`** | **Talos on Proxmox** | build platform, staging estate, provisioning control plane |

```
business-infra/
├── argocd/applications/        # business app-of-apps; own ArgoCD, own hostname (§3)
├── bootstrap/                  # CAPMOX manifests, ArgoCD install, cluster bring-up
├── charts/                     # copy of the shared base charts (staging-app, …)
├── business-plane/             # namespaces, NetworkPolicies, AppProject, PriorityClass
├── kyverno-policies-business/
├── tekton/                     # operator, config, PaC, runtimeclasses
├── build-catalog/              # pipeline + task catalog (git-resolver source)
├── build-targets/
├── build-registry-proxy/       # verdaccio, maven, prisma mirrors
├── apps/                       # build toolchain images (web, android, allowlist-reconciler)
├── staging/                    # staging namespace resources
├── staging-apps/               # per-app wrapper charts
├── kratix/                     # promises, config
├── provisioning/               # engine, webhook, control-db, tenants
├── scaffolder/
├── allowlist-reconciler/
├── ar-token-refresher/
├── capturly-live/              # coturn, signaling, web — follows the staging estate
├── port-k8s-exporter/  port-ocean-argocd/      # own pair, scoped to this cluster
├── cert-manager/  external-secrets-operator/   # own instances, not shared (§3)
├── redis/                      # own redis-apps instance, not the personal one (§3)
├── docs/
├── renovate.json               # copy, per the shared-by-copy rule above
└── .github/workflows/
```

**Three directories the §4 table omits.** `apps/` (the build toolchain images — web, android,
allowlist-reconciler) follows the build platform. `cert-manager/` and
`external-secrets-operator/` are not a personal-or-business choice at all: §3 gives the
business cluster its own install of each, so both repos carry a copy.

**Three assignments settled after the table was written.** `redis/` joins that
copy-in-both list for the same reason cert-manager does — the staging apps expect a `redis-apps`
endpoint and §3 now gives the business cluster its own. `capturly-live/` moves, resolving the
§10 question: it is a business workload and follows the staging estate, which takes its
coturn hostPorts and its DNS entries with it. `port-k8s-exporter/` and `port-ocean-argocd/`
do **not** move, despite §4's original `port-*` line: both instances are scoped to the
cluster they run in (`stateKey: homelab-k8s`, *"catalogs THIS cluster's ArgoCD
Applications"*), and they are already clones of the GKE pair with distinct state keys. Moving
them would make the business cluster read the personal one — the direction §3 forbids. The
pattern is one pair per cluster, so the business repo grows its own with a `business-k8s`
state key while `homelab-infra` keeps its.

**Workflow split.** `gitops-staging-update.yml` and `staging-promote.yml` follow the staging
estate (`staging-track.yml` already lives in platform-infra). The toolchain builds go with `apps/`:
`build-web-toolchain.yml`, `build-capturly-android-toolchain.yml` and
`build-allowlist-reconciler.yml`. `build-synapse-s3.yml` stays personal — it builds the
Matrix image. `trivy.yml` is copied to both.

**On the triplication.** cert-manager, Traefik, Kyverno, Tetragon, Grafana and ESO end up
configured three times across three repos, once per cluster. That is the dependency-direction
rule (§3) doing its job rather than an accident: a shared instance is a shared blast radius,
and a hub with credentials to every cluster is exactly what the split removes. The cost is
that a CVE in any of them is three PRs.

**Owner: the `Corey-Alan-Consulting` org**, alongside `platform-infra`, not the personal
`NX211` account that holds `homelab-infra`. The plane split is the reason the repo exists, so
the repo lives on the business side of it. Worth settling before creation rather than after:
moving orgs later rewrites every ArgoCD `repoURL`, the CI secrets, the Renovate installation
and the `git filter-repo` remotes.

**On the name.** `staging-infra` was considered and rejected. It describes the staging estate
accurately and the rest of the repo poorly — `provisioning/` reconciles live customer
tenants, and the trusted build tier is not staging either. `business-infra` names the plane,
matches the `<scope>-infra` convention the other two repos already follow, and survives the
implementation changing, the same way `homelab-infra` does not say `k3s`.

---

## 5. Evidence pipeline

### 5.1 Generate — kube-apiserver audit policy

Set declaratively in the Talos machine config, rendered by the CAPMOX template:

```yaml
cluster:
  apiServer:
    auditPolicy:
      apiVersion: audit.k8s.io/v1
      kind: Policy
      omitStages: ["RequestReceived"]
      rules:
        # Drop the high-volume control-plane chatter first — otherwise it is 90% of the log.
        - level: None
          users: ["system:kube-scheduler", "system:kube-controller-manager", "system:apiserver"]
          verbs: ["get", "list", "watch"]
        - level: None
          resources:
            - group: "coordination.k8s.io"
              resources: ["leases"]
            - group: ""
              resources: ["events", "endpoints"]
        - level: None
          nonResourceURLs: ["/healthz*", "/readyz*", "/livez*", "/version", "/metrics"]

        # The rules an assessor actually reads.
        - level: RequestResponse
          resources:
            - group: ""
              resources: ["secrets", "serviceaccounts/token"]
            - group: "rbac.authorization.k8s.io"
              resources: ["*"]
        - level: RequestResponse
          resources:
            - group: ""
              resources: ["pods/exec", "pods/attach", "pods/portforward"]

        # Everything else that changes state.
        - level: Metadata
          verbs: ["create", "update", "patch", "delete", "deletecollection"]
        - level: Metadata
```

**Verify at implementation:** the on-node path Talos writes the audit log to (expected under
`/var/log/audit/kube/`) and the rotation flags it sets. Confirm with `talosctl` on the first
control-plane node before wiring the collector, rather than assuming the path.

### 5.2 Ship — Grafana Alloy

The business cluster uses **Alloy**, not Promtail. Promtail is end-of-life; there is no
reason to stand up a retired agent on a new cluster. The personal cluster's existing
`promtail` app can migrate on its own schedule.

The audit log is a **host file on control-plane nodes**, so pod discovery will never find
it. It needs a DaemonSet with control-plane tolerations, a host mount of the audit
directory, and a `local.file_match` → `loki.source.file` → `loki.write` chain that stamps a
distinguishing label (e.g. `job="kube-audit"`) for the retention rule below.

Also worth routing into the same store while Alloy is being configured: **ArgoCD sync
events**, which are Kubernetes Events and expire in an hour by default. They are the
"who deployed what, when" half of the change-management trail that GitHub PRs do not cover.

### 5.3 Retain — Loki on business SeaweedFS

The current Loki (`argocd/applications/loki.yaml`) is `retention_period: 30d`,
`storage.type: filesystem`, `replication_factor: 1` on a 50Gi `local-path` PVC. The business
cluster's instance changes three things: S3 storage against the business SeaweedFS, a
365-day stream for the audit job, and a bucket that the `bucket-init-job` creates alongside
the staging buckets.

```yaml
loki:
  storage:
    type: s3
    s3:
      endpoint: <business seaweedfs s3 service>
      s3forcepathstyle: true
      # credentials via ESO from the seaweedfs-s3-config identity
  limits_config:
    retention_period: 720h          # 30d default for application logs
    retention_stream:
      - selector: '{job="kube-audit"}'
        priority: 1
        period: 8760h               # 365d — ADR-0017 audit-window requirement
  compactor:
    retention_enabled: true
```

**Known weakness, carried as accepted interim risk in ADR-0022.** The SeaweedFS chart
defaults to `replication: 000` (single copy) and there is no object-lock equivalent, so on
one Proxmox host the audit store has neither redundancy nor tamper-evidence. Two follow-ups,
neither blocking the split:

1. Raise SeaweedFS replication once there is more than one volume server.
2. Add a scheduled copy of the `kube-audit` stream to a GCS bucket with a retention policy.
   That is what makes "these records cannot be altered" answerable.

### 5.4 Evidence coverage after this work

| Layer | Source | Status after |
|---|---|---|
| Control-plane API actions | kube-apiserver audit → Alloy → Loki | **new** |
| Node OS / machine | Talos API (`talosctl logs`), `machine.logging.destinations` | **new** |
| Runtime behaviour | Tetragon | existing |
| Admission decisions | Kyverno PolicyReports + policy-reporter | existing |
| Vulnerabilities | Trivy Operator | existing — **but see the caveat below** |
| Build provenance | Tekton Chains → Fulcio/Rekor | **newly wired** — see the caveat below |
| Build / approval history | Tekton Results | **verify deployed + retention** |
| Deploy history | ArgoCD events → Loki | **new** (§5.2) |
| Change management | GitHub PR + branch protection | existing |
| Retention & immutability | Loki 365d on SeaweedFS | **partial** — see §5.3 |

**Falco is deliberately not adopted** — it overlaps Tetragon at the syscall layer and adds
a second thing to tune and evidence for no new coverage.

**Vulnerability coverage did not include any Artifact Registry image.** The chart
defaults `useGCRServiceAccount: true`, which routes GCR/AR authentication through the GCP
metadata server. k3s has no metadata server, so the attempt could not succeed — and taking
that path meant trivy-operator never fell back to the workload's `imagePullSecrets`. Scan
jobs were created with no credentials and every AR image failed `DENIED: Unauthenticated
request`, which in a report is indistinguishable from an unscannable image. 407
VulnerabilityReports existed; **zero** were for a `pkg.dev` image, i.e. none of the
first-party application images. Fixed by disabling that flag — though it took two attempts: the first set the value under
`operator`, which the chart never reads, so ArgoCD reported Synced while the rendered
ConfigMap was unchanged. Helm ignores unmatched values keys silently; only the rendered
output is evidence.

Scope was also widened to include `capturly-live`. It had been
`staging,provisioning` — the namespaces feeding the Port scorecard — but that is a
reporting rationale rather than a risk one, and it excluded the only internet-facing
namespace here, running two first-party Artifact Registry images. Note those two are still
pinned to `:latest` rather than a digest, so what gets scanned is whatever the tag resolves
to at scan time; pinning them is tracked separately.

**Build provenance was claimed here before it existed.** Chains ran from Phase 0
onward but signed nothing for 51 days: the operator creates `signing-secrets`
empty, so its x509 signer never configured, and Chains logged the failure at
`warn` and continued. It still annotated every TaskRun
`chains.tekton.dev/signed: "true"` — which means "reconciled", not "attested" —
so the gap was invisible on the objects and in this table. Keyless signing via
GCP-federated Fulcio/Rekor is now wired (`tekton/chains/`), but this row stays
provisional until `cosign verify-attestation` passes against a real build image.
Nothing should gate on the annotation; `tekton/chains/README.md` has the check
that settles this row.

---

## 6. Registry

Staging keeps pulling the **same GCP Artifact Registry digest prod pulls**
([ADR-0004](../../../framework/decisions/0004-digest-pinned-promotion.md),
[ADR-0006](../../../framework/decisions/0006-build-once-deploy-many.md)). Harbor is not
introduced: it overlaps Artifact Registry on storage, RBAC and scanning, duplicates Trivy
Operator, and putting a second registry in the promotion path creates a system whose failure
mode is "staging validated an image that is not the one prod runs."

- **Spegel** — stateless DaemonSet, node-to-node image sharing keyed by digest. Removes
  repeated WAN pulls on reschedule and rebuild. No storage, no database, no effect on digest
  identity. Deploy with the cluster.
- **Zot** — one deployment plus a PVC, OCI-native, so Cosign signatures and Chains
  attestations replicate intact as OCI artifacts. Add **only if** offline rebuild becomes a
  real requirement.
- **Harbor** — trigger-gated on the same pattern ADR-0018 uses for Kratix and Port: adopt
  when managed-hosting is productized and per-tenant registry RBAC and quotas are genuinely
  needed.

---

## 7. Gitea

Stays on the personal cluster, `authoritah.io`, where it already runs. Three roles:

1. **Pull-mirror DR of GitHub.** Gitea's native pull mirrors fetch branches, tags and LFS on
   a schedule. Mirrors are pull-based, so no business system depends on Gitea and rule §3
   holds; recovery from a GitHub outage is a deliberate manual re-point. Mirrors carry git
   only — pair with `gickup` for breadth across repos and `github-backup` for issue/PR
   metadata, which is the part a mirror silently omits.
2. **Personal-plane forge.** `workbench`, `workbench_roles`, dotfiles, `homer-icons`,
   scripts, notes — anything that should not live in a business-audited GitHub org.
   Gitea Actions (act_runner) is sufficient CI for these.
3. **Internal package registry.** Helm charts and generic artifacts.

**Not** the business forge. The toolchain is GitHub-coupled by design (PaC GitHub App,
Tekton Triggers GitHub interceptor, ARC, `gitops-trigger` GitHub App JWT), and branch
protection is the separation-of-duties control ADR-0018 depends on.

**Not** a Verdaccio replacement. The hidden uplink token in `build-registry-proxy/` is
precisely what lets untrusted pods install private packages with no credential of their own;
Gitea's npm registry does not reproduce that property.

Because Gitea now carries DR value, **it needs its own backup and a tested restore** — a
mirror of a lost upstream is worth exactly what its own durability is worth. It currently
has neither.

**Deliberately deferred:** hosting the Kratix `GitStateStore` (`Corey-Alan-Consulting/kratix-state`)
or the rendered-manifest repos on Gitea. It would make the staging loop fully local, but it
puts Gitea in the business reconcile path — a new in-scope system to evidence, and a
violation of §3. Revisit only if GitHub API dependency in the reconcile path actually bites.

---

## 8. Phase 0 — policy fixes that ship first

These are defects found while designing the split. They are worth fixing on the current
cluster immediately; they do not wait for new hardware.

1. **`staging` is not in the business plane.** `staging/namespace.yaml` carries
   `environment: staging` only. Every NetworkPolicy and namespace-scoped Kyverno policy
   selects on `plane: business`, so the entire staging estate is currently outside the
   boundary meant to fence it. Add the label — and add a Kyverno policy requiring it, so the
   gap cannot silently recur.
2. **`restrict-image-registries-business` would reject the staging images.** It allows
   `ghcr.io/nx211/*` and `ghcr.io/actions/*`; the staging apps pull from
   `us-central1-docker.pkg.dev`. Adding the label in (1) without fixing this **will block
   staging deploys** — do them in the same change.
3. **Signature verification is scoped by a placement label, so it never sees the artifact.**
   This was twice described as a missing attestor entry. It is not: `plane: business`
   answers *"does this namespace move to the Talos cluster?"*, and using it to scope
   supply-chain policy makes coverage a side effect of migration bookkeeping. The two sets
   have already diverged —

   | Namespace | `plane: business` | Artifact Registry pods | Chains-signed |
   |---|---|---|---|
   | `staging` | yes | 23 | none — pushed by app-repo GitHub Actions |
   | `provisioning` | no | 1 — the engine | the only Tekton-built image |
   | `capturly-live` | no | 2 | no |

   The one image Chains protects sits outside every policy, while the namespace the policy
   does cover runs 23 unsigned ones. Adding an attestor changes nothing, and labelling
   `provisioning` makes it worse: five of its six images are outside the
   `restrict-image-registries-business` allowlist, which fails **closed**.

   **Fix: scope signature verification by artifact, registry restriction by namespace.**
   Provenance is a property of the image — it should hold wherever the image runs,
   including after the split — whereas "what may run here" genuinely is a placement
   question. `kyverno-policies-business/verify-tekton-provenance.yaml` is therefore
   cluster-wide with no `namespaceSelector`, and its `imageReferences` glob is the security
   boundary: it must name only repos Tekton signs. Widening it to
   `us-central1-docker.pkg.dev/*` would reject all 23 staging pods on their next restart.

   It ships as **Audit** — every tag in the engine repo predates the signing fix, so
   nothing carries an attestation yet and Enforce would reject the running pod. Flip to
   Enforce (together with `mutateDigest: true`, which Kyverno requires to be `false` under
   Audit) once a build produces a signed image and the PolicyReport is clean.

   Chains signs as one cluster-wide identity, `homelab-chains-signer@platform-infra-prod`
   with the `accounts.google.com` issuer — **not** the per-build ServiceAccount an earlier
   draft of this item assumed.

   **Kyverno needs its own registry credential.** It fetches the manifest, signature and
   attestation itself, under its own ServiceAccount, which cannot read Secrets outside the
   `kyverno` namespace — so a workload's `imagePullSecrets` are invisible to it. Without
   credentials every Artifact Registry image reports `DENIED: Unauthenticated request`,
   which in a PolicyReport is **indistinguishable from an unsigned image**. It reads AR
   with `kyverno-ar-pull`, a dockerconfigjson ESO refreshes every 2m from the federated
   `ar-puller` token (15m life). It first federated in-process through Kyverno's `google`
   provider, but that token source dies with "context canceled" about an hour after first
   use (2026-10-07, 2026-12-23; `kyverno-policies-business/registry-auth-ar-pull.yaml`).
   A stored token can lapse; nothing scrapes ESO here, so a lapse shows up as
   `KyvernoImageVerificationSystemicallyFailing` (every check fails, none pass).

   **Final shape.** The narrow glob and the stored registry credential are both stages, not the
   destination. Recording the target so the direction stays legible:

   | Stage | State | What it unblocks |
   |---|---|---|
   | 1 — now | Provenance scoped by artifact; Kyverno reads AR with the ESO-refreshed pull secret; Audit | Tekton output is verifiable at all |
   | 2 — next | Every *first-party* image signed, not just Tekton-built. The eight staging AR images are signed by nothing today, which is exactly why the glob must stay narrow. `cosign sign` in the app-repo workflows, mirroring the four that already sign `ghcr.io/nx211/*` | Enforce, and a glob that can widen safely |
   | 3 — end state | **Zot in-cluster** (§6) as the source of truth for internal images | References point in-cluster, so verification needs no external registry credential at all — the problem disappears rather than being solved once per cluster |

   Stage 3 is why a pull-through mirror is not a shortcut for stage 1: node-level mirroring
   (`registries.yaml`) redirects *containerd*, while Kyverno resolves the registry named in
   the image reference. Only moving the reference in-cluster removes the credential.
4. **Loki retention is 30d against a ~1yr requirement** (§5.3). Applies to the current
   cluster too, for as long as it hosts the build platform.

---

## 9. Phased rollout

| Phase | Work | Done when |
|---|---|---|
| **0** | The §8 policy fixes, on the current cluster | staging is in-plane, registry + signature policies match reality, no PolicyReport regressions |
| **1** | Proxmox prep + CAPMOX management cluster; Talos image with gVisor/Kata extensions; **verify nested virt for Kata**; **Proxmox CSI driver** (§2.2) once the cluster is up | `talosctl` reaches a booted cluster; a pod runs under each RuntimeClass; **a test PVC binds and still holds its data after the worker it landed on is replaced** |
| **2** | Business-cluster platform: ArgoCD, ESO (new Bitwarden machine account), cert-manager, **MetalLB**, **Gateway API CRDs**, Traefik (Gateway provider, §2.4), CNPG, SeaweedFS, Kyverno, Tetragon, Trivy, monitoring + Alloy | new ArgoCD healthy; a test **`HTTPRoute`** issues a certificate on the MetalLB VIP, and a Traefik upgrade completes with no ingress gap |
| **3** | Audit pipeline: machine-config audit policy, Alloy host scrape, Loki S3 + 365d stream, ArgoCD events | `{job="kube-audit"}` queryable in the business Grafana; an `exec` into a pod appears with `RequestResponse` |
| **4** | Repo split (`git filter-repo`), business ArgoCD re-pointed, CI secrets re-created, `STAGING_GITHUB_REPO` re-pointed | a full build → staging → promote cycle succeeds end to end on the new repo |
| **5** | Move Tekton + build namespaces + registry proxies + ARC; move `staging-apps`; move Kratix/Restate/Metacontroller/provisioning; register the second Kratix `Destination` | untrusted and trusted builds both run on Talos; staging serves on the new Traefik |
| **6** | CoreDNS split; delete the business estate from k3s; retire `node-bootstrap/`; Gitea mirror + backup | no `plane: business` namespace remains on k3s; mirrors current; a Gitea restore has been tested |

Phase 4 is the only irreversible-feeling step. Keep the old workflows disabled rather than
deleted until a promotion has succeeded end to end on the new repo.

---

## 10. Open, not decided

- ~~**Personal cluster's future.**~~ **Decided 2026-09-07** — it becomes Talos on Proxmox
  too, on `blacktalon` alone, with the three R630s retired. That is a data migration rather
  than a rebuild (113 TB in the ZFS pool, 36 node-pinned PVCs), so it is scoped separately in
  [`personal-cluster-consolidation.md`](personal-cluster-consolidation.md). It does not
  change anything here: §1's "keeps everything it runs today" still holds for *what* the
  personal cluster runs, only the node count and host OS change.
- **HA.** Neither cluster gains it. A single Proxmox host means the business control plane
  has a single physical failure domain regardless of three control-plane VMs.
- **Tekton Results history.** Reset on migration, or exported first — decide in Phase 5.
  If any of it is audit evidence, it must be exported.
- **`platform-infra` holds a homelab cluster reference.**
  `argocd-clusters/homelab-cluster-externalsecret.yaml` points GKE's ArgoCD at the personal
  cluster. That is a business-to-personal dependency, the direction §3 forbids, and it
  predates this design. Confirm whether it is still live and retire it if so.
- **Offsite audit copy.** The GCS mirror of the `kube-audit` stream (§5.3) is the treatment
  for the accepted evidence-durability risk. Not scheduled.
