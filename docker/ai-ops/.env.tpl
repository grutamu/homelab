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
