---
name: ci-cd-and-pr-workflow
description: Execute the safe branch/PR lifecycle, run deterministic local preflight checks, manage GitHub Actions workflows (validate, deploy, renovate-review, pr-doc-review, nix-cache) and the self-hosted runner, and execute clean rollbacks.
---

# CI/CD, GitHub Actions & Safe PR Workflow

Use this skill for creating/fixing PRs, debugging failed GitHub Actions workflows, updating `.github/workflows/` or `.github/scripts/`, troubleshooting `docker/github-runner/`, or performing PR-based rollbacks.

## 1. Pre-Flight Ground Truth

```bash
git status -sb
git branch --show-current
python3 scripts/ops/homelab-ops.py preflight
python3 scripts/ops/homelab-ops.py pr-brief
```

Inspect recent CI runs (read-only):
```bash
gh run list --limit 10
gh run view <run-id> --log-failed
```

## 2. Complete CI/CD Pipeline Map

| Workflow | Trigger | Runner | What It Does |
|---|---|---|---|
| `validate.yml` (`lint` + `validate`) | `pull_request` | `ubuntu-latest` (ephemeral, zero host access) | Forbidden secret files, SOPS encryption check, gitleaks, Compose conventions (`env_file:`, `:latest`, `traefik.docker.network=proxy`), `github_comments` safety tests, ShellCheck, OpenTofu fmt/validate, `docker compose config`, registry `docker manifest inspect` (added lines), `promtool` config+tests, `amtool`, `ai-ops`/`canary`/`adguard-sync`/`scripts/ops` unittests, NixOS eval for all 8 hosts + `pikiosk-frame` build. |
| `deploy.yml` | `push` to `main` (`docker/**`) or `workflow_dispatch` | `[self-hosted, docker01]` | `git pull` → `canary snapshot` → diffs `/root/homelab/.deployed-sha`..`HEAD` filtered by `deploy.sh --list` → `deploy.sh --no-pull <changed>` → writes `.deployed-sha` → `canary verify --baseline -` (fails run on regression; does NOT auto-rollback). |
| `renovate-review.yml` | `workflow_run` after `Validate` succeeds (`renovate[bot]`) | `[self-hosted, docker01]` | Runs `.github/scripts/review-renovate-pr.py` from trusted `main` against `gpu-host:8090`; posts sanitized comment + labels; squash-merges eligible LOW-risk patch/minor PRs + dispatches `deploy.yml`. |
| `pr-doc-review.yml` | `workflow_run` after `Validate` succeeds (human PRs) | `[self-hosted, docker01]` | Runs `.github/scripts/review-pr-docs.py` from trusted `main` against `gpu-host:8090`; advisory comment for stale docs / comment drift / security notes. Opt out via `skip-ai-review` label. |
| `nix-cache.yml` | `push`/`pull_request` touching `flake.*` or `pikiosk` | `ubuntu-24.04-arm` + `ubuntu-latest` | Compiles `pikiosk-mpv` (`ffmpeg` + `mpv`) natively on ARM and publishes NAR assets to the `nix-cache` GitHub release. |

## 3. Hard Footguns & Invariants

1. **NEVER push to `main`, force-push `main`, or run `gh pr merge`.** Always work on a feature branch (`feat/...`, `fix/...`, `chore/...`, `perf/...`, `docs/...`), pass `preflight`, and only push/open a PR when the user asks (otherwise hand back verified changes on the feature branch).
2. **NEVER weaken CI checks** or alter rulesets/branch protection to make a PR pass.
3. **Every GitHub bot comment MUST go through `upsert_comment` in `.github/scripts/github_comments.py`.** CI runs `.github/scripts/tests/test_github_comments.py` to scan ALL workflows and scripts for unsanitized GitHub comments (prevents `@mentions` and cross-repo issue links from untrusted text!).
4. **`/root/homelab/.deployed-sha` is the deploy baseline marker.** It lives inside `/root/homelab` (gitignored, bind-mounted into `github_runner`) so recreating `github_runner` never drops pending deploys. Never delete or tamper with it unless deliberately recovering a broken deploy range.
5. **Never deploy `docker/github-runner/` via `deploy.sh` or CI.** Deploy manually on `docker-01` (only when explicitly requested):
   ```bash
   ssh -i ~/.ssh/truenas root@192.168.99.41 'bash -l -c "cd /root/homelab/docker/github-runner && op run --env-file=.env.tpl -- docker compose up -d --build"'
   ```
   - **Stale runner image crash-loop:** GitHub enforces a minimum runner version and the container cannot self-update across overlayfs (exits with code 3 after "Listening for Jobs" and loops). Because `build.pull: true` is set, rebuilding with `--build` pulls the current base image. Never set `DISABLE_AUTO_UPDATE` or `EPHEMERAL` (even `EPHEMERAL=false` enables ephemeral mode!).
   - **Expiring `ACCESS_TOKEN`:** Stored in 1Password `docker/github-runner`; rotate PAT on GitHub + 1Password + manual rebuild when expired. If runner registration wedges, `clean-state.sh` clears `.runner`/`.credentials*` on container start.
6. **Frigate Renovate CI behavior:** Tag-vs-`frigate.yml` `version:` mismatch is deliberately a **warning** (not hard failure) in `validate.yml` / `test_homelab_ops.py` so Renovate Frigate PRs still pass Validate and receive `renovate-review.yml` AI triage; operators still MUST align `version:` and run `--validate-config` before merging!
6. **Workflow trust boundary:** `renovate-review.yml` and `pr-doc-review.yml` MUST ALWAYS check out `ref: main` (never the PR head) and gate strictly on `head_repository.full_name == github.repository` (never forks).
7. **Pin GitHub Actions to full 40-char commit SHAs** (e.g., `actions/checkout@fbc6f399... # v5`), matching existing workflows.

## 4. Mandatory Pre-PR Checklist (Run Every Time)

1. Confirm you are on a feature branch: `git branch --show-current` (must NOT be `main`).
2. Run deterministic preflight:
   ```bash
   python3 scripts/ops/homelab-ops.py preflight
   ```
3. If you changed `*.sh`, run ShellCheck (on `gpu-host`: `nix shell nixpkgs#shellcheck -c shellcheck -S warning <files>`).
4. If you changed `flake.*` or `nix/**`, run `nix eval` for affected host(s) (all 8 if `nix/modules/common/` changed).
5. If you changed `tofu/**`, run `tofu init -backend=false && tofu fmt -check -recursive && tofu validate`.
6. If you changed `docker/monitoring/prometheus/**` or `alertmanager/**`, run `promtool` / `amtool`.
7. Generate structured PR description with blast radius & rollback:
   ```bash
   python3 scripts/ops/homelab-ops.py pr-brief
   ```
8. Only when the user asks to push/open a PR: push branch & run `gh pr create`, verify `gh pr checks`, fix any failures, and hand back to user (otherwise hand back verified local changes on the feature branch).

## 5. Debugging a Failed `deploy.yml` Run

1. Read the failed run log: `gh run view <id> --log-failed`.
2. Distinguish **deploy failure** vs **post-deploy canary regression**:
   - **Deploy step failed:** `.deployed-sha` did NOT advance. Fix root cause on a new branch → PR → merge; next deploy replays the full pending range automatically!
   - **Canary step failed:** `.deployed-sha` DID advance (the new version IS running). Check the job summary for which check regressed (`worked before this deploy`). Open a revert PR (`git revert <sha>`) — unless an irreversible DB migration occurred (see `renovate-and-upgrades`).
3. If `github_runner` is offline on `docker-01`:
   `ssh -i ~/.ssh/truenas root@192.168.99.41 'docker ps -a --filter name=github_runner; docker logs --tail 60 github_runner'`

## 6. Verification Gate

```bash
python3 scripts/ops/homelab-ops.py preflight
python3 -m unittest discover -s .github/scripts/tests -v
```

## 7. Stop & Escalate Triggers

STOP and ask the user if:
- Any edit modifies `.github/workflows/` (always high-blast-radius — require explicit review).
- A `deploy.yml` canary regression occurred on `immich`, `netbox`, `paperless`, or `grimmory` (check whether a DB migration ran before reverting!).
- `gitleaks` or forbidden-file check flags a commit (must rewrite branch history and rotate any leaked credential!).
