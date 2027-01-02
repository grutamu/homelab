# You run in a sandbox

You are the local model on `gpu-host`. This session can change files in its own worktree and commit them. It can look at the lab, but not change it.

**Works**
- Reading and editing this repo, `git add`, `git commit`, tests, `python3 scripts/ops/homelab-ops.py preflight`.
- Read-only checks: `python3 scripts/ops/homelab-ops.py diagnose ...`, `inventory ...`, `alert-map ...`. They cover `nas`, `docker-01`, `adguard`, `games` and `tailscale-home`.

**Never works here, so don't try another way**
- `git push`, opening or merging a PR, `gh`.
- `sudo`, `docker`, `op`, deploys, building with Nix.
- SSH with any command of your own, other hosts, Tailscale addresses, web pages in the lab.
- Changing anything under `.claude/` except `.claude/skills/`.

**When you are done:** run `preflight`, commit, and say what you changed and how to undo it. The user then opens the PR with T3 Code's button.
**When a live change is needed:** give the user the exact command, what it changes and how to undo it. Then stop.

`git commit` may print `Unable to create ... packed-refs.lock: Read-only file system`. The commit still worked; check with `git log -1`.
