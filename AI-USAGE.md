# AI usage

## Tools and how I used them

**One tool: Claude Code (Claude Opus 5.5), in the Claude desktop app, for every part.** The brief expects heavy AI use, and this was heavy: Claude Code wrote most of the code and docs. It also had a shell on my machine (Docker, the k3d cluster, `gh`), so it ran what it wrote: unit tests, `helm lint`, `actionlint`, Semgrep, Trivy, the reclaim drill, `verify.sh`, k6, and CI runs on GitHub.

I worked with it the way I would lead a fast engineer: I set the order of work, made the calls, and gated progress.

- **Plan before code.** I asked for the brief explained and a staged plan before any file existed, and every stage followed that plan.
- **Stage gates.** No stage started until I had seen the previous one's result and said go.
- **The decisions were mine:**
  - Python for the service;
  - accepting the plan's choice of Parts 4 + 6 (and cutting 5);
  - the repo name;
  - a repo-local GitHub noreply identity, once it flagged that my machine's git identity is my employer's;
  - delaying this document until the work was done;
  - when the drafted version of this file undersold the AI's share, keeping it accurate rather than flattering.
- **Evidence, not claims.** Every result in these docs points at something checkable: green CI runs, a deliberately failing SAST run, k6 output, and the Grafana screenshot (which I had it take itself).

The rule that shaped the result: **nothing counts as done until it has been run.** Every fix below came from a test or measurement that disagreed with what the AI expected, not from reading code.

## Prompts that moved the work forward

1. *"Explain the take-home in this repo; I haven't read it yet."* → a walkthrough of all seven parts and the package files, then *"Make a plan first"* → a staged plan with the risky parts called out up front (spot/on-demand placement under a drain; the Part 3 bugs to verify, not assume). Everything afterwards followed that plan, one stage at a time.
2. *"Continue with stage 4."* (Helm + ArgoCD + drill). It was short, but the plan already said *prove the placement under a drain, don't trust the theory*. Following that turned up the problems now listed in the [README](README.md#design-decisions-and-trade-offs) decisions: a missing `nodeTaintsPolicy`, scale-down leaving no on-demand pod, a single-replica ingress on the drained node. None of them was visible from the YAML.
3. *"Take the Grafana screenshot yourself."* → a headless Chromium screenshot of the dashboard over the exact time range of the load test. Later, re-reading the brief while writing the README showed that LOADTEST.md still lacked max RPS and the bottleneck; the capacity test that followed found the collapse described below.

## Where the AI was wrong, how it was caught, what we did

**1. Health checks on the request threads: the service collapsed under load (the most important one).**
- *What it wrote:* the app served `/healthz` and `/readyz` from the same 4 gunicorn threads as `/api/quote`, with the comment *"Threads keep /healthz and /readyz answering while a quote request is burning CPU."* That is only true while fewer than 4 requests are in flight.
- *How it was caught:* a stepped capacity test. At 80 req/s offered, throughput dropped to **0** and 49% of requests timed out. Pod events showed `Liveness probe failed … context deadline exceeded` followed by `Killing`: the probes waited behind queued requests, and the kubelet restarted pods that were only busy, so the survivors got even more load.
- *Fix:* the kubelet now probes a tiny server on its own thread and port (8081).
  - Measured: with 200 queued requests, `/healthz` on the main port took > 5 s; the probe port answered in 26–52 ms.
  - The same capacity test afterwards: a flat ceiling at ~95 req/s and 0 restarts.

**2. "DNS is not blocked" (Part 3).**
- *What it concluded:* curl failed with error 7 (connect), not 6 (resolve), and a first `nslookup` from a debug pod worked. So the AI concluded that the default-deny policy did not block DNS, and that only `web` needed allowing.
- *How it was caught:* the same `nslookup` failed a minute later. A fresh pod that queried at second 0 and again at second 5 got an answer, then `Connection refused`. k3s's policy controller needs a few seconds to program a new pod; the smoke job resolved the name in that window.
- *Fix:* an explicit DNS egress rule. A fix relying on that window would have broken on any other CNI. Written up in [TROUBLESHOOTING.md](TROUBLESHOOTING.md#9-networkpolicy-default-deny-with-nothing-allowed).

**3. Guessed instead of measured.**
- **Grafana memory limit.** A 256Mi limit was a guess: Grafana 13 was OOMKilled four times. Measured at ~240Mi steady, so now 512Mi.
- **An `emptyDir` on `/tmp` added "just in case".** The app never writes there, and it made the descheduler refuse to evict ("pod has local storage"), which broke the on-demand guarantee after scale-down. Removed.
- **A `_ready` flag in the first app draft** that nothing ever changed: dead code that looked like a feature. Removed.

**4. Smaller ones, all caught by running things.**
- `20-deploy.sh` reported success while the old image was still running: ArgoCD had not polled yet. It now waits for the exact Git revision.
- The default monitoring values ran five node-exporters on one host, burning ~3 cores for duplicate data. Disabled.
- CI pushed an amd64-only image, so a reviewer on Apple Silicon could not have run it. It now builds amd64 + arm64.
- The first `OPS-ANSWERS.md` was ~2.5 pages against a 1.5-page limit.

**And one it caught for me before anything was written:** the global git identity on this machine is my employer's. Committing with it would have published a work email in a public repo. Claude Code stopped and asked before the first commit; I chose my GitHub noreply address, set for this repo only.

## What I take from it

The AI was fast and mostly right on the first try. The mistakes that mattered all **looked plausible in the code and were only visible at runtime**, under a drain, under overload, or after a restart. So the scripts in this repo do not just apply manifests: they **fail** when the drill drops a request, when `verify.sh` does not print PASS, or when load-test thresholds or placement break. A green run means the claim was checked.
