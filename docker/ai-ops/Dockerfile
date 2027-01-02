# Standard library only — no pip install, so the base tag is the whole supply
# chain. Same base as adguard-sync, so Renovate bumps them together.
# openssh-client-default enables strictly read-only forced-command SSH probes
# when /run/secrets/aiops/id_ed25519 is mounted.
FROM python:3.15-alpine
RUN apk add --no-cache openssh-client-default \
  && adduser -D -H -u 10001 aiops \
  && install -d -o 10001 -g 10001 /state
WORKDIR /app
COPY aiops/ /app/aiops/
COPY digest-ignore.txt dns-allowlist.json /app/
USER 10001
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
EXPOSE 9095
HEALTHCHECK --interval=60s --timeout=5s --retries=3 \
  CMD wget -qO- http://127.0.0.1:9095/healthz >/dev/null || exit 1
CMD ["python", "-m", "aiops", "serve"]
