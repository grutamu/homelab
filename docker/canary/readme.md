# canary

Answers "do the apps still work?" by using them, instead of asking whether a
container runs or a port answers.

| Question | Answered by | Alert |
|---|---|---|
| Can people get to it? DNS, certificate, route, login | Blackbox (`blackbox_*` jobs in `prometheus.yaml`) | `ServiceProbeDown` |
| Does the app do its job? | canary (`canary/checks.py`) | `ServiceBroken` |
| Are the checks themselves running? | Prometheus | `CanaryDown`, `CanaryStale` |

Both halves are needed. Traefik answers for every app behind the login, so its
redirect looks healthy even when the app behind it hangs. And an app can be fine
while its DNS record is missing.

Results are on the **App Health** dashboard in Grafana.

## After a deploy

`.github/workflows/deploy.yml` tests everything before and after a deploy. The
run fails if something worked before and still does not three minutes later, and
its summary says what. Problems that were there before are listed, not blamed on
the deploy. Nothing is rolled back: revert the PR for that.

By hand, on docker-01:

```bash
docker exec canary python -m canary verify --timeout 0   # what works right now?

# around a change of your own
docker exec canary python -m canary snapshot > /tmp/before.json
docker exec -i canary python -m canary verify --baseline - < /tmp/before.json
```

## Adding a check

Add a function to `canary/checks.py`; the rules are at the top of that file. A
new web address also needs a line in `prometheus.yaml`: `blackbox_sso` if it is
behind the login, `blackbox_http` if not. CI fails if either is missing.

Messages must not contain secrets, addresses or personal data. They go to
Discord and to the logs of a public repository.

Light checks run every 2 minutes, heavier ones every 10 to 30. A failing check
repeats every 2 minutes until it passes.

## Two checks that need a key

They are skipped until you create the keys, and have not been tried against the
live apps yet. In the 1Password `docker` vault, make an item `canary`:

- `IMMICH_API_KEY`: Immich → Account settings → API keys, with only `asset.read`.
  Runs a real smart search: server, model, GPU and database in one.
- `PAPERLESS_TOKEN`: Paperless → My profile → API token, of an admin user. Checks
  the worker, queue and search index.

Then uncomment the two lines in `.env.tpl`.

## Not covered

- The MCP servers. Their network is closed on purpose; some have no login.
- Uploads, playback and anything else that would change data.
- docker-01 or Prometheus being down altogether, since both run there.
