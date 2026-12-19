RECYCLARR_API_KEY=op://docker/recyclarr/RECYCLARR_API_KEY

# Shared by recyclarr (!env_var in recyclarr/configs/recyclarr.yml) and
# arr-tools; the bot token is arr-tools' own item.
# op run fails on a missing reference, which would stop this whole stack.
SONARR_API_KEY=op://docker/recyclarr/SONARR_API_KEY
RADARR_API_KEY=op://docker/recyclarr/RADARR_API_KEY
RADARR_4K_API_KEY=op://docker/recyclarr/RADARR_4K_API_KEY
DISCORD_BOT_TOKEN=op://docker/arr-tools/DISCORD_BOT_TOKEN
