## Summary

<!-- What changed and why? -->

## Changed Stacks / Paths

- [ ] Stack(s): `...`
- [ ] Touches high-blast-radius path (`.github/workflows/`, `deploy.sh`, `github-runner/`, `traefik/`, `pocket-id/`, `1password/`, `immich/`, `frigate/`, `mcp-servers/`, `cliproxyapi/`)

## Blast Radius & Downtime

<!-- Which services restart or experience brief downtime on merge? Any DB migrations or schema changes? -->

## Validation

- [ ] `docker compose config` passes for changed stacks
- [ ] No secrets or resolved `.env` / credential files committed
- [ ] CI `validate` and `lint` checks green

## Rollback Plan

<!-- e.g., Revert PR commit and let Deploy workflow redeploy previous tags/config -->
