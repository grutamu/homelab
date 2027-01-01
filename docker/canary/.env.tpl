# Injected by deploy.sh via `op run`. Every value is reused from an existing
# 1Password item, so rotating one of them means redeploying this stack too.
# `op run` fails on a missing reference, which would stop the deploy, so only
# add a line once its item exists.
SONARR_API_KEY=op://docker/recyclarr/SONARR_API_KEY
RADARR_API_KEY=op://docker/recyclarr/RADARR_API_KEY
RADARR_4K_API_KEY=op://docker/recyclarr/RADARR_4K_API_KEY
QBITTORRENT_USERNAME=op://docker/qbittorrent/username
QBITTORRENT_PASSWORD=op://docker/qbittorrent/password
# Viewer role and read-only token respectively.
GRAFANA_TOKEN=op://docker/mcp-servers/GRAFANA_SERVICE_ACCOUNT_TOKEN
NETBOX_TOKEN=op://docker/mcp-servers/NETBOX_TOKEN
CLIPROXY_API_KEY=op://docker/cliproxyapi/API_KEY
# Only the address, no token.
HOMEASSISTANT_URL=op://docker/mcp-servers/HOMEASSISTANT_URL

# Optional. Without them two checks report "skipped". See readme.md.
# IMMICH_API_KEY=op://docker/canary/IMMICH_API_KEY
# PAPERLESS_TOKEN=op://docker/canary/PAPERLESS_TOKEN
