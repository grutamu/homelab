"""
The only place automation in this repo may post comments to GitHub.

Bot comments quote release notes, diffs and model output. Posted as-is, a
quoted `by @name` notifies that person, and a quoted `owner/repo#123` leaves a
"mentioned this" entry on somebody else's issue. Everything posted here goes
through `sanitize` first; tests/test_github_comments.py fails CI if a script or
workflow posts comments any other way.
"""

import re

ZWSP = "\u200b"

# GitHub decodes these before it looks for mentions and issue references.
_AT_ENTITY = re.compile(r"&(?:#0*64|#x0*40|commat);", re.IGNORECASE)
_HASH_ENTITY = re.compile(r"&(?:#0*35|#x0*23|num);", re.IGNORECASE)

_GITHUB_THREAD_URL = re.compile(
    r"(?<![\w.-])(?:https?://)?(?:www\.)?github\.com/(?=[\w.-]+/[\w.-]+/(?:issues|pull|discussions)/\d)",
    re.IGNORECASE,
)
_URL = re.compile(r"(https?://[^\s<>()\[\]`\"']+)", re.IGNORECASE)
# `user@host`, `middleware@file` and `image@sha256:...` are not mentions.
_MENTION = re.compile(r"(?<![A-Za-z0-9])@(?=[A-Za-z0-9&])")
_CROSS_REPO_REF = re.compile(r"(?<=[\w.-])/([\w.-]+)#(?=\d)")


def sanitize(text):
    """Return `text` with nothing left in it that notifies or links back to others.

    It reads the same: mentions and `owner/repo#123` get a zero-width space, and
    issue and PR URLs go through redirect.github.com, as Renovate does.
    """
    text = _HASH_ENTITY.sub("#", _AT_ENTITY.sub("@", text))
    text = _GITHUB_THREAD_URL.sub("https://redirect.github.com/", text)
    parts = _URL.split(text)
    for i, part in enumerate(parts):
        if i % 2:  # a URL, where a zero-width space would break the link
            parts[i] = _MENTION.sub("%40", part)
        else:
            part = _MENTION.sub("@" + ZWSP, part)
            parts[i] = _CROSS_REPO_REF.sub(rf"/\1#{ZWSP}", part)
    return "".join(parts)


def upsert_comment(gh_request, repo, pr_num, marker, body, token, create=True):
    """Update the PR comment containing `marker`, or create it. Always sanitized."""
    body = sanitize(body)
    api = f"https://api.github.com/repos/{repo}/issues"
    for c in gh_request(f"{api}/{pr_num}/comments?per_page=100", token):
        if marker in (c.get("body") or ""):
            gh_request(f"{api}/comments/{c['id']}", token, method="PATCH", body={"body": body})
            return "updated"
    if not create:
        return "skipped"
    gh_request(f"{api}/{pr_num}/comments", token, method="POST", body={"body": body})
    return "created"
