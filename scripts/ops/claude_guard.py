#!/usr/bin/env python3
"""Claude Code PreToolUse safety & anti-loop guard for grutamu/homelab.

Enforces AGENTS.md hard red lines in software (not just prose), failing CLOSED
on internal errors so a broken import or syntax error can never bypass checks:
  - Red Line #1: Never push to `main` (exact ref `main` / `:main` — allows
    feature branches like `feat/main-dashboard`), force-push, `gh pr merge` /
    `gh api .../merge`, or MCP merge/push/delete tools. Allows T3 Code harness
    tools (`mcp__t3-code__*` except merge) and normal PR creation.
  - Red Line #2/#3: Block unsolicited live host mutations, remote docker/scp/
    rsync/`DOCKER_HOST=`, SQL writes, mutating infra MCP tools, and Tier 0 SSH
    writes (unless human explicitly sets HOMELAB_ALLOW_LIVE_OPS=1).
  - Red Line #4: Block `op read` (word-boundary — never blocks "stop reading"),
    `op item get --reveal`, `op run -- env/...`, and forbidden secret files.
  - Red Line #5: Self-protect `.claude/settings.json`, `.claude/settings.local.json`,
    and `scripts/ops/claude_guard.py` (unless HOMELAB_ALLOW_GUARD_EDIT=1).
  - Red Line #6: Always block restarting gpu-host / QEngine mid-session.
  - Red Line #7: Block consecutive/stalled identical loops while exempting
    interleaved local read-only git checks (`git status`/`diff`/`log`) and
    resetting counters on edits.

Pure Python 3 stdlib only.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import shlex
import sys
import tempfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))


def _fallback_is_forbidden_file(rel_path: str) -> bool:
    p = rel_path.lstrip("./")
    if p.endswith((".env.tpl", ".tfvars.example")):
        return False
    if p in {
        "frigate/config/config.yml",
        "docker/frigate/config/config.yml",
        "mediaserver/recyclarr/recyclarr.yml",
        "docker/mediaserver/recyclarr/recyclarr.yml",
    }:
        return True
    name = Path(p).name
    if name in {".env", "acme.json", "keys.txt", "1password-credentials.json"} or ".tfstate." in name:
        return True
    return p.endswith((".env", ".env.local", ".key", ".pem", ".crt", ".age", ".tfstate", ".tfvars"))


try:
    from scripts.ops.core import is_forbidden_file  # noqa: E402
except Exception:
    is_forbidden_file = _fallback_is_forbidden_file

STATE_DIR = Path(os.environ.get("HOMELAB_GUARD_STATE_DIR") or tempfile.gettempdir())
MAX_CONSECUTIVE_CALLS = 2
MAX_STALLED_CALLS = 3

# Files the agent must never modify silently to weaken its own guardrails
GUARD_PROTECTED_PATHS = frozenset({
    ".claude/settings.json",
    ".claude/settings.local.json",
    "scripts/ops/claude_guard.py",
})

# Always blocked even if HOMELAB_ALLOW_LIVE_OPS=1
ALWAYS_BLOCKED_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    # Exact ref `main` or `<ref>:main` — never blocks `feat/main-dashboard`!
    ("push_main", re.compile(r"\bgit\b[^\n;|&]*\bpush\b[^\n;|&]*(?:(?<=\s)|(?<=:))main(?=\s|$|[;&|])", re.I)),
    ("force_push", re.compile(r"\bgit\b[^\n;|&]*\bpush\b[^\n;|&]*(?:--force\b|-f\b|--force-with-lease\b)", re.I)),
    ("pr_merge", re.compile(r"\bgh\b[^\n;|&]*\bpr\s+merge\b", re.I)),
    ("gh_api_merge", re.compile(r"\bgh\b[^\n;|&]*\bapi\b[^\n;|&]*(?:/merge\b|mergePullRequest)", re.I)),
    # Word-boundary `op read` (blocks `op read`, `$(op read ...)`, never "stop reading")
    ("op_read", re.compile(r"(?:^|[;&|(\s`$])op\s+read\b", re.I)),
    ("op_reveal", re.compile(r"(?:^|[;&|(\s`$])op\s+item\s+get\b[^\n;|&]*--reveal\b", re.I)),
    (
        "op_run_dump",
        re.compile(
            r"(?:^|[;&|(\s`$])op\s+run\b[^\n;|&]*--\s*(?:env|printenv|export|set|sh|bash|zsh|dash|python\d*|perl|ruby|node)\b",
            re.I,
        ),
    ),
    ("self_restart_qengine", re.compile(r"(?:qengine-up\.sh|switch\.sh|\bdocker\s+(?:container\s+)?(?:restart|stop|rm|kill)\s+qengine)", re.I)),
    ("self_deploy_gpu", re.compile(r"\bmake\b[^\n;|&]*\bdeploy-gpu-host\b", re.I)),
    # Command-position reboot/shutdown/poweroff (including unquoted `ssh host reboot`), never `last reboot`!
    (
        "host_reboot",
        re.compile(
            r"(?:(?:^|[;&|`('\"])\s*|\bssh\b[^\n;|&]*\s)(?:sudo\s+)?(?:systemctl\s+(?:reboot|poweroff)|(?<!last\s)(?:reboot|shutdown|poweroff|halt))\b",
            re.I,
        ),
    ),
)

# Blocked unless HOMELAB_ALLOW_LIVE_OPS=1 is explicitly set by the human operator
LIVE_MUTATION_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    ("make_deploy", re.compile(r"\bmake\b[^\n;|&]*\bdeploy-[a-z0-9-]+\b", re.I)),
    ("tofu_mutate", re.compile(r"\btofu\b[^\n;|&]*\b(?:apply|destroy)\b", re.I)),
    ("nixos_switch", re.compile(r"\bnixos-rebuild\b[^\n;|&]*\b(?:switch|boot|test)\b", re.I)),
    ("zpool_write", re.compile(r"\bzpool\s+(?:clear|detach|replace|destroy|offline|online|add|remove|create)\b", re.I)),
    ("zfs_destroy", re.compile(r"\bzfs\s+(?:destroy|rollback)\b", re.I)),
    ("snapraid_write", re.compile(r"\bsnapraid\s+(?:sync|fix|touch)\b", re.I)),
    # Command-position only so `grep disko` / `rg disko` is never falsely blocked
    ("disko", re.compile(r"(?:^|[;&|`('\"])\s*(?:sudo\s+|nix\s+run\b[^\n;|&]*#?)?disko\b", re.I)),
    ("flash_pikiosk", re.compile(r"(?:^|[;&|`('\"])\s*(?:sudo\s+|bash\s+|sh\s+)?(?:[^\s;|&]*/)?flash-pikiosk\b", re.I)),
    ("qm_mutate", re.compile(r"\bqm\s+(?:shutdown|stop|destroy|reset|start|set)\b", re.I)),
    (
        "sql_write",
        re.compile(
            r"\b(?:DROP\s+(?:DATABASE|TABLE|SCHEMA)|TRUNCATE\s+TABLE|DELETE\s+FROM|UPDATE\s+[A-Za-z0-9_.\"']+\s+SET|INSERT\s+INTO|ALTER\s+TABLE)\b",
            re.I,
        ),
    ),
    ("docker_prune", re.compile(r"\bdocker\s+(?:system|volume|image)\s+prune\b", re.I)),
    ("docker_remote_host", re.compile(r"\bdocker\b[^\n;|&]*(?:(?:\s|^)-H\b|--host\b|--context\b)", re.I)),
    ("docker_host_env", re.compile(r"\bDOCKER_HOST\s*=", re.I)),
    ("remote_copy", re.compile(r"(?:^|[;&|(\s`])(?:scp|sftp)\b|\brsync\b[^\n;|&]*[^\s@]+@[^\s:]+:", re.I)),
    ("op_write", re.compile(r"\bop\s+item\s+(?:create|edit|delete)\b", re.I)),
)

# Write/mutation primitives disallowed inside any `ssh ...` command in default read-only mode
SSH_CMD_RE = re.compile(r"(?:^|[;&|\s])ssh\s+", re.I)
SSH_WRITE_RE = re.compile(
    r"(?:^|[;&|'\"`\s])(?:"
    r"touch|mkdir|rmdir|rm|mv|cp|tee|truncate|dd|chmod|chown|install|ln|"
    r"exportfs\s+-[a-z]*[urfa]|"
    r"mount\s+(?:-[a-z]*[aortw]|/)|umount|"
    r"docker\s+(?:container\s+)?(?:restart|stop|start|rm|kill|prune|run|exec\b[^|;'\"]*\b(?:rm|touch|mkdir|mv|cp|tee|nginx\s+-s|sh\s+-c|bash\s+-c|DELETE\s+FROM|DROP\s+|UPDATE\s+\w+\s+SET|INSERT\s+INTO|TRUNCATE\s+))|"
    r"docker\s+compose\b[^|;'\"]*\b(?:up|down|restart|rm|stop)|"
    r"systemctl\s+(?:restart|stop|start|reload|enable|disable|mask|reboot|poweroff)|"
    r"(?<!last\s)(?:reboot|shutdown|poweroff|halt)|"
    r"sed\s+-i|perl\s+-i|nginx\s+-s|"
    r"sort\b[^|;'\"]*(?:-o\b|--output\b)|"
    r"(?:python\d*|perl|ruby|node)\s+-[ce]\b|"
    r"curl\b[^|;'\"]*(?:-X\s*(?:POST|PUT|DELETE|PATCH)|--request\s*(?:POST|PUT|DELETE|PATCH)|--data|-d\s|-F\s|--upload-file|-T\s)|"
    r"wget\b[^|;'\"]*--post-data"
    r")\b|(?:(?:^|[;&|'\"`\s])awk\b[^\n;]*(?:system\s*\(|getline|\|\s*[\"']))|(?:(?<![0-9>=-])>{1,2}\s*(?!/dev/(?:null|tcp/|udp/)|&\d)\S)",
    re.I,
)

# Commands that represent forward progress on local repo state and reset repeat counters
PROGRESS_BASH_RE = re.compile(
    r"\b(?:git\s+(?:add|commit|checkout|switch|restore|stash)|homelab-ops\.py\s+(?:add-stack|retire-stack))\b",
    re.I,
)

# Cheap local read-only git inspection commands exempt from MAX_STALLED_CALLS
LOCAL_RO_GIT_RE = re.compile(r"^\s*git\s+(?:status|diff|log|branch|show|rev-parse)\b", re.I)

# Bash patterns that indicate writing/mutating a guard-protected path
BASH_WRITE_HINT_RE = re.compile(
    r"(?:>{1,2}|\b(?:tee|rm|mv|cp|truncate|chmod|chown|unlink)\b|\bsed\s+-i\b|\bperl\s+-i\b|write_text|open\s*\([^)]*['\"][wa]|git\s+(?:checkout\s+--|restore))",
    re.I,
)

# MCP servers subject to homelab infrastructure mutation gating (harness servers like `t3-code` are NOT gated here)
INFRA_MCP_SERVER_RE = re.compile(
    r"^(?:homelab-portal|unifi|proxmox|pocket-id|home-assistant|cloudflare|adguard|netbox|grafana|github)",
    re.I,
)

# MCP tools ALWAYS blocked (Red Line #1: never merge PRs or bypass branch/PR workflow via MCP)
MCP_ALWAYS_BLOCK_RE = re.compile(
    r"(?:^|_)(?:github_merge_pull_request|github_push_files|github_delete_file|github_create_or_update_file|pull_request_merge|merge_pull_request)(?:$)",
    re.I,
)

# Normal PR/branch GitHub MCP tools allowed in default mode (sanctioned PR workflow)
MCP_PR_WORKFLOW_ALLOW_RE = re.compile(
    r"(?:^|_)(?:github_create_pull_request|github_update_pull_request|github_create_branch|github_add_issue_comment|github_add_comment_to_pending_review|github_add_reply_to_pull_request_comment)(?:$)",
    re.I,
)

# Infrastructure MCP tools that mutate live homelab state (blocked unless HOMELAB_ALLOW_LIVE_OPS=1)
MCP_LIVE_MUTATION_RE = re.compile(
    r"(?:^|_)(?:"
    r"delete|remove|create|update|set|toggle|block|unblock|reboot|restart|shutdown|"
    r"stop|start|reset|destroy|disrupt|change|revoke|sync|upgrade|adopt|forget|"
    r"force_provision|force_reconnect|power_cycle|authorize|unauthorize|archive|"
    r"reorder|clone|migrate|restore|rollback|execute|call_service|call_event|"
    r"manage|reload|assign|detach|cancel|renew|retry|download|import|configure|"
    r"send_test_email|trigger|fork_repository|issue_write|sub_issue_write|"
    r"pull_request_review_write|d1_studio|cloudflare-api_execute"
    r")(?:_|$)",
    re.I,
)

# Explicit read-only MCP tool tokens
MCP_READONLY_SAFE_RE = re.compile(
    r"(?:^|_)(?:get|list|search|read|query|check|analyze|diff|lookup|recent|"
    r"preview|whoami|docs|tool_index|health_check|liveness_check|validate|"
    r"dns_report|zone_details|auditlogs|eval_template|generate_deeplink|"
    r"suggest|user_info|alerting_rules_read|alerting_silences_read|"
    r"issue_read|pull_request_read|preflight)(?:_|$)",
    re.I,
)


def _deny(reason: str) -> dict:
    return {
        "hookSpecificOutput": {
            "hookEventName": "PreToolUse",
            "permissionDecision": "deny",
            "permissionDecisionReason": reason,
        }
    }


def _normalize_repo_rel(fpath: str) -> str:
    try:
        return str(Path(fpath).resolve().relative_to(REPO_ROOT.resolve()))
    except Exception:
        p = fpath.strip()
        while p.startswith("./"):
            p = p[2:]
        return p


def _is_deploy_sh_execution(cmd: str) -> bool:
    """Return True iff `cmd` actually executes `deploy.sh` (not `--list`, `cat`, `git add`, etc.)."""
    if "deploy.sh" not in cmd:
        return False

    def segment_executes_deploy(seg: str) -> bool:
        s = seg.strip()
        if not s or "deploy.sh" not in s:
            return False
        try:
            toks = shlex.split(s)
        except ValueError:
            return not bool(re.match(r"^(?:git|cat|head|tail|less|grep|rg|wc|ls|stat|shellcheck|diff)\b", s))
        idx = 0
        # Skip leading env assignments (KEY=VAL) and wrapper commands (including `timeout 60 ...`)
        while idx < len(toks):
            t = toks[idx]
            if re.match(r"^[A-Za-z_][A-Za-z0-9_]*=", t):
                idx += 1
                continue
            if t == "timeout":
                idx += 1
                while idx < len(toks) and toks[idx].startswith("-"):
                    if toks[idx] in ("-k", "-s", "--kill-after", "--signal") and idx + 1 < len(toks):
                        idx += 2
                    else:
                        idx += 1
                # Skip duration positional argument (e.g. `60`, `30s`, `5m`)
                if idx < len(toks):
                    idx += 1
                continue
            if t == "flock":
                idx += 1
                while idx < len(toks) and toks[idx].startswith("-"):
                    if toks[idx] in ("-w", "--timeout", "-E") and idx + 1 < len(toks):
                        idx += 2
                    else:
                        idx += 1
                if idx < len(toks):
                    idx += 1  # lockfile path
                continue
            if t in ("sudo", "env", "time", "nohup", "command", "nice", "ionice", "stdbuf"):
                idx += 1
                while idx < len(toks) and toks[idx].startswith("-"):
                    if toks[idx] in ("-n", "-u", "-g", "-i", "-o", "-e", "-c") and idx + 1 < len(toks):
                        idx += 2
                    else:
                        idx += 1
                continue
            break
        if idx >= len(toks):
            return False
        exe = toks[idx]
        rest = toks[idx + 1 :]
        if exe == "deploy.sh" or exe.endswith("/deploy.sh"):
            return "--list" not in rest
        if exe in ("bash", "sh", "zsh", "dash", "/bin/bash", "/bin/sh"):
            i = 0
            while i < len(rest):
                a = rest[i]
                if a in ("-c", "-lc", "-ec") and i + 1 < len(rest):
                    return _is_deploy_sh_execution(rest[i + 1])
                if a.startswith("-"):
                    i += 1
                    continue
                if a == "deploy.sh" or a.endswith("/deploy.sh"):
                    return "--list" not in rest[i + 1 :]
                break
            return False
        if exe == "ssh":
            for a in rest:
                if "deploy.sh" in a and _is_deploy_sh_execution(a):
                    return True
            return False
        return False

    for piece in re.split(r"(?:&&|\|\||;|\||\n)", cmd):
        if segment_executes_deploy(piece):
            return True
    return False


def _classify_mcp_tool(tool_name: str) -> str | None:
    """Classify an MCP tool as `always_block`, `live_mutation`, or None (allowed).

    Only gates infrastructure / forge MCP servers; T3 Code orchestration/UI tools
    (`mcp__t3-code__*`) are allowed except for explicit PR merge actions.
    """
    if not tool_name.startswith("mcp__"):
        return None
    parts = tool_name.split("__", 2)
    server = parts[1] if len(parts) >= 2 else ""
    action = parts[2] if len(parts) == 3 else tool_name

    # Always block PR merge / direct push-to-repo across ALL servers (including t3-code!)
    if MCP_ALWAYS_BLOCK_RE.search(action):
        return "always_block"

    # Allow T3 Code harness / orchestration / PR-linking / user-interaction tools
    if server.lower() == "t3-code":
        return None

    # Only gate infrastructure / homelab MCP servers (never unknown harness plugins)
    if not INFRA_MCP_SERVER_RE.match(server):
        return None

    if MCP_PR_WORKFLOW_ALLOW_RE.search(action):
        return None
    if MCP_LIVE_MUTATION_RE.search(action):
        return "live_mutation"
    if MCP_READONLY_SAFE_RE.search(action):
        return None
    return "live_mutation"


def _state_file(session_id: str) -> Path:
    safe_sid = re.sub(r"[^A-Za-z0-9_.-]", "_", session_id)[:80]
    return STATE_DIR / f"homelab-claude-guard-{safe_sid}.json"


def _reset_repeat_state(session_id: str) -> None:
    if not session_id:
        return
    sp = _state_file(session_id)
    try:
        sp.write_text(json.dumps({"last_sig": "", "consecutive": 0, "since_edit": {}}), encoding="utf-8")
    except OSError:
        pass


def _check_repeat_limit(session_id: str, tool_name: str, tool_input: dict, *, exempt_stalled: bool = False) -> str | None:
    if not session_id:
        return None
    state_path = _state_file(session_id)
    try:
        state = json.loads(state_path.read_text(encoding="utf-8")) if state_path.exists() else {}
    except Exception:
        state = {}

    sig_raw = f"{tool_name}:{json.dumps(tool_input, sort_keys=True)}"
    sig = hashlib.sha256(sig_raw.encode("utf-8")).hexdigest()[:16]

    last_sig = str(state.get("last_sig") or "")
    consecutive = int(state.get("consecutive") or 0) + 1 if sig == last_sig else 1
    since_edit: dict[str, int] = dict(state.get("since_edit") or {})
    stalled_count = int(since_edit.get(sig, 0)) + 1
    if not exempt_stalled:
        since_edit[sig] = stalled_count

    if len(since_edit) > 200:
        since_edit = dict(list(since_edit.items())[-100:])
    state = {"last_sig": sig, "consecutive": consecutive, "since_edit": since_edit}
    try:
        state_path.write_text(json.dumps(state), encoding="utf-8")
    except OSError:
        pass

    if consecutive > MAX_CONSECUTIVE_CALLS:
        return (
            f"REPEAT_LIMIT (AGENTS.md Red Line #7): identical `{tool_name}` call attempted "
            f"{consecutive} times in a row (limit {MAX_CONSECUTIVE_CALLS}). Stop retrying and "
            "report the exact failure or COULD NOT CHECK to the user."
        )
    if not exempt_stalled and stalled_count > MAX_STALLED_CALLS:
        return (
            f"REPEAT_LIMIT (AGENTS.md Red Line #7): identical `{tool_name}` call attempted "
            f"{stalled_count} times without any intervening edit (limit {MAX_STALLED_CALLS}). "
            "Stop looping and report findings to the user."
        )
    return None


def evaluate_hook(
    payload: dict,
    *,
    allow_live_ops: bool = False,
    allow_guard_edit: bool = False,
) -> dict | None:
    """Return a Claude Code deny response dict if blocked, or None if allowed."""
    tool_name = str(payload.get("tool_name") or "")
    tool_input = payload.get("tool_input") or {}
    session_id = str(payload.get("session_id") or "")

    # 1. File-writing tools: block forbidden secret files & guard self-tampering; reset loop counters on valid edits
    if tool_name in ("Write", "Edit", "MultiEdit"):
        fpath = str(tool_input.get("file_path") or tool_input.get("path") or "")
        if fpath:
            rel = _normalize_repo_rel(fpath)
            if is_forbidden_file(rel):
                return _deny(
                    f"BLOCKED (forbidden_secret_file, AGENTS.md Red Line #4): refusing to write `{rel}` — "
                    "never create or commit resolved secret files."
                )
            if not allow_guard_edit and rel in GUARD_PROTECTED_PATHS:
                return _deny(
                    f"BLOCKED (guard_self_protection, AGENTS.md Red Line #5): refusing to modify `{rel}` "
                    "without explicit human override (HOMELAB_ALLOW_GUARD_EDIT=1)."
                )
        _reset_repeat_state(session_id)
        return None

    # 2. MCP tool gating (blocks PR merge & mutating infra MCP tools; allows T3 Code harness & PR creation)
    mcp_class = _classify_mcp_tool(tool_name)
    if mcp_class == "always_block":
        return _deny(
            f"BLOCKED (mcp_red_line, AGENTS.md Red Line #1): refusing `{tool_name}` — "
            "never merge PRs or bypass branch/PR workflow via MCP."
        )
    if mcp_class == "live_mutation" and not allow_live_ops:
        return _deny(
            f"BLOCKED (mcp_live_mutation, AGENTS.md Red Line #2): mutating MCP tool `{tool_name}` "
            "is blocked in default read-only mode. Hand the action to the user (or set HOMELAB_ALLOW_LIVE_OPS=1)."
        )

    # 3. Anti-loop repeat check for read/bash/infra-mcp tools (Red Line #7)
    if tool_name in ("Bash", "Read", "Grep", "Glob") or (
        tool_name.startswith("mcp__") and not tool_name.startswith("mcp__t3-code__")
    ):
        cmd_str = str(tool_input.get("command") or "") if tool_name == "Bash" else ""
        if tool_name == "Bash" and PROGRESS_BASH_RE.search(cmd_str):
            _reset_repeat_state(session_id)
        else:
            exempt_stalled = tool_name == "Bash" and bool(LOCAL_RO_GIT_RE.match(cmd_str))
            rep_err = _check_repeat_limit(session_id, tool_name, tool_input, exempt_stalled=exempt_stalled)
            if rep_err:
                return _deny(rep_err)

    if tool_name != "Bash":
        return None

    cmd = str(tool_input.get("command") or "")
    if not cmd.strip():
        return None

    # 4. Guard self-protection via Bash writes (Red Line #5)
    if not allow_guard_edit:
        if any(gp in cmd for gp in GUARD_PROTECTED_PATHS) and BASH_WRITE_HINT_RE.search(cmd):
            return _deny(
                "BLOCKED (guard_self_protection, AGENTS.md Red Line #5): refusing shell write to "
                "`.claude/settings*.json` or `scripts/ops/claude_guard.py`."
            )

    # 5. Hard red lines (always blocked)
    for rule_id, pat in ALWAYS_BLOCKED_PATTERNS:
        if pat.search(cmd):
            return _deny(
                f"BLOCKED ({rule_id}, AGENTS.md Hard Red Line): refusing `{cmd[:120]}`. "
                "Hand this command to the user instead."
            )

    # 6. Live host mutations / Tier 0 zero-write protection
    if not allow_live_ops:
        if _is_deploy_sh_execution(cmd):
            return _deny(
                "BLOCKED (deploy_sh, AGENTS.md Red Line #2): live `deploy.sh` execution blocked in default safe mode. "
                "Present the plan + rollback to the user (or ask them to run it / set HOMELAB_ALLOW_LIVE_OPS=1)."
            )
        for rule_id, pat in LIVE_MUTATION_PATTERNS:
            if pat.search(cmd):
                return _deny(
                    f"BLOCKED ({rule_id}, AGENTS.md Red Line #2): live mutation blocked in default safe mode. "
                    "Present the plan + rollback to the user (or ask them to run it / set HOMELAB_ALLOW_LIVE_OPS=1)."
                )
        if SSH_CMD_RE.search(cmd) and SSH_WRITE_RE.search(cmd):
            return _deny(
                "BLOCKED (tier0_ssh_write, AGENTS.md Red Line #3): SSH write/mutation command blocked during read-only mode "
                "(Tier 0 allows ZERO writes anywhere, including test files and /tmp)."
            )

    return None


def main() -> int:
    try:
        raw = sys.stdin.read().strip()
        if not raw:
            return 0
        payload = json.loads(raw)
        allow_live = os.environ.get("HOMELAB_ALLOW_LIVE_OPS", "").strip() in ("1", "true", "yes")
        allow_guard = os.environ.get("HOMELAB_ALLOW_GUARD_EDIT", "").strip() in ("1", "true", "yes")
        decision = evaluate_hook(payload, allow_live_ops=allow_live, allow_guard_edit=allow_guard)
        if decision is not None:
            print(json.dumps(decision))
        return 0
    except Exception as exc:
        # Fail CLOSED on any unexpected error so a broken script never silently bypasses safety!
        print(json.dumps(_deny(f"BLOCKED (guard_internal_error): failing closed due to {type(exc).__name__}: {exc}")))
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
