# Injected by deploy.sh via `op run`. Every value is reused from an existing
# 1Password item, so there is nothing new to create — but rotating any of them
# now means this stack picks up the new value on its next deploy too.

# Same channel Alertmanager posts to.
DISCORD_WEBHOOK_URL=op://docker/monitoring/DISCORD_WEBHOOK_URL

# AdGuard admin (no scoped tokens exist). Used read-only: querylog only.
ADGUARD_URL=op://docker/mcp-servers/ADGUARD_URL
ADGUARD_USERNAME=op://docker/mcp-servers/ADGUARD_USERNAME
ADGUARD_PASSWORD=op://docker/mcp-servers/ADGUARD_PASSWORD

# UniFi local account (the one unifi-mcp uses). Used read-only: client lists.
UNIFI_HOST=op://docker/mcp-servers/UNIFI_HOST
UNIFI_USERNAME=op://docker/mcp-servers/UNIFI_USERNAME
UNIFI_PASSWORD=op://docker/mcp-servers/UNIFI_PASSWORD

# Read-only local MCP bearer tokens on the internal `mcp-servers` network.
# Deliberately excludes write-capable servers (pocket-id-mcp, ha-mcp).
PROXMOX_RO_MCP_API_KEY=op://docker/mcp-servers/PROXMOX_RO_MCP_API_KEY
NETBOX_MCP_AUTH_TOKEN=op://docker/mcp-servers/NETBOX_MCP_AUTH_TOKEN
GRAFANA_MCP_AUTH_TOKEN=op://docker/mcp-servers/GRAFANA_MCP_AUTH_TOKEN
