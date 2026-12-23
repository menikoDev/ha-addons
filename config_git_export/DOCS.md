# Config Git Export

Copies a short allowlist of Home Assistant config files into a git
repository, so the configuration can be read and reviewed on GitHub.

## What it can and cannot do

- Reads the config folder **read-only**. It cannot change Home Assistant.
- Has no access to the Supervisor API, the Home Assistant API, the host
  network or any ports.
- Exports only `.yaml`, `.yml`, `.jinja`, `.jinja2`, `.j2` and `.md` files
  from the names in `include`, up to 1 MB each, and `.js` and `.css` files
  from `www` (not `www/community`, which belongs to HACS). Symlinks and hidden files
  are skipped.
- Never exports, even when listed: `secrets.yaml`, `.storage`, `.cloud`,
  databases, logs, backups, `zigbee2mqtt`, `esphome`, `custom_components`,
  `deps`, `tts`, keys and certificates, archives.

## Integration settings

Settings made in the UI (for example Adaptive Lighting) live in
`.storage/core.config_entries`, which also holds tokens of other
integrations, so that file is never exported as is. Instead, for each
domain in `config_entries` the add-on writes
`config_entries/<domain>/<title>.json` with only `domain`, `title`,
`entry_id`, `data` and `options`. Any key whose name contains `pass`,
`token`, `secret`, `key`, `auth`, `cred`, `cookie`, `session`, `pin`,
`otp` or `private` gets the value `REDACTED`. These files then go through
the same secret checks as everything else.

## Dashboards and helpers

Dashboards and helpers made in the UI also live in `.storage`. With
`dashboards` and `helpers` on, the add-on reads only the files of
dashboards, their resources and helpers there, and writes
`dashboards/<name>.json` and `helpers/<type>.json` with the same
redaction. A dashboard can hold private things such as the home address,
so keep the export repository private.

## Secret checks (every run, before anything is pushed)

1. Every value from `secrets.yaml` (6 characters or longer) is searched for
   in the exported files. A hit stops the run. The log names the secret
   and the file, never the value.
2. `gitleaks` scans the exported files. Before that it must flag a fake
   token made at runtime; if it does not, the run stops.
3. Any finding stops the run. Nothing is committed or pushed.

## Token

Create a GitHub **fine-grained** token with access to the one export
repository and only **Contents: Read and write**. Put it in `token`.
It is handed to git through `GIT_ASKPASS` and is never written into the
repository URL, the git config or the log.

## First run

Keep `dry_run: true` (the default). The log lists the files that would be
exported and no network is used. Check the list, then set
`dry_run: false`.

## Options

| Option | Default | Meaning |
|---|---|---|
| `repository_url` | export repo | HTTPS URL, no login in it |
| `username` | `git` | any non-empty name for a fine-grained token |
| `token` | empty | the token |
| `branch` | `main` | branch to push to |
| `interval_minutes` | `60` | how often; `0` = once at start |
| `dry_run` | `true` | list files only |
| `include` | see config | files and folders to export |
| `dashboards` | `true` | dashboards made in the UI and their resources |
| `helpers` | `true` | helpers made in the UI |
| `config_entries` | `adaptive_lighting`, `adaptive_light` | integration domains whose settings are exported |
