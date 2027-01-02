"""Load homelab alert_catalog.py + .claude/skills/*/SKILL.md for ai-ops triage.

Reads from bind-mounted repo directories (`/app/repo-ops` and `/app/repo-skills`
in the container, or the live repo tree during offline tests/local runs).
Reloads `alert_catalog.py` automatically when its mtime changes (after `git pull`),
and degrades cleanly if mounts are absent.
"""

from __future__ import annotations

import importlib.util
import os
import re
from pathlib import Path

from .common import clip, log

_HERE = Path(__file__).resolve()
# Safe both in-repo (`docker/ai-ops/aiops/knowledge.py`) and in-container (`/app/aiops/knowledge.py`).
REPO_FALLBACK = _HERE.parents[3] if len(_HERE.parents) > 3 else _HERE.parent


def _ops_dir() -> Path:
    env_p = os.environ.get("AI_OPS_REPO_OPS_DIR", "").strip()
    if env_p:
        return Path(env_p)
    container_p = Path("/app/repo-ops")
    if container_p.is_dir():
        return container_p
    return REPO_FALLBACK / "scripts" / "ops"


def _skills_dir() -> Path:
    env_p = os.environ.get("AI_OPS_REPO_SKILLS_DIR", "").strip()
    if env_p:
        return Path(env_p)
    container_p = Path("/app/repo-skills")
    if container_p.is_dir():
        return container_p
    return REPO_FALLBACK / ".claude" / "skills"


_CATALOG_CACHE: tuple[str, float, object] | None = None


def _load_alert_catalog():
    """Dynamically import alert_catalog.py, reloading automatically if mtime changes."""
    global _CATALOG_CACHE
    cat_path = _ops_dir() / "alert_catalog.py"
    if not cat_path.is_file():
        return None
    try:
        mtime = cat_path.stat().st_mtime
        if _CATALOG_CACHE is not None and _CATALOG_CACHE[0] == str(cat_path) and _CATALOG_CACHE[1] == mtime:
            return _CATALOG_CACHE[2]
        spec = importlib.util.spec_from_file_location("homelab_alert_catalog", cat_path)
        if spec is None or spec.loader is None:
            return None
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _CATALOG_CACHE = (str(cat_path), mtime, mod)
        return mod
    except Exception as exc:
        log.warning("failed to load alert_catalog.py from %s: %s", cat_path, exc)
        return None


def _extract_skill_excerpt(skill_name: str, max_chars: int = 2400) -> str:
    """Pull the highest-signal sections (Footguns + Diagnosis/Procedures) from a skill."""
    path = _skills_dir() / skill_name / "SKILL.md"
    if not path.is_file():
        return ""
    try:
        text = path.read_text(encoding="utf-8")
    except OSError:
        return ""
    text = re.sub(r"^---\n.*?\n---\n", "", text, count=1, flags=re.S).strip()

    sections = re.split(r"(?m)^(?=## )", text)
    priority: list[str] = []
    other: list[str] = []
    for sec in sections:
        head = sec.splitlines()[0].lower() if sec.splitlines() else ""
        if any(k in head for k in ("footgun", "invariant", "troubleshoot", "debug", "procedure", "fault", "stop", "escalat", "remediat", "topology", "architecture")):
            priority.append(sec.strip())
        elif sec.strip():
            other.append(sec.strip())

    out: list[str] = []
    used = 0
    for block in [*priority, *other]:
        if used + len(block) + 2 > max_chars:
            rem = max_chars - used
            if rem > 250:
                out.append(clip(block, rem))
            break
        out.append(block)
        used += len(block) + 2
    return "\n\n".join(out)


def lookup_guidance(alertname: str, labels: dict | None = None) -> dict:
    """Return structured runbook + skill excerpt for a firing Alertmanager alert."""
    labels = labels or {}
    cat = _load_alert_catalog()
    entry = None
    if cat is not None:
        entry = cat.lookup(alertname or "")
        if entry is None:
            unit = labels.get("unit") or labels.get("name") or ""
            if unit:
                entry = cat.lookup(unit)
            if entry is None and alertname:
                hits = cat.search(alertname)
                if hits:
                    entry = hits[0]

    skill_name = entry.skill if entry else "incident-triage"
    skill_excerpt = _extract_skill_excerpt(skill_name)

    return {
        "alert": entry.name if entry else (alertname or ""),
        "skill": skill_name,
        "summary": entry.summary if entry else "",
        "likely_causes": list(entry.likely_causes) if entry else [],
        "remediation": list(entry.remediation) if entry else [],
        "stop_trigger": entry.stop_trigger if entry else "",
        "skill_excerpt": skill_excerpt,
    }


def format_guidance(guidance: dict) -> str:
    """Format catalog + skill excerpt into a compact trusted prompt block."""
    if not guidance or (not guidance.get("summary") and not guidance.get("skill_excerpt")):
        return "(no homelab skill/catalog mounted)"
    parts = [f"Matched skill: .claude/skills/{guidance.get('skill', 'incident-triage')}/SKILL.md"]
    if guidance.get("summary"):
        parts.append(f"Alert meaning: {guidance['summary']}")
    if guidance.get("likely_causes"):
        parts.append("Known homelab causes:\n" + "\n".join(f"  - {c}" for c in guidance["likely_causes"]))
    if guidance.get("remediation"):
        parts.append("Correct homelab remediation conventions:\n" + "\n".join(f"  - {r}" for r in guidance["remediation"]))
    if guidance.get("stop_trigger"):
        parts.append(f"STOP / ESCALATE rule: {guidance['stop_trigger']}")
    if guidance.get("skill_excerpt"):
        parts.append("Skill footguns & architecture:\n" + guidance["skill_excerpt"])
    return "\n\n".join(parts)
