## run the following command to inject secrets in the env file

eval $(op signin)
op run --env-file=.env -- docker compose up -d

## first time setup
install -d -m 0755 /docker-data/traefik
touch /docker-data/traefik/acme.json
chmod 600 /docker-data/traefik/acme.json