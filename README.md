## Overview

A one-liner, so what? A home cluster running media, monitoring, and home-automation workloads on a 3-node cluster, ~50 HelmReleases and GitOps.

Little bit more detailed, this is a mono repository for a single Kubernetes cluster. Used as a learning project that provides a hands-on approach for Kubernetes cluster configurations and test best practices. Adherence to Infrastructure as Code (IaC), GitOps and CI/CD practices keeps me from having to tend to the cluster manually.

Through this journey I've ended up with the following tool stack:

- **OS and Kubernetes**: [Talos Linux](https://www.siderolabs.com/talos-linux) and [Kubernetes](https://kubernetes.io).
- **GitOps and CD**: [Flux](https://fluxcd.io) with multiple Kustomization roots, leveraging `dependsOn` and health checks for upgrade ordering and recovery.
- **Package Management and Overlays**: [Helm](https://www.helm.sh) and [Kustomize](https://kustomize.io).
- **Dependency Management and CI**: [Renovate](https://www.mend.io/renovate/) for automated dependency bumps and [GitHub Actions](https://docs.github.com/actions) for PR validation.
- **Toolchain**: [mise](https://mise.jdx.dev) (monorepo config under `.mise/config.toml` + `kubernetes/.mise.toml` + `talos/.mise.toml`), [hk](https://hk.jdx.dev) for pre-commit and CI checks (including `flate test` and Talos config validation) and [flate](https://github.com/home-operations/flate) for the GitOps diff on PRs. Talos node management runs on [Nushell](https://www.nushell.sh) (`talos/talos.nu`), with the mise tasks as argument shims.

This isn't a turnkey "production cluster" or "enterprise-at-home" template — it's my actual home cluster and pretty boring (intentionally), with all the inconsistencies that come from evolving a real system. Read it for ideas, not prescription.

Recognizing constraints is an important step in sustainable design and as such different principles have been applied at different times. I generally, however, keep to the same philosophical approaches.

1. **Declarative ordering over procedural workarounds.** Multi-step upgrades should be handled by Flux and rely on dependsOn and health-checks, avoid "merge, wait and merge again" approaches.
2. **Filenames describe what's inside, directories describe where it belongs.** Manifests are named after their resource `kind:` in kebab-case. Namespace and HelmRelease names are reflected in the directory path, not duplicated in filenames.
3. **One source of truth.** Avoid duplication of configuration and logic, use tools like Kustomize and Helm to templatize and reuse common patterns. local (pre-commit), CI (GitHub Actions) and runtime (Flux) run the same checks against the same configs. DRY when patterns repeat; accept duplication when they don't.
4. **Cattle, not pets.** Kubernetes presumes disposability and immutability of workloads, that mindset extends to the cluster and to the hardware it runs on.

## Cluster

### Topology

- **Control plane + etcd + Ceph OSD/mon:** talos-node01 / talos-node02 / talos-node03 (clean 3-member quorum).
- **Worker / NAS:** `talos-stor01` - stor01 carries `mcf.io/role=storage` as **both** a `nodeLabels` label and a
  `registerWithTaints` `PreferNoSchedule` taint. `nfs-server` pins to it by that **label**
  (not hostname — survives rebuilds). Media lives on 5 SATA disks matched by filesystem label.

### Core components

- **OS:** Talos Linux on bare metal, declared via templated machine configs in `talos/`.
- **Hardware:** GMKtec G3+ mini PCs (Intel N150, 32GB RAM), NVMe drives partitioned for etcd + Ceph fast pool.
- **Networking:** Cilium for CNI, Envoy Gateway for north-south ingress.
- **Storage:** Rook-Ceph for block, kopiur for backup orchestration. mergerfs+nfs-server for bulk media on a single node.
- **Databases:** CloudNativePG for Postgres workloads.
- **Secrets:** External Secrets Operator pulling from an external store. Talos machine secrets are the `talosctl gen secrets` bundle, stored as a single 1Password document and resolved into the machine configs at render time via `secret://` / `pem://` references.
- **Certificates:** cert-manager with external-dns wiring DNS challenges.
- **Observability:** kube-prometheus-stack + Grafana + Fluent-bit + VictoriaLogs.
- **Image lifecycle:** Renovate (versions) and tuppr (in-cluster upgrades).

### Directory structure

```sh
kubernetes/
├── apps/<namespace>/<app>/         # one HelmRelease's worth of manifests per directory, per app
│   ├── flux-kustomization.yaml     # Flux Kustomization CR(s) — the unit Flux reconciles
│   └── resources/                  # the workload itself: HelmRelease, ConfigMap, Secret, ...
├── components/                     # shared kustomize components included by multiple apps
└── flux/config/                    # the bootstrap-source Flux reconciles from
talos/
├── cluster.yaml                    # base machine config, every node
├── controlplane.yaml               # control-plane overlay, patched over the base
├── worker.yaml                     # worker overlay, patched over the base
├── nodes/                          # per-node overrides
├── schematic.yaml                  # Talos image schematic
└── talos.nu                        # node management commands, driven by mise tasks
```

`kubernetes/apps/<namespace>/kustomization.yaml` is the per-namespace release manifest — comment out an app to disable it without deleting files.

### GitOps workflow

1. Renovate opens PRs for tool/image/chart updates on its schedule.
2. GitHub Actions runs lint (hk-aware) and `flate diff` (offline render of branch vs. main) on every PR. The diff is posted as an upsertable PR comment, refreshed on every push.
3. Reviewer (me) merges. Flux reconciles `kubernetes/flux/config/` on its interval, walks the Kustomization graph, applies changes in `dependsOn` order with health-gating.
4. Drift is recovered automatically — Flux owns the cluster, the cluster doesn't own itself.

#### Flux Reconciliation Graph

```mermaid
flowchart LR
    A["Kustomization\nrook-ceph"]
    B["Kustomization\nrook-ceph-cluster"]
    C["HelmRelease\nrook-ceph"]
    D["HelmRelease\nrook-ceph-cluster"]
    E["Kustomization\nworkload"]
    F["HelmRelease\nworkload"]

    A -->|Creates| C
    B -->|Creates| D
    B -.->|Depends on| A
    E -->|Creates| F
    E -.->|Depends on| B
```

### Networking

- **CNI:** Cilium with kube-proxy replacement, eBPF dataplane.
- **Ingress:** Envoy Gateway for HTTP(S), with cert-manager issuing certificates via external-dns DNS-01 challenges.
- **DNS:** external-dns publishes records to Cloudflare (public) and UniFi (internal).
- **Tunnels:** cloudflared exposes selected internal services without opening firewall ports.
- **Cluster DNS:** CoreDNS.

```mermaid
flowchart LR
    ISP["ISP\n1Gbps"]
    UDM["UDM Pro"]
    SW["USW Enterprise 24 PoE"]
    FLEX["USW Flex 2.5G"]
    NAS["Kubernetes\n1 Node+NAS"]
    K8s["Kubernetes\n3 Nodes"]
    DEV["Devices"]
    WIFI["WiFi Clients"]

    subgraph TOPOLOGY [Topology]
        direction LR
        ISP -.->|WAN| UDM
        UDM -- 10G --- SW
        SW -- 2.5G --- FLEX
        FLEX -- 2.5G --- K8s
        FLEX -- 2.5G --- NAS
        SW -- 1G --- DEV
        SW -- 1G --- WIFI
    end
    style TOPOLOGY fill:transparent,stroke:#fff,stroke-width:0px,rx:0,ry:0,padding:20px;
```
