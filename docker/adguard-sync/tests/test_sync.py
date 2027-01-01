"""Offline tests: no Docker, no AdGuard, no third-party packages.

Run from docker/adguard-sync:  python3 -m unittest discover -s tests
"""

import os
import sys
import types
import unittest
from pathlib import Path
from unittest import mock

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
sys.modules.setdefault("requests", types.ModuleType("requests"))
sys.modules.setdefault("docker", types.ModuleType("docker"))
os.environ.update(ADGUARD_URL="http://adguard", ADGUARD_USER="u", ADGUARD_PASSWORD="p",
                  SKIP_HOSTS="auth.example")

import sync  # noqa: E402


def labels(host):
    return {"traefik.http.routers.app.rule": f"Host(`{host}`)"}


class RemovalTests(unittest.TestCase):
    def remove(self, running):
        client = mock.Mock()
        client.containers.list.return_value = [mock.Mock(labels=labels(h)) for h in running]
        with mock.patch.object(sync.docker, "from_env", return_value=client, create=True), \
                mock.patch.object(sync, "session"), \
                mock.patch.object(sync, "remove_rewrite") as removed:
            sync.remove_if_unused("sonarr.example")
        return removed.called

    def test_recreated_container_keeps_its_record(self):
        self.assertFalse(self.remove(["radarr.example", "sonarr.example"]))

    def test_record_of_a_removed_app_goes_away(self):
        self.assertTrue(self.remove(["radarr.example"]))

    def test_destroy_only_schedules_the_removal(self):
        event = {"Action": "destroy", "Actor": {"Attributes": labels("sonarr.example")}}
        client = mock.Mock()
        client.containers.list.return_value = []
        client.events.return_value = [event]
        with mock.patch.object(sync.docker, "from_env", return_value=client, create=True), \
                mock.patch.object(sync, "session"), \
                mock.patch.object(sync, "remove_skipped"), \
                mock.patch.object(sync, "remove_rewrite") as removed, \
                mock.patch.object(sync.threading, "Timer") as timer:
            sync.main()
        removed.assert_not_called()
        timer.assert_called_once_with(sync.REMOVE_AFTER, sync.remove_if_unused, ["sonarr.example"])
        timer.return_value.start.assert_called_once()

    def test_skipped_hosts_are_ignored(self):
        self.assertEqual(sync.hosts_from_labels(labels("auth.example")), [])


if __name__ == "__main__":
    unittest.main()
