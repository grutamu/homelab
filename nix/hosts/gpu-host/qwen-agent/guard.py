"""PreToolUse guard for sandboxed Qwen sessions (claude-qwen).

The sandbox and its firewall are what keep the model from doing damage: see
claude-qwen.py and default.nix. This hook adds what they can't:
  - it says early and in plain words why something won't work, so a small model
    hands over instead of trying variations,
  - it stops a model that repeats itself,
  - it keeps secret files and the repo's guardrails out of its commits.
It can't be switched off from inside. On an internal error it blocks.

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

REPO_ROOT = Path(os.environ.get("CLAUDE_PROJECT_DIR") or os.getcwd())


def is_forbidden_file(rel_path: str) -> bool:
    p = rel_path
    while p.startswith("./"):
        p = p[2:]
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


STATE_DIR = Path(os.environ.get("HOMELAB_GUARD_STATE_DIR") or tempfile.gettempdir())
MAX_CONSECUTIVE_CALLS = 2
MAX_STALLED_CALLS = 3
MAX_NEAR_DUPLICATES = 5
MAX_SEARCHES_IN_ONE_FILE = 20

# Files the agent must never modify silently to weaken its own guardrails
GUARD_PROTECTED_PATHS = frozenset({
    ".claude/settings.json",
    ".claude/settings.local.json",
    "nix/hosts/gpu-host/qwen-agent/claude-qwen.py",
    "nix/hosts/gpu-host/qwen-agent/default.nix",
    "nix/hosts/gpu-host/qwen-agent/guard.py",
})

ALWAYS_BLOCKED_PATTERNS: tuple[tuple[str, re.Pattern[str]], ...] = (
    # `main`, `<ref>:main`, `+main` or `refs/heads/main` — never blocks `feat/main-dashboard`!
    ("push_main", re.compile(r"\bgit\b[^\n;|&]*\bpush\b[^\n;|&]*[\s:+\"'](?:refs/heads/)?main(?=[\s\"';&|)]|$)", re.I)),
    (
        "force_push",
        re.compile(r"\bgit\b[^\n;|&]*\bpush\b[^\n;|&]*\s[\"']?(?:--force|--mirror\b|-[a-z]*f[a-z]*(?=[\s\"';&|)]|$)|\+\S)", re.I),
    ),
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

# Live changes: the user runs these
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
    # `TRUNCATE users` is valid SQL without the word TABLE
    ("sql_truncate", re.compile(r"\b(?:psql|mysql|mariadb|sqlite3)\b[\s\S]*\bTRUNCATE\s+[\"\w]", re.I)),
    ("docker_prune", re.compile(r"\bdocker\s+(?:system|volume|image)\s+prune\b", re.I)),
    ("docker_remote_host", re.compile(r"\bdocker(?=\s)[^\n;|&]*(?:(?:\s|^)(?-i:-H)\b|--host\b|--context\b)", re.I)),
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
    r"docker(?:\s+|-)compose\b[^|;'\"]*\b(?:up|down|restart|rm|stop|start|create|kill|pause|unpause)|"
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

# Container environments hold resolved secrets (Red Line #4), so never print them
ENV_DUMP_RE = re.compile(
    r"\bdocker\b[^\n;|]*\bexec\b[^\n;|]*\s(?:env|printenv)(?=[\s'\";|&)]|$)"
    r"|\bdocker\s+(?:container\s+)?inspect\b[^\n;]*\.Env\b"
    r"|\bdocker\s+(?:container\s+)?inspect\b(?!(?:[^\n;&|]|>&)*(?:\s-f\b|--format\b|\|\s*jq\b))"
    r"|\bdocker\s+(?:container\s+)?inspect\b[^\n;]*\{\{\s*(?:json\s+)?\.(?:Config)?\s*\}\}"
    r"|\bop\s+run\b[^\n;|]*\bcompose\b[^\n;|]*\sconfig\b(?!\s+(?:-q|--quiet|--services|--images)\b)"
    r"|/proc/[^\s/]+/environ\b",
    re.I,
)

SSH_WRITE_MORE_RE = re.compile(
    r"\bfind\b[^\n;|]*\s-(?:delete|exec|execdir|ok|fprint\w*)\b"
    r"|\b(?:sed|perl)\b[^\n;|]*\s--in-place\b"
    r"|\bdocker\s+(?:image\s+|container\s+)?(?:pull|update|rename|pause|unpause|load|import|commit|tag|rmi)\s"
    r"|\bgit\b[^\n;|]*\s(?:reset|pull|checkout|clean|merge|rebase)\b"
    r"|\bzpool\s+(?:scrub|trim|import|export|upgrade|set)\b|\bzfs\s+(?:set|create|rename|receive|snapshot|promote)\b"
    r"|(?:^|[;&|'\"]|\bsudo)\s*(?:iptables\s+-[ADIFXPRN]|nft\s+(?:add|delete|flush|insert|replace)|(?:p?kill|killall)\s)",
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
    r"(?:>{1,2}|\b(?:tee|rm|mv|cp|truncate|chmod|chown|unlink)\b|\bsed\s+-i\b|\bperl\s+-i\b|write_text|open\s*\([^)]*['\"][wa]|\bgit\b[^\n;|&]*\s(?:checkout|restore|apply|rm|mv)\b|\b(?:patch|install|ln|dd|rsync)\b)",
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
    r"(?:^|_)(?:github_create_pull_request|github_update_pull_request|github_create_branch|github_add_issue_comment|github_add_comment_to_pending_review|github_add_reply_to_pull_request_comment|"
    r"github_pull_request_review_write|github_request_copilot_review|github_issue_write|github_sub_issue_write|github_update_issue_comment)(?:$)",
    re.I,
)

# Infrastructure MCP tools that mutate live homelab state
MCP_LIVE_MUTATION_RE = re.compile(
    r"(?:^|_)(?:"
    r"delete|remove|create|update|set|toggle|block|unblock|reboot|restart|shutdown|"
    r"stop|start|reset|destroy|disrupt|change|revoke|sync|upgrade|adopt|forget|"
    r"force_provision|force_reconnect|power_cycle|authorize|unauthorize|archive|"
    r"reorder|clone|migrate|restore|rollback|execute|call_service|call_event|"
    r"manage|reload|assign|detach|cancel|renew|retry|download|import|configure|"
    r"send_test_email|trigger|fork_repository|d1_studio|cloudflare-api_execute"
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


_COUNT_RE = re.compile(r"(\b(?:head|tail)\s+(?:-[nc]\s*|-)|--(?:tail|lines|limit|since)[ =]['\"]?|\s-n\s*)\d+")
_QUOTED_RE = re.compile(r"'[^']*'|\"(?:\\.|[^\"\\])*\"")

# The checks below may ignore some text, e.g. the pattern in `rg 'DELETE FROM'`.
# Getting that wrong would let a real command through, so it is only done for
# commands simple enough to read without guessing. Everything else is matched
# as raw text, which blocks too much rather than too little.


def _simple_segments(cmd: str) -> list[tuple[str, str, str]] | None:
    """[(text, text with quoted strings emptied, separator after it)], or None if not simple.

    Not simple: backslashes, variables, command substitution, comments, groups,
    heredocs, or unbalanced quotes. A quoted string is only a whole word, so
    shell tricks with adjacent quotes don't count as simple either.
    """
    out: list[tuple[str, str, str]] = []
    raw = bare = ""
    i, n = 0, len(cmd)
    while i < n:
        ch = cmd[i]
        if ch in "'\"":
            end = cmd.find(ch, i + 1)
            if end < 0:
                return None
            body = cmd[i + 1:end]
            if ch == '"' and re.search(r"[$`\\!]", body):
                return None
            if i and not (cmd[i - 1].isspace() or cmd[i - 1] == "="):
                return None
            if end + 1 < n and cmd[end + 1] not in " \t\n;|&":
                return None
            raw += cmd[i:end + 1]
            bare += "''"
            i = end + 1
            continue
        if ch in "\\$`#(){}" or cmd.startswith("<<", i):
            return None
        two = cmd[i:i + 2]
        if two in ("&&", "||"):
            out.append((raw, bare, two))
            raw = bare = ""
            i += 2
            continue
        # `2>&1` and `&>file` are redirects, not separators
        if ch in ";|\n" or (ch == "&" and cmd[i - 1:i] not in ("<", ">") and two != "&>"):
            out.append((raw, bare, ch))
            raw = bare = ""
            i += 1
            continue
        raw += ch
        bare += ch
        i += 1
    return [*out, (raw, bare, "")]


_SEARCH_RE = re.compile(r"\s*(?:rg|grep|egrep|fgrep)\s")
_SEARCH_RUNS_RE = re.compile(r"\s--(?:pre|host|la)")
_READER_WRITES_RE = re.compile(r"--(?:ou|ext|textc)")
# These change what a later word means, e.g. `alias echo=eval`
_REDEFINES_RE = re.compile(r"\s*(?:alias|hash|function|eval|source|\.|set|shopt|export|declare|typeset|enable|builtin|command|exec|trap)\b")
_PIPE_READER_RE = re.compile(r"\s*(?:head|tail|wc|sort|uniq|cut|tr|cat|less|nl|column|rg|grep|egrep|fgrep|jq)\b|\s*sed\s+-n\s+[\d,]+p\s*$")


def _unquoted(text: str) -> str:
    return re.sub(r"['\"]", "", text)


_COMMIT_RE = re.compile(r"\s*git\s+commit(?:\s+(?:-a|-s|-m|-am|--amend|--no-edit|--message(?:=|\s)|''))+\s*$")
_ECHO_RE = re.compile(r"\s*echo\s")
_READER_RE = re.compile(
    r"\s*(?:(?:cat|head|tail|wc|ls|stat|jq|diff|cmp|md5sum|sha256sum|grep)\s|git\s+(?:add|diff|log|show|status)\b)"
)
_SAFE_REDIRECT_RE = re.compile(r"(?:\d?>{1,2}|&>)\s*(?:/dev/null|/tmp/(?!\S*\.\.)[\w./-]+)(?=\s|$)|2>&1")


def _without_inert_text(cmd: str) -> str:
    """Empty quoted text that is only searched for, committed as a message, or echoed to the screen."""
    segs = _simple_segments(cmd)
    if segs is None or any(_REDEFINES_RE.match(raw) for raw, _, _ in segs):
        return cmd
    # Echoed text stops being harmless once it can reach a file or another command.
    flows = any(sep == "|" or ">" in bare for _, bare, sep in segs)
    out = []
    for i, (raw, bare, sep) in enumerate(segs):
        # `grep -h 'make deploy' notes.md | sh` runs what it finds
        rest = []
        for j in range(i, len(segs) - 1):
            if segs[j][2] != "|":
                break
            rest.append(segs[j + 1][1])
        inert = (
            (_SEARCH_RE.match(bare) and not _SEARCH_RUNS_RE.search(_unquoted(raw)) and ">" not in re.sub(r"2>\s*/dev/null|2>&1", "", bare)
             and all(_PIPE_READER_RE.match(r) and ">" not in r for r in rest))
            or _COMMIT_RE.match(bare)
            or (_ECHO_RE.match(bare) and not flows)
        )
        out.append((bare if inert else raw) + sep)
    return "".join(out)


def _only_reads_guard_files(cmd: str) -> bool:
    """True if the whole command is plain readers, writing at most to /tmp or /dev/null."""
    segs = _simple_segments(cmd)
    if segs is None or any(_REDEFINES_RE.match(raw) for raw, _, _ in segs):
        return False
    for raw, bare, _sep in segs:
        rest = _SAFE_REDIRECT_RE.sub(" ", bare)
        if not bare.strip():
            continue
        if not _READER_RE.match(bare) or re.search(r"[<>]", rest) or _READER_WRITES_RE.search(_unquoted(raw)):
            return False
    return True


def _feeds_script_to_ssh(cmd: str) -> bool:
    """`ssh host < script.sh` or `... | ssh host bash`: runs commands this guard can't see."""
    bare = _QUOTED_RE.sub("''", cmd)
    return bool(
        re.search(r"(?:^|[;&|\s])ssh\s[^\n;|&]*(?<!<)<(?![<(&])\s*(?!/dev/null\b)\S", bare)
        or re.search(r"\|\s*ssh\s[^\n;|&]*?\s(?:sudo\s+)?(?:ba|z|da)?sh(?:\s+-\w+)*\s*(?:$|[;&|\n])", cmd)
    )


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

    # The same SSH command with another `head -c N` is still the same command
    near_count = 0
    cmd = str(tool_input.get("command") or "") if tool_name == "Bash" else ""
    is_cli = re.search(r"homelab-ops\.py\s+(?:inventory|alert-map|triage|diagnose|mcp)\b", cmd)
    if is_cli:
        cmd = re.sub(r"\s--[a-z][a-z-]*(?=\s--|\s*$)", "", cmd.strip())
    if SSH_CMD_RE.search(cmd) or is_cli:
        near = "~" + hashlib.sha256(_COUNT_RE.sub(r"\1#", cmd).encode("utf-8")).hexdigest()[:16]
        near_count = int(since_edit.get(near, 0)) + 1
        since_edit[near] = near_count
    one_file = ""
    if tool_name == "Grep" and re.search(r"(?<=[\w-])\.\w+$", str(tool_input.get("path") or "")):
        one_file = str(tool_input["path"])
    elif tool_name == "Bash" and (m := re.fullmatch(r"\s*(?:rg|grep)\s[^|;&]*\s([\w./-]+\.\w+)\s*", cmd)):
        one_file = m.group(1)
    same_file = 0
    if one_file:
        same_file = int(since_edit.get(f"grep-in:{one_file}", 0)) + 1
        since_edit[f"grep-in:{one_file}"] = same_file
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
    if same_file > MAX_SEARCHES_IN_ONE_FILE:
        return (
            f"REPEAT_LIMIT (AGENTS.md Red Line #7): `{one_file}` has been searched {same_file} times without an edit. "
            "Rewording the pattern won't change what is in it. Read the part you need, or report what you have."
        )
    if near_count > MAX_NEAR_DUPLICATES:
        return (
            f"REPEAT_LIMIT (AGENTS.md Red Line #7): this command ran {near_count} times with only a flag, line or byte count changed. "
            "Its output won't tell you more. Report what you found and what stays unknown."
        )
    return None


def evaluate_hook(
    payload: dict,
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
            if rel in GUARD_PROTECTED_PATHS:
                return _deny(
                    f"BLOCKED (guard_self_protection, AGENTS.md Red Line #5): refusing to modify `{rel}`. "
                    "Tell the user what you would change."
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
    if mcp_class == "live_mutation":
        return _deny(
            f"BLOCKED (mcp_live_mutation, AGENTS.md Red Line #2): mutating MCP tool `{tool_name}` "
            "is blocked. Hand the action to the user."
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
    if any(gp in cmd for gp in GUARD_PROTECTED_PATHS) and BASH_WRITE_HINT_RE.search(cmd) and not _only_reads_guard_files(cmd):
        return _deny(
            "BLOCKED (guard_self_protection, AGENTS.md Red Line #5): refusing shell write to "
            "`.claude/settings*.json` or the files that define this sandbox."
        )

    # From here on, ignore text that is only searched for, committed, or printed
    shown = cmd
    cmd = _without_inert_text(cmd)

    # 5. Hard red lines (always blocked)
    for rule_id, pat in ALWAYS_BLOCKED_PATTERNS:
        if pat.search(cmd):
            return _deny(
                f"BLOCKED ({rule_id}, AGENTS.md Hard Red Line): refusing `{shown[:120]}`. "
                "Hand this command to the user instead."
            )

    if ENV_DUMP_RE.search(cmd):
        return _deny(
            "BLOCKED (env_dump, AGENTS.md Red Line #4): this prints a container's environment, which holds resolved secrets. "
            "Use `docker inspect --format` with the field you need (never `.Config.Env`), or read the variable names in the compose file."
        )

    # 6. Live host mutations / Tier 0 zero-write protection
    if _is_deploy_sh_execution(cmd):
        return _deny(
            "BLOCKED (deploy_sh, AGENTS.md Red Line #2): live `deploy.sh` execution is not possible from here. "
            "Give the user the exact command, what it changes and how to undo it."
        )
    for rule_id, pat in LIVE_MUTATION_PATTERNS:
        if pat.search(cmd):
            return _deny(
                f"BLOCKED ({rule_id}, AGENTS.md Red Line #2): live mutation is not possible from here. "
                "Give the user the exact command, what it changes and how to undo it."
            )
    if _feeds_script_to_ssh(cmd):
        return _deny(
            "BLOCKED (ssh_stdin_script, AGENTS.md Red Line #3): a script piped or redirected into ssh can't be checked. "
            "Pass the read-only command as an argument, or hand it to the user."
        )
    if SSH_CMD_RE.search(cmd) and (SSH_WRITE_RE.search(cmd) or SSH_WRITE_MORE_RE.search(cmd)):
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
        decision = evaluate_hook(payload)
        if decision is not None:
            print(json.dumps(decision))
        return 0
    except Exception as exc:
        # Fail CLOSED on any unexpected error so a broken script never silently bypasses safety!
        print(json.dumps(_deny(f"BLOCKED (guard_internal_error): failing closed due to {type(exc).__name__}: {exc}")))
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
