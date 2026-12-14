# Part 7: Ops answers

## 1. EKS 1.33 → 1.35, zero downtime

The control plane moves one minor at a time and cannot be downgraded: rehearse everything on staging first.

1. **Pre-checks:** Upgrade Insights clean; no removed APIs in manifests, charts or CRDs; every controller supports 1.35; every workload has ≥2 replicas, a PDB allowing one disruption, and a readiness probe.
2. **Control plane → 1.34, then add-ons** one at a time: vpc-cni, kube-proxy (never newer than the control plane), CoreDNS, EBS/EFS CSI.
3. **Control plane → 1.35**, then the add-ons again, in the same order.
4. **Nodes last**, 1.33 → 1.35 in one rotation (kubelet may lag three minors): managed node groups roll with PDBs respected, Karpenter through AMI drift within its disruption budgets; one pool at a time.

**Top 3 risks**
- **Removed APIs or incompatible controllers.** The cluster upgrades, then the next sync fails. Mitigation: the scan, plus a full ArgoCD sync in staging.
- **Drains that stall or drop traffic.** A PDB with `maxUnavailable: 0`, single-replica services, or surge nodes running out of subnet IPs. Mitigation: audit PDBs and replicas, check free IPs, limit how many nodes rotate at once.
- **Node image changes.** kubelet 1.35 refuses cgroup v1 by default. I hit exactly this with k3d on WSL; any custom AMI must be cgroup v2 (AL2023 or Bottlerocket).

## 2. Spot reclaims paging at 3 AM

Page on user impact and lost capacity, never on one spot node leaving: on spot, that is normal.

- **Page on symptoms:** SLO burn (e.g. `QuoteApiLatencyHigh`), a critical Deployment below desired available replicas for 5 minutes, pods Pending for 10 minutes. These catch real failures whatever the cause; the Part 2 drill shows one reclaim is a non-event for a well-placed service.
- **Mark reclaims as expected.** Karpenter (or the Node Termination Handler) gets the 2-minute interruption notice and drains the node. Expose that as `SpotInterruption{node}`, and have an Alertmanager inhibit rule mute `KubeNodeUnreachable`/`NotReady` for the same `node`.
- **Route by pool.** On-demand node alerts page; spot node alerts open a ticket, with `for: 15m`. A reclaimed node is deleted within minutes and its series disappear, so a spot node still unreachable after 15 minutes is a real fault.
- **Don't miss real failures:** page on pool capacity (Ready nodes below expected for 10 minutes, or more than N interruptions in 10 minutes: a mass reclaim or an AZ problem). Group by cluster and pool so one incident is one page; validate with AWS FIS in staging.

## 3. Cloudflare, mobile LCP 5 s

1. **Split the LCP** with field data (CrUX) and WebPageTest on a mobile profile. High TTFB means cache or origin; otherwise it is the page itself.
2. **Read the headers**, repeatedly, with a mobile UA: `curl -sI -A '<mobile UA>' https://site/`.
   `cf-cache-status: DYNAMIC` means HTML was never eligible (**Cloudflare does not cache HTML by default**: the prime suspect); `BYPASS`, a rule or cookie skipped it; constant `MISS` with `age: 0`, a fragmented key or short TTL. Also check `cache-control`, `set-cookie`, `vary`, `cf-ray`.
3. **Rules, in evaluation order:** is there a Cache Rule making HTML eligible, with an Edge TTL? Is it overridden by bypass-on-cookie, Page Rules, Workers or APO? Do query strings (`utm_*`, `gclid`) or the device type split the cache key?
4. **Origin directly** (`curl --resolve`, `-w %{time_starttransfer}`): CMS headers such as `private`, `no-store` or `max-age=0`; a `Set-Cookie` on every page; `Vary: User-Agent`; slow TTFB.
5. **Fix and verify:** HTML Cache Rule with `stale-while-revalidate`, marketing parameters out of the cache key, no session cookies for anonymous users, purge on deploy. Confirm `HIT` with a growing `age`, the hit ratio, then field LCP. If TTFB is fine but LCP is not: the hero image (size, AVIF, `fetchpriority="high"`, not lazy-loaded).

## 4. Application secrets on EKS

| | External Secrets Operator + Secrets Manager | SOPS / Sealed Secrets in Git |
|---|---|---|
| Source of truth | Secrets Manager; Git holds references only | Encrypted values in Git |
| Rotation / revoke | Change once; ESO refreshes every cluster | Re-encrypt and commit per cluster; old values stay in history |
| Access, audit | IAM per service; CloudTrail logs every read | Anyone with the key reads everything |
| Dependency, cost | AWS API (synced Secrets survive an outage); ~$0.40 per secret per month | None; free |

**Pick: External Secrets Operator + Secrets Manager**, authenticated with EKS Pod Identity (no static keys, as with the OIDC push in `MIGRATION-NOTES.md`).

One `ClusterSecretStore` per cluster, scoped by IAM to `prod/<cluster>/*`; `ExternalSecret` objects ship in the Helm charts through ArgoCD; KMS envelope encryption for etcd, and RBAC that keeps `get secrets` from humans.

With several production clusters, central rotation, per-service access and an audit trail outweigh the small cost and the AWS dependency. SOPS suits one cluster, but rotation and revocation get worse with each cluster added.
