RECYCLARR_API_KEY=op://docker/recyclarr/RECYCLARR_API_KEY

# arr-tools: the arr keys are recyclarr's; the bot token is its own item.
# op run fails on a missing reference, which would stop this whole stack.
SONARR_API_KEY=op://docker/recyclarr/SONARR_API_KEY
RADARR_API_KEY=op://docker/recyclarr/RADARR_API_KEY
RADARR_4K_API_KEY=op://docker/recyclarr/RADARR_4K_API_KEY
# sonarr-anime's own key, preset through SONARR__AUTH__APIKEY.
SONARR_ANIME_API_KEY=op://docker/recyclarr/SONARR_ANIME_API_KEY
DISCORD_BOT_TOKEN=op://docker/arr-tools/DISCORD_BOT_TOKEN
