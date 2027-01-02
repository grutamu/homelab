#!/usr/bin/env python3
"""Deterministic homelab operations CLI.

Usage:
  python3 scripts/ops/homelab-ops.py doctor [--live]
  python3 scripts/ops/homelab-ops.py inventory [--hosts|--stacks|--alerts|--service NAME]
  python3 scripts/ops/homelab-ops.py alert-map [NAME|--search KW|--all]
  python3 scripts/ops/homelab-ops.py triage [--overview|--alert NAME|--service NAME|--host HOST|--digest DAYS] [--dry-run]
  python3 scripts/ops/homelab-ops.py diagnose [--overview|--alert NAME|--service NAME|--host HOST|--digest DAYS] [--dry-run]
  python3 scripts/ops/homelab-ops.py verify HOST [--dry-run]
  python3 scripts/ops/homelab-ops.py mcp [--list | SERVER TOOL [JSON_ARGS]] [--dry-run]
  python3 scripts/ops/homelab-ops.py add-stack --name APP --subdomain SUB --image IMG:TAG --port PORT [--apply]
  python3 scripts/ops/homelab-ops.py retire-stack NAME [--apply]
  python3 scripts/ops/homelab-ops.py preflight [--all]
  python3 scripts/ops/homelab-ops.py pr-brief
"""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))

from scripts.ops.core import main  # noqa: E402

if __name__ == "__main__":
    raise SystemExit(main())
