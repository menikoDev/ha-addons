# Changelog

## 0.3.0

- Export own dashboard cards: `.js` and `.css` from `www`, without
  `www/community` (HACS). An existing installation needs `www` added to
  `include` by hand.
- Export dashboards and helpers made in the UI (`dashboards`, `helpers`),
  credentials redacted.

## 0.2.0

- Export settings of chosen integrations (default: Adaptive Lighting)
  from `.storage/core.config_entries`, credentials redacted.

## 0.1.1

- Fix build: use plain `alpine:3.21` instead of a base image the
  Supervisor no longer fills in.
- Install gitleaks 8.30.1 from its official release, verified by SHA-256.
- Run with a minimal init so the add-on stops cleanly.

## 0.1.0

- First version: allowlist export, read-only config, secrets.yaml value
  check, gitleaks scan with self-test, dry run, token via GIT_ASKPASS.
