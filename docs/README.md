# Friend Guides (`https://guide.calzone.zone`)

Static multi-guide site deployed to **Cloudflare Workers Static Assets** (`calzone-guides`) via `cf deploy --prebuilt`, so friends can read setup instructions *before* connecting to Tailscale or other homelab services.

Only `docs/site/` is uploaded and served — `docs/README.md`, `docs/guide-template.html`, `docs/worker.config.json`, and the rest of `homelab` are **never** published.

## Structure

```text
docs/
├── README.md              # This file (not published)
├── guide-template.html    # Copy-paste starter for new service guides (not published)
├── worker.config.json     # Declarative Cloudflare Workers Static Assets config
└── site/                  # Static files published to https://guide.calzone.zone/
    ├── _headers           # Security & noindex headers
    ├── robots.txt         # Blocks search engine indexing
    ├── index.html         # Hub page (https://guide.calzone.zone/)
    ├── 404.html           # Interactive terminal 404 page
    ├── assets/
    │   ├── style.css      # Shared styles (auto dark/light mode, copy pills, checklists)
    │   └── site.js        # One-click copy buttons + saved checklist progress
    └── games/
        └── index.html     # Game server guide (https://guide.calzone.zone/games/)
```

## Deploying Updates

```bash
make deploy-guides
```

This stages `docs/worker.config.json` + `docs/site/` in a temporary Cloudflare Build Output directory and runs `cf deploy --prebuilt` (no `node_modules` or build tools needed). Custom domain DNS and TLS for `guide.calzone.zone` are managed declaratively in `docs/worker.config.json`.

## Adding a Future Guide (e.g. Plex or Overseerr)

1. Copy `docs/guide-template.html` to `docs/site/<service>/index.html` (e.g. `docs/site/plex/index.html` → served at `https://guide.calzone.zone/plex/`).
2. Add a card for the new guide in `docs/site/index.html` (commented examples for Plex and Overseerr are already in place).
3. Add the new route to the top `<nav class="nav-links">` and `docs/site/404.html`'s `ls` / `cd` commands.
4. Run `make deploy-guides` and commit your changes.

## Previewing Locally

```bash
python3 -m http.server 8080 --directory docs/site
```

Then open `http://localhost:8080` (and `http://localhost:8080/games/`).
