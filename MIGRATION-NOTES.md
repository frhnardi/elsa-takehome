# Migration notes: GitLab CI → GitHub Actions

Source: [`ci/legacy.gitlab-ci.yml`](ci/legacy.gitlab-ci.yml) (kept unchanged for reference).
Result: [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

Evidence:
- Green run on `main` (test, Semgrep, Trivy, push, sign): https://github.com/frhnardi/elsa-takehome/actions/runs/49222939838
- **The gate failing on purpose**: branch [`demo/sast-gate-fails`](https://github.com/frhnardi/elsa-takehome/tree/demo/sast-gate-fails) adds an `eval()` on user input. Semgrep fails, and the image job is skipped, so nothing is built or pushed: https://github.com/frhnardi/elsa-takehome/actions/runs/49223409696

## What changed and why

| Legacy practice | Replaced with | Why |
|---|---|---|
| AWS access key + secret **hard-coded** in `variables:` | Nothing in CI needs AWS today. For a job that does, use GitHub OIDC → an IAM role via `aws-actions/configure-aws-credentials` (no stored key at all) | Static keys in a repo leak through every fork, clone and log. Even "example" keys teach the pattern. OIDC credentials expire within the hour and are scoped to one repo and branch |
| `sonar_check` with `allow_failure: true`, only on `master` | Semgrep with `--error`, on every push and PR, and the image job `needs:` it | A scan that cannot fail is decoration. Running it on PRs catches issues before merge instead of after |
| Sonar, scanner CLI 4.6 | Semgrep OSS 1.189 from a pinned image, rulesets `p/python`, `p/dockerfile`, `p/secrets`, `p/github-actions` | No server to host or token to manage, fast, and it also lints the workflow itself (script injection, unpinned actions). SonarQube CE is the right call when you need its quality-gate dashboards; here a blocking scanner was the requirement |
| `npm test \|\| echo "tests flaky, continuing"` | Tests run in the Dockerfile `test` stage; any failure fails the build | Swallowing failures hides real regressions. Flaky tests get fixed or quarantined explicitly, not ignored for everyone |
| `node:16`, `docker:20.10`, `kubectl:1.24`, `sonar-scanner:4.6` | Current, pinned versions; actions pinned to full commit SHAs | All four are end-of-life. Tags are mutable, so a compromised tag would run in our pipeline; a SHA cannot change |
| Docker-in-Docker service + `docker login -p` on the command line | Buildx on the runner, `docker/login-action` with the short-lived `GITHUB_TOKEN`, `packages: write` only on the job that pushes | No privileged DinD, no password in process args or logs, least-privilege token per job |
| Only `:latest`, rebuilt on every merge | Tag = full git SHA, no `latest` | `latest` is not reproducible and cannot be rolled back to. The GitOps repo pins an immutable tag |
| No image scanning | Trivy gate on **fixable** HIGH/CRITICAL | See "Exceptions" below for the unfixed-CVE policy |
| No provenance | Keyless cosign signature (GitHub OIDC → Fulcio, logged in Rekor) | Anyone can verify the image came from this workflow on `main` (command below) |
| `deploy_prod`: `kubectl set image ... :latest` with a kubeconfig stored in a CI variable, `when: manual` | **Not migrated as a push deploy.** ArgoCD pulls from Git (Part 2); CI's only job is to publish an image and record its tag in Git | CI never holds cluster credentials. The cluster state is whatever is in Git, so deploys are reviewable and revertible with `git revert` |
| `only: master` on everything | `main`; PRs run test + SAST + scan but do not push | Feedback before merge; publishing only from the protected branch |

## Exceptions, stated openly

- **`toolbox/Dockerfile` runs as root** (`nosemgrep: dockerfile.security.missing-user.missing-user`). It drives k3d through the host Docker socket, which is root-equivalent whatever `USER` says, and it never runs in the cluster. The app image runs as UID 10001.
- **Trivy uses `--ignore-unfixed`.** The Debian base has HIGH CVEs without an upstream fix. Gating on them would keep every build red with nothing anyone can do. Fixable ones block. The full report is still in the job log. Next step if this were production: a distroless or Chainguard base to shrink that list.
- The only fixable finding (setuptools CVE-2025-47273) came from the base image's own `pip`. The runtime image now removes pip entirely.

## Migrating the GitLab CI variables and secrets of a real project

1. **Inventory first.** Export the project and group variables (`GET /projects/:id/variables`, `GET /groups/:id/variables`) and record for each: masked/protected flags, environment scope, who uses it.
2. **Delete instead of migrate where possible.**
   - Cloud keys (`AWS_*`) → OIDC role per repo and environment, trust policy limited to `repo:<org>/<repo>:environment:production`.
   - `CI_REGISTRY_*` → `GITHUB_TOKEN` with `packages: write`.
   - `KUBECONFIG_CONTENT` → removed; ArgoCD pulls, CI no longer talks to clusters.
3. **What remains goes to GitHub Environments**, not repo-wide secrets: `production` environment with required reviewers (replaces `when: manual`) and a deployment-branch rule of `main` (replaces "protected" variables). Non-secret config goes to environment *variables*, not secrets.
4. **Copy without exposing values:** a one-off script reads from the GitLab API and writes with `gh secret set NAME --env production` from stdin, so values never land in shell history, files or logs.
5. **Rotate** every secret that existed in GitLab after the cut-over, since the old copies are still readable there. Then remove them from GitLab and archive the old pipeline.

## Verify it yourself

```bash
cosign verify ghcr.io/frhnardi/quote-api:<git-sha> \
  --certificate-identity-regexp '^https://github.com/frhnardi/elsa-takehome/\.github/workflows/ci\.yml@refs/heads/main$' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```
