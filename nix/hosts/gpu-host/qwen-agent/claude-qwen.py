"""Claude Code on the local model, in a sandbox. T3 Code starts this instead of `claude`.

The local model is weaker than the cloud models, and its user has passwordless
sudo, a trusted Nix daemon, Docker, admin SSH keys and Tailscale. So it gets none
of them, whatever it is told or decides:

  files     An empty home. Writable: its own T3 worktree, and the parts of .git
            a commit needs. Git's config and hooks stay read-only, because git
            outside the sandbox runs what they say.
  keys      Only ~/.ssh/homelab-ro, which hosts accept for fixed read-only checks.
  network   Decided by group `qwen-agent` in the firewall (default.nix).

Settings come from default.nix as CONFIG, put in front of this file.
"""

import json
import os
import re
import subprocess
import sys
from pathlib import Path

CONFIG = globals().get("CONFIG") or {}

# What T3 Code tells `claude` about itself. Everything else is dropped.
PASS_ENV = re.compile(r"^(?:CLAUDE_(?:AGENT_SDK|CODE)_\w+|MCP_\w+|LANG|LC_\w+|TERM|COLORTERM|NO_COLOR|FORCE_COLOR|TZ)$")
NEVER_ENV = re.compile(r"TOKEN|KEY|SECRET|PASSWORD|CREDENTIAL|OAUTH", re.I)


class Refused(Exception):
    """Shown to the user as the reason the session did not start."""


def find_workspace(cwd, repo):
    """(folder, git admin folder or None) for cwd, or (None, None) outside any repository.

    Only linked worktrees of `repo` are writable. Git itself is not asked: it
    would run with the configuration found here.
    """
    repo_git = repo / ".git"
    for folder in (cwd, *cwd.parents):
        dot_git = folder / ".git"
        if not dot_git.exists():
            continue
        if folder == repo and dot_git.is_dir() and not dot_git.is_symlink():
            return folder, None
        if dot_git.is_file() and not dot_git.is_symlink():
            m = re.fullmatch(r"gitdir: (.+)\n?", dot_git.read_text(encoding="utf-8", errors="replace"))
            admin = Path(m.group(1)) if m else None
            if (
                admin and admin.parent == repo_git / "worktrees" and re.fullmatch(r"[\w.-]+", admin.name) and admin.name not in (".", "..")
                and admin.is_dir() and not admin.is_symlink() and (admin / "gitdir").read_text(encoding="utf-8").strip() == str(dot_git)
            ):
                return folder, admin
        raise Refused(f"{folder} is not a worktree of {repo}. Qwen only works there.")
    return None, None


def git_mounts(folder, admin, repo):
    git = repo / ".git"
    if admin is None:  # the main checkout: look, don't touch
        return ["--ro-bind", str(folder), str(folder)]
    out = ["--bind", str(folder), str(folder), "--ro-bind", str(folder / ".git"), str(folder / ".git"), "--ro-bind", str(git), str(git)]
    for name in ("objects", "refs", "logs"):
        if (git / name).is_dir():
            out += ["--bind", str(git / name), str(git / name)]
    out += ["--bind", str(admin), str(admin)]
    for name in ("commondir", "gitdir"):
        out += ["--ro-bind", str(admin / name), str(admin / name)]
    # A cloud model opened in this worktree later would run the hooks in .claude's settings
    claude = folder / ".claude"
    if claude.is_dir() and not claude.is_symlink():
        out += ["--ro-bind", str(claude), str(claude)]
        if (claude / "skills").is_dir() and not (claude / "skills").is_symlink():
            out += ["--bind", str(claude / "skills"), str(claude / "skills")]
    return out


def sandbox(cfg, home, cwd, env, args, identity=("", "")):
    """The full bwrap command line."""
    repo, state = Path(cfg["repo"]), home / ".local/share/qwen-agent"
    folder, admin = find_workspace(cwd, repo)
    argv = [
        cfg["bwrap"], "--die-with-parent", "--new-session", "--unshare-user", "--unshare-pid", "--unshare-ipc", "--unshare-uts",
        "--unshare-cgroup-try", "--clearenv", "--proc", "/proc", "--dev", "/dev",
        "--ro-bind", "/nix/store", "/nix/store", "--ro-bind", "/etc", "/etc", "--ro-bind", cfg["managed"], "/etc/claude-code",
        # Root's files look foreign-owned in here, and ssh refuses to include such a file
        "--tmpfs", "/etc/ssh", "--ro-bind", cfg["sshConfig"], "/etc/ssh/ssh_config",
        "--tmpfs", "/run", "--symlink", os.path.realpath("/run/current-system"), "/run/current-system",
        "--ro-bind-try", "/run/systemd/resolve", "/run/systemd/resolve", "--ro-bind-try", "/run/nscd", "/run/nscd",
        "--ro-bind-try", "/bin", "/bin", "--ro-bind-try", "/usr", "/usr", "--ro-bind-try", "/lib64", "/lib64",
        "--tmpfs", "/tmp", "--dir", "/var/tmp", "--tmpfs", str(home),
        "--bind", str(state / "claude"), str(state / "claude"), "--ro-bind", cfg["emptySettings"], str(state / "claude/settings.json"),
        "--bind", str(state / "cache"), str(home / ".cache"),
        "--ro-bind-try", str(home / ".ssh/homelab-ro"), str(home / ".ssh/homelab-ro"),
        "--ro-bind-try", str(home / ".t3/userdata/attachments"), str(home / ".t3/userdata/attachments"),
    ]
    if folder:
        argv += git_mounts(folder, admin, repo)
        argv += ["--chdir", str(cwd)]
    else:  # T3 Code's own start-up probes run anywhere
        argv += ["--dir", str(home / "empty"), "--chdir", str(home / "empty")]
    inside = {k: v for k, v in env.items() if PASS_ENV.match(k) and not NEVER_ENV.search(k)}
    inside.update({
        "HOME": str(home), "USER": cfg["user"], "LOGNAME": cfg["user"], "SHELL": "/run/current-system/sw/bin/bash",
        "PATH": "/run/current-system/sw/bin:/bin:/usr/bin", "CLAUDE_CONFIG_DIR": str(state / "claude"), "QWEN_SANDBOX": "1",
        "LOCALE_ARCHIVE": "/run/current-system/sw/lib/locale/locale-archive", "TZDIR": "/etc/zoneinfo",
        "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "gc.auto", "GIT_CONFIG_VALUE_0": "0", "GIT_TERMINAL_PROMPT": "0",
        # No Nix daemon in here: it trusts this user, which would be root. Evaluating works without it.
        "NIX_REMOTE": f"local?root={home}/.cache/nix-store",
    })
    name, email = identity
    if name and email:
        inside.update({f"GIT_{who}_{what}": v for who in ("AUTHOR", "COMMITTER") for what, v in (("NAME", name), ("EMAIL", email))})
    for key, value in sorted(inside.items()):
        argv += ["--setenv", key, value]
    return [*argv, "--", cfg["claude"], *args]


def prepare_state(home):
    state = home / ".local/share/qwen-agent"
    for folder in (state, state / "claude", state / "cache"):
        folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    settings = state / "claude/settings.json"
    if settings.is_symlink() or not settings.exists():
        settings.unlink(missing_ok=True)
        settings.write_text("{}\n", encoding="utf-8")  # only a mount point


def check_firewall(cfg):
    """No rules, no session: without them it would reach Tailscale SSH."""
    p = subprocess.run([cfg["sudo"], "-n", cfg["nft"], "list", "chain", "inet", "qwen-agent", "output"], capture_output=True, text=True)
    if p.returncode != 0 or "reject" not in p.stdout:
        raise Refused("the firewall table `qwen-agent` is not loaded, so the session would not be contained")


def git_identity(cfg, home):
    def get(key):
        p = subprocess.run([cfg["git"], "config", "--file", str(home / ".gitconfig"), key], capture_output=True, text=True, cwd="/")
        return p.stdout.strip() if p.returncode == 0 else ""
    return get("user.name"), get("user.email")


def main(args):
    home = Path(CONFIG["home"])
    try:
        check_firewall(CONFIG)
        prepare_state(home)
        argv = sandbox(CONFIG, home, Path(os.getcwd()).resolve(), dict(os.environ), args, git_identity(CONFIG, home))
    except (Refused, OSError) as exc:
        print(f"claude-qwen: {exc}", file=sys.stderr)
        return 1
    # Same user, other group: files keep their owner, and the firewall can tell the session apart.
    # Inside the sandbox sudo no longer works (no_new_privs).
    argv = [CONFIG["sudo"], "-n", "-u", CONFIG["user"], "-g", CONFIG["group"], "--", *argv]
    os.execv(argv[0], argv)


if __name__ == "__main__":
    if not CONFIG:
        CONFIG = json.loads(os.environ["CLAUDE_QWEN_CONFIG"])
    sys.exit(main(sys.argv[1:]))
