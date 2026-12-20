# cliproxyapi

[CLIProxyAPI](https://github.com/router-for-me/CLIProxyAPI) turns CLI subscription logins
(Claude Code, Codex, Gemini/Antigravity, Grok, ...) into a single OpenAI / Claude / Gemini
compatible API at `https://cliproxy.calzone.zone`.

- **API** (`/v1/...`, `/v1beta/...`): bearer key from `access.api-keys` in the config. No SSO,
  because API clients can't follow an OIDC redirect.
- **Control panel** (`/management.html`): Pocket ID first, then the management key
  (`op://docker/cliproxyapi/MANAGEMENT_PASSWORD`).
- **Management API** (`/v0/management`, `/v8/management`): no SSO, so machine clients can use
  it (T3 Code's usage hub: Settings → Providers → Usage providers → Add hub, URL
  `https://cliproxy.calzone.zone`). Guarded by Traefik's `default-whitelist` (LAN/private
  ranges) and the management key, with upstream's 5-failure / 30-minute per-IP lockout.
- LAN/Tailscale only. **Never add this hostname to the Cloudflare tunnel**: anyone holding a
  client key can spend the subscriptions behind it.

## Terms of service

Routing Claude Pro/Max or Google Antigravity subscription logins into third-party clients is
against Anthropic's consumer terms (Google's position on Antigravity is similar), and accounts
have been suspended for it. Codex/ChatGPT logins and plain API-key upstreams carry less risk.
Don't put an account you can't afford to lose into the pool.

## State

Everything lives in `/docker-data/cliproxyapi` (uid 1000, swept by Backrest):

| Path | What |
|------|------|
| `config.yaml` | Owned by the app. The panel rewrites it; seeded once from `config.seed.yaml` |
| `auths/` | OAuth token JSONs, one per logged-in account. **Sensitive** |
| `static/` | Management panel, downloaded on first visit |

## First-time setup

1. Create the 1Password item `docker/cliproxyapi` with two fields:
   - `MANAGEMENT_PASSWORD`: `openssl rand -base64 32`
   - `API_KEY`: the first client key, e.g. `sk-$(openssl rand -hex 24)`
2. Seed the data dir on docker01 **before** the first deploy (the app exits if
   `config.yaml` is missing, and an empty key list would leave the API open):

   ```bash
   ssh docker01 'bash -l -c "
     set -euo pipefail
     install -d -o 1000 -g 1000 -m 700 /docker-data/cliproxyapi /docker-data/cliproxyapi/auths
     key=\$(op read op://docker/cliproxyapi/API_KEY)
     sed \"s|__CLIPROXY_API_KEY__|\$key|\" /root/homelab-docker/cliproxyapi/config.seed.yaml \
       > /docker-data/cliproxyapi/config.yaml
     chown 1000:1000 /docker-data/cliproxyapi/config.yaml
     chmod 600 /docker-data/cliproxyapi/config.yaml
     grep -q __CLIPROXY_API_KEY__ /docker-data/cliproxyapi/config.yaml && echo SEED FAILED || echo seeded
   "'
   ```

3. Deploy: `ssh docker01 'bash -l -c "/root/homelab-docker/deploy.sh cliproxyapi"'`

## Logging in to providers

The OAuth redirect goes to `localhost:<port>` in **your** browser (54545 Claude, 1455 Codex,
8085 Gemini, 51121 Antigravity), and nothing is listening there. That's expected:

1. Open `https://cliproxy.calzone.zone/management.html`, sign in, enter the management key.
2. Start the provider's login from the panel and finish it in the browser.
3. When the browser lands on the dead `http://localhost:.../callback?code=...` page, copy that
   full URL and paste it back into the panel (it posts to `/v0/management/oauth-callback`).

**Fallback** (if the panel flow fails): temporarily publish the callback port on docker01's
loopback only (`ports: ["127.0.0.1:54545:54545"]`), then run

```bash
ssh -t -L 54545:localhost:54545 docker01 \
  docker exec -it cliproxyapi ./CLIProxyAPI --config /data/config.yaml --claude-login --no-browser
```

(`--codex-login`, `--antigravity-login`, etc.; see `--help`), and remove the port mapping afterwards.

## Smoke test

```bash
KEY=$(op read op://docker/cliproxyapi/API_KEY)
curl -s https://cliproxy.calzone.zone/v1/models -H "Authorization: Bearer $KEY" | jq '.data[].id'
curl -s -o /dev/null -w '%{http_code}\n' https://cliproxy.calzone.zone/v1/models   # expect 401
```

## Clients

- OpenAI-compatible: base URL `https://cliproxy.calzone.zone/v1`
- Anthropic-compatible: base URL `https://cliproxy.calzone.zone` (`x-api-key` or bearer)
- gpu-host's local model can be added as an `openai-compatibility` upstream
  (`base-url: http://192.168.1.44:8090/v1`) so one endpoint serves both.
