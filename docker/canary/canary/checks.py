"""What "working" means for each app.

A check calls one app directly on the Docker network, past Traefik's login, and
raises CheckFailed when the app cannot do its job. Whether people can get *to*
the app (DNS, certificate, login) is Blackbox's half of the job.

Rules for a new check:
  - Prove something a user would notice: read the database, reach the storage,
    log in to the next app. "The port is open" is not enough.
  - Change nothing in the app, and keep it cheap: LIGHT ones run all day.
  - Return a short text without secrets, addresses or personal data. It is
    published in CI logs, and this repository is public.
"""

import os
import time
import urllib.parse
from dataclasses import dataclass
from typing import Callable

from .client import expect, fetch

LIGHT = 120   # one cheap request
DEEP = 1800   # logs in somewhere or makes the app do real work


@dataclass(frozen=True)
class Check:
    service: str            # shown to people
    name: str               # what is being proven
    container: str          # lets alert triage find the right logs
    stack: str              # directory under docker/
    run: Callable[[], str]
    every: int = LIGHT
    needs: tuple = ()       # environment variables; skipped when one is empty

    @property
    def key(self):
        return f"{self.service}/{self.name}"

    @property
    def missing(self):
        return [n for n in self.needs if not os.environ.get(n)]


CHECKS = []


def check(service, name, *, stack, container=None, every=LIGHT, needs=()):
    def register(func):
        CHECKS.append(Check(service, name, container or service, stack, func, every, needs))
        return func
    return register


def env(name):
    return os.environ.get(name, "")


# ── Sonarr, Radarr ───────────────────────────────────────────────────────────

def arr_storage(base, key):
    folders = fetch(f"{base}/api/v3/rootfolder", headers={"X-Api-Key": env(key)}).json()
    expect(folders, "no library folders configured")
    bad = [f["path"] for f in folders if not f.get("accessible")]
    expect(not bad, f"cannot reach library folder {', '.join(bad)}")
    return f"{len(folders)} library folder(s) reachable"


def arr_download_clients(base, key):
    # Not /health: it caches results for hours, so it still reports a download
    # client that was only down while everything restarted.
    headers = {"X-Api-Key": env(key)}
    clients = fetch(f"{base}/api/v3/downloadclient", headers=headers).json()
    names = {c["id"]: c["name"] for c in clients if c.get("enable")}
    expect(names, "no download client enabled")
    # Answers 400 when any client fails, with the same body.
    results = fetch(f"{base}/api/v3/downloadclient/testall", method="POST", json_body={},
                    headers=headers, timeout=45, ok=(200, 400)).json()
    working = {r["id"] for r in results if r.get("isValid")}
    bad = sorted(name for cid, name in names.items() if cid not in working)
    expect(not bad, f"cannot use download client {', '.join(bad)}")
    return f"logged in to {', '.join(sorted(names.values()))}"


def _register_arrs():
    for service, base, key in (
        ("sonarr", "http://sonarr:8989", "SONARR_API_KEY"),
        ("radarr", "http://radarr:7878", "RADARR_API_KEY"),
        ("radarr-4k", "http://radarr-4k:7878", "RADARR_4K_API_KEY"),
    ):
        check(service, "library storage", stack="mediaserver", needs=(key,))(
            lambda b=base, k=key: arr_storage(b, k))
        check(service, "download clients", stack="mediaserver", every=DEEP, needs=(key,))(
            lambda b=base, k=key: arr_download_clients(b, k))


_register_arrs()


# ── Rest of the media stack ──────────────────────────────────────────────────

@check("prowlarr", "database", stack="mediaserver")
def prowlarr():
    expect(fetch("http://prowlarr:9696/ping").json().get("status") == "OK", "reports a problem")
    return "database answers"


@check("bazarr", "api", stack="mediaserver")
def bazarr():
    expect(fetch("http://bazarr:6767/api/system/ping").json().get("status") == "OK",
           "reports a problem")
    return "api answers"


@check("sabnzbd", "api", stack="mediaserver")
def sabnzbd():
    reply = fetch("http://sabnzbd:8080/api?mode=version&output=json").json()
    expect(reply.get("version"), "did not report its version")
    return "api answers"


@check("tautulli", "api", stack="mediaserver")
def tautulli():
    expect(fetch("http://tautulli:8181/status").json().get("result") == "success",
           "reports a problem")
    return "api answers"


@check("maintainerr", "database", stack="mediaserver")
def maintainerr():
    expect(fetch("http://maintainerr:6246/api/health").json().get("database") == "ok",
           "database is not ok")
    return "database answers"


@check("maintainerr", "plex link", stack="mediaserver", every=DEEP)
def maintainerr_plex():
    reply = fetch("http://maintainerr:6246/api/settings/test/plex", timeout=20).json()
    expect(reply.get("status") == "OK", "cannot log in to Plex")
    return "logged in to Plex"


# ── Torrents ─────────────────────────────────────────────────────────────────

@check("qbittorrent", "vpn", stack="torrent", container="gluetun", every=DEEP)
def torrent_vpn():
    vpn = fetch("http://gluetun:8000/v1/publicip/ip").json().get("public_ip")
    expect(vpn, "VPN is not connected")
    trace = fetch("https://1.1.1.1/cdn-cgi/trace").body.decode("utf-8", "replace")
    home = dict(l.split("=", 1) for l in trace.splitlines() if "=" in l).get("ip")
    expect(home, "could not look up the home address to compare")
    expect(vpn != home, "torrent traffic is leaving through the home connection")
    return "leaves through the VPN, not the home connection"


@check("qbittorrent", "peers", stack="torrent", every=DEEP,
       needs=("QBITTORRENT_USERNAME", "QBITTORRENT_PASSWORD"))
def qbittorrent():
    base = "http://gluetun:8080"
    login = fetch(f"{base}/api/v2/auth/login", method="POST", headers={"Referer": base},
                  form={"username": env("QBITTORRENT_USERNAME"),
                        "password": env("QBITTORRENT_PASSWORD")}, ok=(200, 204))
    cookie = (login.headers.get("Set-Cookie") or "").split(";")[0]
    expect(cookie, "refused the login")
    info = fetch(f"{base}/api/v2/transfer/info", headers={"Cookie": cookie}).json()
    # "firewalled" is normal here: the VPN forwards no port.
    expect(info.get("connection_status") in ("connected", "firewalled"),
           "has no connection to the torrent network")
    return "connected to the torrent network"


# ── Photos and documents ─────────────────────────────────────────────────────

@check("immich", "database", stack="immich", container="immich_server")
def immich_database():
    # isInitialized is looked up in the users table.
    config = fetch("http://immich_server:2283/api/server/config").json()
    expect(config.get("isInitialized") is True, "does not find its users")
    return "database answers"


@check("immich", "machine learning", stack="immich", container="immich_machine_learning")
def immich_ml():
    expect(fetch("http://immich_machine_learning:3003/ping").body.strip() == b"pong",
           "machine learning gave a wrong answer")
    return "machine learning answers"


@check("immich", "smart search", stack="immich", container="immich_server", every=DEEP,
       needs=("IMMICH_API_KEY",))
def immich_search():
    # One search uses the server, the model, the GPU and the vector index.
    reply = fetch("http://immich_server:2283/api/search/smart", method="POST", timeout=60,
                  headers={"x-api-key": env("IMMICH_API_KEY")},
                  json_body={"query": "outdoors", "size": 1}).json()
    expect(reply.get("assets", {}).get("items"), "search found no photos")
    return "search finds photos"


@check("paperless", "database", stack="paperless", container="paperless-webserver-1", every=DEEP)
def paperless_database():
    # There is no such user. Saying so takes a database lookup: a broken database
    # gives a 500, a working one a 400.
    fetch("http://paperless-webserver-1:8000/api/token/", method="POST", ok=(400,), timeout=20,
          headers={"Host": "paperless.calzone.zone"},
          json_body={"username": "canary-check", "password": "canary-check"})
    return "database answers"


@check("paperless", "document processing", stack="paperless",
       container="paperless-webserver-1", every=DEEP, needs=("PAPERLESS_TOKEN",))
def paperless_tasks():
    status = fetch("http://paperless-webserver-1:8000/api/status/", timeout=30,
                   headers={"Host": "paperless.calzone.zone",
                            "Authorization": f"Token {env('PAPERLESS_TOKEN')}"}).json()
    tasks = status.get("tasks", {})
    parts = {"database": status.get("database", {}).get("status"),
             "redis": tasks.get("redis_status"), "worker": tasks.get("celery_status"),
             "search index": tasks.get("index_status")}
    bad = [name for name, state in parts.items() if state != "OK"]
    expect(not bad, f"not ok: {', '.join(bad)}")
    return "worker, queue and search index ok"


# ── Cameras ──────────────────────────────────────────────────────────────────

FRIGATE = "http://frigate:5000"


def frigate_cameras():
    cameras = fetch(f"{FRIGATE}/api/config", timeout=20).json().get("cameras", {})
    enabled = {name: cfg for name, cfg in cameras.items() if cfg.get("enabled")}
    expect(enabled, "no camera enabled")
    return enabled


def short(names):
    return ", ".join(n.removeprefix("frigate_") for n in sorted(names))


@check("frigate", "live video", stack="frigate")
def frigate_live():
    enabled = frigate_cameras()
    stats = fetch(f"{FRIGATE}/api/stats").json().get("cameras", {})
    dark = [n for n in enabled if not stats.get(n, {}).get("camera_fps")]
    expect(not dark, f"no video from {short(dark)}")
    return f"{len(enabled)} cameras sending video"


@check("frigate", "object detection", stack="frigate")
def frigate_detection():
    detectors = fetch(f"{FRIGATE}/api/stats").json().get("detectors", {})
    expect(detectors, "no detector running")
    slow = [n for n, d in detectors.items() if not 0 < d.get("inference_speed", 0) < 100]
    expect(not slow, f"detector {', '.join(slow)} is stuck or too slow")
    return "detector keeps up"


@check("frigate", "recording", stack="frigate", every=600)
def frigate_recording():
    now = int(time.time())
    recording = [n for n, c in frigate_cameras().items() if c.get("record", {}).get("enabled")]
    query = urllib.parse.urlencode({"after": now - 600, "before": now})
    stale = [n for n in recording
             if not fetch(f"{FRIGATE}/api/{n}/recordings?{query}", timeout=20).json()]
    expect(not stale, f"nothing recorded in 10 minutes from {short(stale)}")
    return f"{len(recording)} cameras recording"


# ── Everything else people open ──────────────────────────────────────────────

@check("netbox", "database and worker", stack="netbox", container="netbox-server",
       every=600, needs=("NETBOX_TOKEN",))
def netbox():
    token = env("NETBOX_TOKEN")
    headers = {"Host": "netbox.calzone.zone",
               "Authorization": f"{'Bearer' if token.startswith('nbt_') else 'Token'} {token}"}
    base = "http://netbox-server:8000/api"
    devices = fetch(f"{base}/dcim/devices/?limit=1", headers=headers, timeout=20).json()
    expect(devices.get("count"), "returns no devices")
    workers = fetch(f"{base}/status/", headers=headers).json().get("rq-workers-running")
    expect(workers, "background worker is not running")
    return "database and worker answer"


@check("audiobookshelf", "database", stack="audiobookshelf")
def audiobookshelf():
    expect(fetch("http://audiobookshelf:80/status").json().get("isInit") is True,
           "does not find its users")
    return "database answers"


@check("mealie", "database", stack="mealie")
def mealie():
    info = fetch("http://mealie:9000/api/app/about/startup-info").json()
    expect(info.get("isFirstLogin") is False, "looks like a fresh install")
    return "database answers"


@check("grimmory", "database", stack="grimmory")
def grimmory():
    settings = fetch("http://grimmory:6060/api/v1/public-settings").json()
    expect("oidcEnabled" in settings, "did not return its settings")
    return "database answers"


@check("shelfmark", "download queue", stack="shelfmark")
def shelfmark():
    health = fetch("http://shelfmark:8084/api/health").json()
    expect(health.get("status") == "ok" and health.get("coordinator") == "running",
           "download queue is not running")
    return "download queue running"


@check("minio", "storage", stack="minio")
def minio():
    # 503 unless the storage behind it can be written to.
    fetch("http://minio:9000/minio/health/cluster")
    return "storage is writable"


@check("syncthing", "api", stack="syncthing")
def syncthing():
    expect(fetch("http://syncthing:8384/rest/noauth/health").json().get("status") == "OK",
           "reports a problem")
    return "api answers"


@check("cliproxyapi", "models", stack="cliproxyapi", every=600, needs=("CLIPROXY_API_KEY",))
def cliproxyapi():
    models = fetch("http://cliproxyapi:8317/v1/models", timeout=20,
                   headers={"Authorization": f"Bearer {env('CLIPROXY_API_KEY')}"}).json()
    expect(models.get("data"), "offers no models (logins expired?)")
    return f"{len(models['data'])} models available"


@check("backrest", "web interface", stack="backup")
def backrest():
    # Whether backups succeed is covered by backup_alerts.yml.
    expect(b"backrest_" in fetch("http://backrest-metrics:9898/metrics").body,
           "reports no metrics")
    return "answers"


# ── Outside docker-01 ────────────────────────────────────────────────────────

@check("plex", "server", stack="edge")
def plex():
    expect(b'claimed="1"' in fetch("http://192.168.30.10:32400/identity").body,
           "is not signed in to its Plex account")
    return "answers and is signed in"


@check("seerr", "database", stack="edge")
def seerr():
    settings = fetch("http://192.168.30.10:5055/api/v1/settings/public").json()
    expect(settings.get("initialized") is True, "looks like a fresh install")
    return "database answers"


@check("home-assistant", "web interface", stack="home-assistant", needs=("HOMEASSISTANT_URL",))
def home_assistant():
    manifest = fetch(env("HOMEASSISTANT_URL").rstrip("/") + "/manifest.json").json()
    expect("name" in manifest, "gave a wrong answer")
    return "answers"


# ── Monitoring itself: a silent alarm looks the same as good news ────────────

@check("grafana", "data sources", stack="monitoring", every=600, needs=("GRAFANA_TOKEN",))
def grafana():
    headers = {"Authorization": f"Bearer {env('GRAFANA_TOKEN')}"}
    base = "http://grafana:3000/api/datasources"
    sources = fetch(base, headers=headers).json()
    expect(sources, "has no data sources")
    for source in sources:
        reply = fetch(f"{base}/uid/{source['uid']}/health", headers=headers, ok=(200, 400, 500))
        expect(reply.status == 200 and reply.json().get("status") == "OK",
               f"cannot query {source['name']}")
    return f"can query {', '.join(sorted(s['name'] for s in sources))}"


@check("prometheus", "alert delivery", stack="monitoring")
def prometheus():
    data = fetch("http://prometheus:9090/api/v1/alertmanagers").json().get("data", {})
    expect(data.get("activeAlertmanagers"), "has no Alertmanager to send alerts to")
    fetch("http://alertmanager:9093/-/ready")
    return "alerts reach Alertmanager"


@check("loki", "incoming logs", stack="monitoring")
def loki():
    query = urllib.parse.urlencode({"query": 'sum(count_over_time({host="docker-01"}[10m]))'})
    reply = fetch(f"http://loki:3100/loki/api/v1/query?{query}", timeout=20).json()
    expect(reply.get("data", {}).get("result"), "received no logs in 10 minutes")
    return "logs are arriving"


@check("ai-ops", "web service", stack="ai-ops")
def ai_ops():
    fetch("http://ai-ops:9095/healthz")
    return "answers"
