"""Bot comments must not notify people or link back to other repos' issues."""

import importlib.util
import re
import sys
import unittest
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1]
GITHUB_DIR = SCRIPTS.parent
sys.path.insert(0, str(SCRIPTS))

from github_comments import ZWSP, sanitize, upsert_comment  # noqa: E402

# Built from parts so this file, quoted in a diff, never contains a live
# mention or reference itself.
WHO = "some-maintainer"
REPO = "some-org/some-repo"

# Anything that can write a comment, review or issue.
WRITES_COMMENTS = re.compile(
    r"/comments\b|/reviews\b|gh\s+(?:pr|issue)\s+(?:comment|review|create)|"
    r"(?:create|update)(?:Issue)?Comment|createReview|add(?:Comment|PullRequestReview)|"
    r"(?:sticky-pull-request|create-or-update|pull-request)-comment"
)


def live_mentions(text):
    return re.findall(r"(?<![A-Za-z0-9])(?:@|&#0*64;|&#x0*40;|&commat;)[A-Za-z0-9][\w-]*", text, re.I)


class Sanitize(unittest.TestCase):
    def test_release_note_credit(self):
        # The line format that pinged Immich maintainers on PR #13.
        note = f"* feat(server)!: enable helmet by default by @{WHO} in https://github.com/{REPO}/pull/33837"
        out = sanitize(note)
        self.assertEqual(live_mentions(note), [f"@{WHO}"])
        self.assertEqual(live_mentions(out), [])
        self.assertNotIn("//github.com/", out)
        self.assertIn(f"https://redirect.github.com/{REPO}/pull/33837", out)
        self.assertIn(WHO, out)

    def test_mention_forms(self):
        for form in (f"@{WHO}", f"(@{WHO})", f"_@{WHO}_", f"foo/@{WHO}", f"\\@{WHO}", f"[@{WHO}](x)",
                     f"`@{WHO}`", f"&#64;{WHO}", f"&#064;{WHO}", f"&#x40;{WHO}", f"&commat;{WHO}",
                     "@some-org/some-team"):
            with self.subTest(form):
                self.assertEqual(live_mentions(sanitize(form)), [])

    def test_cross_repo_references(self):
        for form in (f"{REPO}#12", f"{REPO}&#35;12", f"{REPO}&#x23;12"):
            with self.subTest(form):
                self.assertEqual(sanitize(form), f"{REPO}#{ZWSP}12")
        for prefix in ("https://", "http://www.", "www.", ""):
            for kind in ("pull", "issues", "discussions"):
                with self.subTest(prefix + kind):
                    self.assertEqual(sanitize(f"see {prefix}github.com/{REPO}/{kind}/12"),
                                     f"see https://redirect.github.com/{REPO}/{kind}/12")

    def test_url_with_at_sign_still_works(self):
        self.assertEqual(sanitize("https://www.npmjs.com/package/@types/node"),
                         "https://www.npmjs.com/package/%40types/node")

    def test_ordinary_text_is_untouched(self):
        for text in ("<!-- renovate-ai-review -->", "pocket-id-auth@file", "postgres@sha256:bcf633", "a@b.co",
                     "fixes #13", "## Summary", "cost @ $5", f"https://github.com/{REPO}/releases/tag/v1",
                     f"https://redirect.github.com/{REPO}/pull/12"):
            with self.subTest(text):
                self.assertEqual(sanitize(text), text)

    def test_idempotent(self):
        once = sanitize(f"@{WHO} &#64;{WHO} {REPO}#1 https://github.com/{REPO}/pull/1 https://x.io/@{WHO}")
        self.assertEqual(sanitize(once), once)


class Upsert(unittest.TestCase):
    MARKER = "<!-- marker -->"

    def run_upsert(self, existing, **kwargs):
        writes = []

        def fake_request(url, token, method="GET", body=None):
            if method == "GET":
                return existing
            writes.append((method, url, body["body"]))
            return {}

        result = upsert_comment(fake_request, "o/r", 1, self.MARKER, f"{self.MARKER}\nby @{WHO}", "t", **kwargs)
        return result, writes

    def test_create_and_update_are_sanitized(self):
        for existing, want, method in (([], "created", "POST"),
                                       ([{"id": 7, "body": self.MARKER}], "updated", "PATCH")):
            with self.subTest(want):
                result, writes = self.run_upsert(existing)
                self.assertEqual(result, want)
                self.assertEqual([w[0] for w in writes], [method])
                self.assertIn(self.MARKER, writes[0][2])
                self.assertEqual(live_mentions(writes[0][2]), [])

    def test_create_false_does_not_post(self):
        self.assertEqual(self.run_upsert([], create=False), ("skipped", []))


class NoBypass(unittest.TestCase):
    def test_only_shared_module_posts_comments(self):
        allowed = {SCRIPTS / "github_comments.py", Path(__file__).resolve()}
        files = [p for p in GITHUB_DIR.rglob("*")
                 if p.suffix in {".py", ".sh", ".js", ".ts", ".mjs", ".yml", ".yaml"} and p.resolve() not in allowed]
        self.assertTrue(files)
        found = [f"{p.relative_to(GITHUB_DIR)}:{n}: {line.strip()}"
                 for p in files
                 for n, line in enumerate(p.read_text(encoding="utf-8").splitlines(), 1)
                 if WRITES_COMMENTS.search(line)]
        self.assertEqual(found, [], "post comments with github_comments.upsert_comment instead")

    def test_review_scripts_load_and_use_it(self):
        for name in ("review-renovate-pr.py", "review-pr-docs.py"):
            with self.subTest(name):
                spec = importlib.util.spec_from_file_location(name[:-3].replace("-", "_"), SCRIPTS / name)
                module = importlib.util.module_from_spec(spec)
                spec.loader.exec_module(module)
                self.assertIs(module.upsert_comment, upsert_comment)


if __name__ == "__main__":
    unittest.main()
