# Standard library only, so the base tag is the whole supply chain. Same base as
# ai-ops and adguard-sync, so Renovate bumps them together.
FROM python:3.15-alpine
RUN adduser -D -H -u 10001 canary
WORKDIR /app
COPY canary/ /app/canary/
USER 10001
ENV PYTHONUNBUFFERED=1 PYTHONDONTWRITEBYTECODE=1
EXPOSE 9096
CMD ["python", "-m", "canary", "serve"]
