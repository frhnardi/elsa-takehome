# elsa-takehome

A small Python API shipped the way a platform team would run it:
- built and scanned in GitHub Actions;
- deployed by ArgoCD from its own Helm chart onto a local k3d cluster that simulates spot, on-demand and GPU node pools;
- proven to survive a spot reclaim and to scale out under load.

| Part | Status | Where |
|---|---|---|
| 1. Service + image | ✅ | [`app/`](app/), `ghcr.io/frhnardi/quote-api:<git sha>` |
| 2. GitOps + spot/on-demand placement | ✅ | [`charts/quote-api/`](charts/quote-api/), [`argocd/`](argocd/), `20-deploy.sh`, `25-reclaim-drill.sh` |
| 3. Troubleshooting | ✅ `verify.sh` PASS | [`troubleshoot/fixed-app.yaml`](troubleshoot/fixed-app.yaml), [`TROUBLESHOOTING.md`](TROUBLESHOOTING.md) |
| 4. GitLab → GitHub Actions | ✅ | [`.github/workflows/ci.yml`](.github/workflows/ci.yml), [`MIGRATION-NOTES.md`](MIGRATION-NOTES.md) |
| 5. Karpenter + Cloudflare IaC | ✂️ not done | see [what I cut](#what-i-cut-and-why) |
| 6. Load test + observability | ✅ | [`loadtest/`](loadtest/), [`LOADTEST.md`](LOADTEST.md) |
| 7. Ops questions | ✅ | [`OPS-ANSWERS.md`](OPS-ANSWERS.md) |
| AI usage | ✅ | [`AI-USAGE.md`](AI-USAGE.md) |

## Quick start

Needs Docker only: Docker Desktop, or Docker Engine on Linux/WSL2. Give Docker ≥ 6 GiB of memory.

```bash
git clone https://github.com/frhnardi/elsa-takehome.git && cd elsa-takehome
docker compose up -d
./scripts/run-all.sh
```

`run-all.sh` takes about 20–25 minutes on a first run, most of it image pulls and the 7-minute load test. Afterwards, from the host:

| | |
|---|---|
| API | `curl http://localhost:8088/api/quote` |
| ArgoCD | http://argocd.localtest.me:8088 (user `admin`, password from `./scripts/argocd-password.sh`) |
| Grafana | http://grafana.localtest.me:8088/d/quote-api (anonymous, read-only) |
| Prometheus | http://prometheus.localtest.me:8088 |

`*.localtest.me` is a public DNS name that resolves to 127.0.0.1, so no `/etc/hosts` edits are needed.

To remove everything: `./scripts/99-teardown.sh && docker compose down -v`.

## Architecture

```mermaid
flowchart TB
  subgraph gh["GitHub"]
    repo["repo: elsa-takehome<br/>app/ · charts/ · argocd/"]
    ci["Actions: test + Semgrep → build → Trivy<br/>→ push (amd64+arm64) → cosign → bump tag"]
    ghcr[("GHCR<br/>quote-api:git-sha")]
    repo -- push to main --> ci
    ci --> ghcr
    ci -- "commit image.tag" --> repo
  end

  subgraph host["Reviewer machine (Docker)"]
    compose["docker compose up -d"]
    bootstrap["bootstrap (one-shot)<br/>k3d create · prepare.sh"]
    toolbox["toolbox<br/>kubectl · helm · terraform · k6<br/>./scripts bind-mounted"]
    compose --> bootstrap
    compose --> toolbox
    user(["curl / browser<br/>localhost:8088"])

    subgraph k3d["k3d cluster 'takehome' (k3s v1.36)"]
      lb["serverlb<br/>host :8088 → :80"]
      traefik["Traefik ingress<br/>2 replicas, PDB"]
      subgraph server["server-0 (control plane, no pool label)"]
        argocd["ArgoCD"]
      end
      subgraph spot["agent-0, agent-1: capacity=spot"]
        appS["quote-api pods<br/>(preferred)"]
      end
      subgraph od["agent-2: capacity=on-demand"]
        appO["quote-api pod(s)<br/>(≥1 always)"]
      end
      subgraph gpu["agent-3: node-type=gpu, taint nvidia.com/gpu"]
        ai["troubleshoot/ai-inference"]
      end
      mon["Prometheus + Grafana<br/>descheduler"]
      lb --> traefik --> appS & appO
      mon -. scrape /metrics .-> appS & appO
    end
    bootstrap -- "creates via docker.sock" --> k3d
    toolbox -- "kubectl / helm / k6" --> lb
    user --> lb
  end

  argocd -- "sync charts/quote-api (Helm)" --> repo
  appS & appO -- "pull image" --> ghcr
```

How it fits together:
- `docker compose up -d` starts two containers from one image:
  - `bootstrap` creates the cluster through the Docker socket, attaches the toolbox to the cluster network, and runs `troubleshoot/prepare.sh`;
  - `toolbox` stays up and runs the scripts.
- Scripts started on the host re-run themselves inside the toolbox (`scripts/lib.sh`), so the reviewer needs no local kubectl.
- `20-deploy.sh` installs ArgoCD and two Applications. From then on ArgoCD owns the app.
- A push to `main` → CI builds, scans and signs an image tagged with the full git SHA, then commits that tag to `charts/quote-api/values.yaml` → ArgoCD rolls it out.

<details>
<summary>Bonus: the same service on AWS</summary>

```mermaid
flowchart LR
  users(["users"]) --> cf["Cloudflare<br/>DNS · CDN · WAF"]
  cf --> alb["ALB<br/>(AWS Load Balancer Controller)"]
  subgraph vpc["VPC, 3 AZs"]
    alb --> svc
    subgraph eks["EKS"]
      svc["quote-api Service"]
      subgraph sys["system pool: on-demand (Karpenter)"]
        argo["ArgoCD · ESO · CoreDNS<br/>monitoring agents"]
      end
      subgraph spotp["general pool: spot, weight high"]
        p1["quote-api pods"]
      end
      subgraph odp["general pool: on-demand, weight low"]
        p2["quote-api ≥1 pod"]
      end
      subgraph gpup["GPU pool: spot→on-demand, tainted"]
        inf["inference"]
      end
      svc --> p1 & p2
    end
    p1 & p2 --> rds[("RDS (Multi-AZ)")]
  end
  sm["Secrets Manager"] -. "External Secrets (Pod Identity)" .-> eks
  eks -. "metrics / logs / traces" .-> obs["Amazon Managed Prometheus<br/>+ Grafana · CloudWatch"]
  gha["GitHub Actions (OIDC)"] --> ecr[("ECR")] --> eks
```

</details>

## Script reference

All scripts are idempotent and can be run on their own, from the host or inside the toolbox.

| Script | What it does | When |
|---|---|---|
| `run-all.sh` | Runs every `NN-*.sh` below in order (except 99). | After `docker compose up -d`. |
| `00-wait-cluster.sh` | Waits for the bootstrap container (cluster + `prepare.sh`) to finish; prints its log on failure. | First. |
| `20-deploy.sh` | Installs ArgoCD and the `quote-api` + `descheduler` Applications, waits until ArgoCD runs the commit at the tip of `main`, checks placement and the Ingress. | Part 2. |
| `25-reclaim-drill.sh` | Drains the spot node with the most app pods while curling the API every 0.2 s; shows rescheduling and placement; uncordons. Fails on any failed request. | Part 2. |
| `30-troubleshoot.sh` | Applies `troubleshoot/fixed-app.yaml` and requires `verify.sh` to print PASS. | Part 3. |
| `60-loadtest.sh` | Installs kube-prometheus-stack, runs the k6 ramp through the Ingress while sampling HPA and placement; fails on thresholds, no scale-out, or placement violations. | Part 6. |
| `99-teardown.sh` | Deletes the k3d cluster (`docker compose down` does not: the nodes are sibling containers). | Cleanup. |
| `argocd-password.sh` | Prints the generated ArgoCD admin password. | When opening the UI. |
| `lib.sh` | Shared helpers: run-in-toolbox, logging, ArgoCD wait, placement report. | Sourced. |

## Design decisions and trade-offs

**Placement (Part 2).** One Deployment, no pinning:
- Required node affinity `acme.io/capacity In (spot, on-demand)`: never on the GPU node or the unlabeled k3d server.
- Preferred affinity: spot.
- Hard topology spread on `acme.io/capacity` with `maxSkew: 2`: with 3 replicas a 3/0 split violates it, so at least one pod is always on on-demand, while larger counts still lean to spot (8 → 5/3).
- Per-node spread is soft.
- Found by testing, not theory:
  - `nodeTaintsPolicy: Honor` is required. Without it, draining the on-demand node left a pod Pending: the cordoned node still counted as a domain.
  - A **descheduler** is required. Scale-down 10 → 3 removed every on-demand pod (the ReplicaSet deletes from the most crowded node; spread only applies at scheduling).
- *Trade-off:* after scale-down or uncordon there can be up to ~1 min with zero on-demand pods, until the descheduler runs.

**The drill found an ingress problem, not an app problem.** The k3s Traefik had one replica, and it lived on the drained spot node: 43 of 67 requests failed. It now runs 2 replicas with a PDB, preferring non-spot nodes, and with `requestAcceptGraceTimeout` so a terminating replica finishes in-flight connections. Drills since then: 0 failures.

**GitOps loop.** CI commits the new image tag to `values.yaml`; ArgoCD syncs it. That keeps "what runs" equal to "what is in Git", with no cluster credentials in CI.
- *Trade-off:* every push to `main` is a new image and a rollout, even for unchanged app code; bot commits mean a `git pull --rebase` before each push.
- The repo URL in `argocd/apps/*.yaml` is hard-coded: a fork must change it.

**Probes are served off the request queue.** A capacity test at 80 req/s collapsed the service: `/healthz` queued behind 100 ms CPU requests, timed out, and liveness killed pods that were only busy, so the remaining pods got even more load. The kubelet now probes a tiny server on port 8081 in its own thread (`app/gunicorn.conf.py`); under 200 queued requests it answers in ~50 ms while the main port takes over 5 s. An overloaded pod gets slower; it is no longer restarted.

**App.**
- Python, Flask + gunicorn: one process per pod, 4 threads, because the GIL serializes CPU work and scaling belongs to the HPA.
- The 100 ms of work is measured in **CPU time**, so CPU per request stays constant under throttling and CPU-based HPA is meaningful.
- The image: non-root, read-only root filesystem, pip removed (its vendored setuptools carried a HIGH CVE).

**CI gates that can fail.**
- Semgrep and Trivy (HIGH/CRITICAL with a fix) block the push. A demo branch proves the SAST gate fails ([run](https://github.com/frhnardi/elsa-takehome/actions/runs/49223409696)).
- Images are multi-arch and signed with keyless cosign.
- Details in [MIGRATION-NOTES.md](MIGRATION-NOTES.md).

**Troubleshooting (Part 3).** Nine independent faults, fixed in the workloads. `default-deny` kept, with least-privilege allow rules, and negative tests proving everything else stays blocked.

**Observability (Part 6).**
- The chart ships its own ServiceMonitor, alert and dashboard, rendered only when the Prometheus CRDs exist, so Part 2 does not depend on Part 6.
- The load peak was computed from the HPA settings (8 replicas expected) and the HPA settled at exactly 8.
- Alertmanager is left out (nowhere to send alerts locally); alerts are evaluated and visible in Prometheus.

### What I cut, and why
- **Part 5 (Karpenter + Cloudflare IaC).** The brief asks for at least one of Parts 4–6. I did 4 and 6 because they build on Parts 1–2 (image pipeline, HPA, placement) and can be proven by running them. 5 is validate-only, so it would add less evidence for the same time. Its topics are partly covered in OPS-ANSWERS (Q2 Karpenter interruptions, Q3 Cloudflare caching).
- **OpenTelemetry tracing (bonus).** One endpoint with a fixed 100 ms of work gives little to trace; metrics already answer the questions.
- **SonarQube.** Semgrep needs no server in the harness and fails the build on its own.
- **High availability of k3s add-ons.** CoreDNS and metrics-server stay at one replica. They are not on the request path; in production they belong on an on-demand system pool.
- **A published toolbox image.** `docker compose up` builds it locally from pinned official images (a few minutes, once); publishing it would only save that.

## Troubleshooting notes (reviewer machine)

1. **Port 8088 already in use** (`port is already allocated` in `docker compose logs bootstrap`). Pick another port: `./scripts/99-teardown.sh; INGRESS_PORT=9088 docker compose up -d`. The scripts print the URLs with the chosen port. (I moved the default off 8080 because my own machine had it taken.)
2. **Agents never become ready / "agent failed to get ready".** Docker on a **cgroup v1** host (older WSL2 kernels, some Linux distros): since Kubernetes 1.35 kubelet refuses cgroup v1 by default. `bootstrap.sh` detects it and passes `fail-cgroupv1=false` to kubelet. If it still fails, check `docker info | grep -i cgroup` and the server log: `docker logs k3d-takehome-server-0`.
3. **Pods stuck in `ContainerCreating` or `ImagePullBackOff` on a first run.** First pulls are large (Grafana alone ~500 MB, 8 min on a slow link). The scripts wait 10–15 min for installs. Re-running a script is safe.
4. **A node stays `NotReady` and its log shows `too many open files` / "Waiting for containerd startup".** The host's `fs.inotify.max_user_instances` (often 128) is shared by every container on the machine and runs out with five k3s nodes. `bootstrap.sh` raises it to 512 when lower and restarts the cluster once so every node starts under the new limit. The setting does not survive a host reboot: after one, run `docker compose up -d` again (bootstrap also retries when the k3d load balancer races the nodes on start).
5. **Apple Silicon / arm64.** The app image is published for amd64 and arm64, and the other images are multi-arch.
6. **`docker compose down` and the cluster is still there.** That is expected; use `./scripts/99-teardown.sh` first.
7. **Not enough memory.** About 4 GiB is used with monitoring installed. With less than 6 GiB given to Docker, Prometheus or Grafana can be OOMKilled.

## Notes on the provided files (imperfect hand-off)

- `prepare.sh` labels the first four non-control-plane nodes and leaves the k3d **server node schedulable and unlabeled**. Workloads without required affinity can land there; the app chart requires a pool label.
- `verify.sh` uses `kubectl get endpoints`, deprecated since Kubernetes 1.33: a warning on every run. `30-troubleshoot.sh` filters only that warning; the file is unchanged.
- `ci/legacy.gitlab-ci.yml` holds an AWS key pair. It is AWS's documentation example (`AKIAIOSFODNN7EXAMPLE`), committed unchanged as provided. In a real hand-off I would treat it as leaked and rotate it ([MIGRATION-NOTES.md](MIGRATION-NOTES.md)).
- NetworkPolicy in k3s (kube-router) takes a few seconds to apply to a new pod, so the first packets pass. That made DNS look allowed in Part 3 when it was not ([TROUBLESHOOTING.md](TROUBLESHOOTING.md#9-networkpolicy-default-deny-with-nothing-allowed)).
