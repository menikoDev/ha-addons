#!/usr/bin/env bash
# Config Git Export: copies an allowlist of Home Assistant config files into a
# git repository, refuses to continue if anything looks like a secret, and
# pushes. It only reads the HA config; it never writes to it.
#
# Paths and tools can be overridden for local tests:
#   OPTIONS_FILE (default /data/options.json)
#   CONFIG_DIR   (default /homeassistant, mounted read-only)
#   DATA_DIR     (default /data)
#   GITLEAKS_BIN (default gitleaks)
set -euo pipefail
set +x # never trace: the token lives in the environment

OPTIONS_FILE="${OPTIONS_FILE:-/data/options.json}"
CONFIG_DIR="${CONFIG_DIR:-/homeassistant}"
DATA_DIR="${DATA_DIR:-/data}"
GITLEAKS_BIN="${GITLEAKS_BIN:-gitleaks}"

STAGE="$DATA_DIR/stage"
REPO="$DATA_DIR/repo"
MAX_FILE_BYTES=1048576

log() { printf '[%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"; }
fail() { log "STOP: $*"; exit 1; }

opt() { jq -r "$1 // empty" "$OPTIONS_FILE"; }

URL="$(opt .repository_url)"
USERNAME="$(opt .username)"
BRANCH="$(opt .branch)"
AUTHOR_NAME="$(opt .author_name)"
AUTHOR_EMAIL="$(opt .author_email)"
DRY_RUN="$(jq -r 'if .dry_run == false then "false" else "true" end' "$OPTIONS_FILE")" # jq '//' treats false as missing
BRANCH="${BRANCH:-main}"
USERNAME="${USERNAME:-git}"
AUTHOR_NAME="${AUTHOR_NAME:-HA Config Export}"
AUTHOR_EMAIL="${AUTHOR_EMAIL:-ha-config-export@localhost}"

# --- 1. Paths that must never leave Home Assistant, whatever the options say.
is_denied() {
  local p="$1" base
  base="$(basename "$p")"
  case "/$p/" in
    */.storage/*|*/.cloud/*|*/.git/*|*/.ssh/*|*/backups/*|*/backup/*|\
    */zigbee2mqtt/*|*/esphome/*|*/deps/*|*/tts/*|*/custom_components/*|\
    */node-red/*|*/.cache/*|*/www/community/*) return 0 ;;
  esac
  case "$base" in
    secrets.yaml|secrets.yml|.HA_VERSION|known_devices.yaml|\
    *.db|*.db-*|*.sqlite*|*.log|*.log.*|*.pem|*.key|*.crt|*.p12|*.pfx|\
    id_rsa*|id_ed25519*|*.tar|*.gz|*.zip|.env|*.env) return 0 ;;
  esac
  return 1
}

# Only plain-text config formats are exported.
is_allowed_ext() {
  case "$1" in
    *.yaml|*.yml|*.jinja|*.jinja2|*.j2|*.md) return 0 ;;
    www/*.js|www/*.css) return 0 ;; # own dashboard cards; www/community is from HACS
  esac
  return 1
}

# --- 2. Validate the include list.
INCLUDES_FILE="$(mktemp)"
trap 'rm -f "$INCLUDES_FILE"' EXIT
jq -r '.include[]? // empty' "$OPTIONS_FILE" > "$INCLUDES_FILE"
[ -s "$INCLUDES_FILE" ] || fail "include list is empty"

while IFS= read -r inc; do
  case "$inc" in
    ""|/*|*..*|*'*'*|*'?'*|*'['*) fail "include entry not allowed: '$inc' (relative names only, no '..', no wildcards)" ;;
  esac
  if is_denied "$inc"; then fail "include entry is on the never-export list: '$inc'"; fi
done < "$INCLUDES_FILE"

# --- 3. Copy the allowlist into a clean staging folder.
rm -rf "$STAGE"
mkdir -p "$STAGE"
COUNT=0
copy_one() {
  local rel="$1" size
  if is_denied "$rel" || ! is_allowed_ext "$rel"; then return 0; fi
  [ -L "$CONFIG_DIR/$rel" ] && { log "skip symlink: $rel"; return 0; }
  size="$(wc -c < "$CONFIG_DIR/$rel" | tr -d ' ')"
  if [ "$size" -gt "$MAX_FILE_BYTES" ]; then log "skip, larger than 1 MB: $rel"; return 0; fi
  mkdir -p "$STAGE/$(dirname "$rel")"
  cp "$CONFIG_DIR/$rel" "$STAGE/$rel"
  COUNT=$((COUNT + 1))
}

while IFS= read -r inc; do
  inc="${inc%/}"
  src="$CONFIG_DIR/$inc"
  if [ -L "$src" ]; then
    log "skip symlink: $inc"
  elif [ -f "$src" ]; then
    copy_one "$inc"
  elif [ -d "$src" ]; then
    while IFS= read -r f; do
      copy_one "${f#"$CONFIG_DIR"/}"
    done < <(find "$src" -type f ! -path '*/.*' | LC_ALL=C sort)
  else
    log "not found, skipped: $inc"
  fi
done < "$INCLUDES_FILE"

# Any key that looks like a credential gets the value REDACTED.
REDACT='def redact: walk(if type == "object" then with_entries(
  if (.key | test("pass|token|secret|key|auth|cred|cookie|session|pin|otp|private"; "i"))
  then .value = "REDACTED" else . end) else . end);'

# --- 3b. Settings of chosen integrations from .storage/core.config_entries.
# Only entries whose domain is listed in config_entries; only domain, title,
# data and options; any key that looks like a credential is replaced.
CE_FILE="$CONFIG_DIR/.storage/core.config_entries"
CE_DOMAINS="$(jq -c '[.config_entries[]?]' "$OPTIONS_FILE")"
if [ "$CE_DOMAINS" != "[]" ]; then
  printf '%s' "$CE_DOMAINS" | jq -e 'all(.[]; test("^[a-z0-9_]+$"))' >/dev/null \
    || fail "config_entries: domain names may contain only a-z, 0-9 and _"
  if [ -f "$CE_FILE" ]; then
    while IFS= read -r entry; do
      domain="$(printf '%s' "$entry" | jq -r .domain)"
      name="$(printf '%s' "$entry" | jq -r '.title // .entry_id' | tr 'A-Z' 'a-z' | sed -e 's/[^a-z0-9]\{1,\}/_/g' -e 's/^_//' -e 's/_$//')"
      [ -n "$name" ] || name="entry"
      out="$STAGE/config_entries/$domain/$name.json"
      [ -e "$out" ] && out="$STAGE/config_entries/$domain/${name}_$(printf '%s' "$entry" | jq -r .entry_id | tr -dc 'A-Za-z0-9').json"
      mkdir -p "$(dirname "$out")"
      printf '%s' "$entry" | jq -S . > "$out"
      COUNT=$((COUNT + 1))
    done < <(jq -c --argjson d "$CE_DOMAINS" "$REDACT"'
      .data.entries[]? | select(.domain as $x | $d | index($x))
      | {domain, title, entry_id, data: (.data // {} | redact), options: (.options // {} | redact)}
      ' "$CE_FILE" | jq -cS .)
  else
    log "not found, skipped: .storage/core.config_entries"
  fi
fi

# --- 3c. Dashboards and helpers made in the UI. They live in .storage next to
# tokens, so only these exact files are read, and only their "data" part.
storage_one() { # $1 name in .storage, $2 file in the export
  local src="$CONFIG_DIR/.storage/$1" out="$STAGE/$2"
  [ -f "$src" ] && [ ! -L "$src" ] || return 0
  if [ "$(wc -c < "$src" | tr -d ' ')" -gt "$MAX_FILE_BYTES" ]; then log "skip, larger than 1 MB: .storage/$1"; return 0; fi
  mkdir -p "$(dirname "$out")"
  jq -S "$REDACT"' .data | redact' "$src" > "$out" || fail "cannot read .storage/$1"
  COUNT=$((COUNT + 1))
}
if [ "$(opt .dashboards)" = "true" ]; then
  storage_one lovelace_dashboards dashboards/_list.json
  storage_one lovelace_resources dashboards/_resources.json
  storage_one lovelace dashboards/default.json
  while IFS= read -r f; do
    name="${f##*/lovelace.}"
    case "$name" in *[!A-Za-z0-9_-]*) log "skip, odd name: .storage/lovelace.$name"; continue ;; esac
    storage_one "lovelace.$name" "dashboards/$name.json"
  done < <(find "$CONFIG_DIR/.storage" -maxdepth 1 -type f -name 'lovelace.*' 2>/dev/null | LC_ALL=C sort)
fi
if [ "$(opt .helpers)" = "true" ]; then
  for h in counter input_boolean input_button input_datetime input_number input_select input_text schedule timer; do
    storage_one "$h" "helpers/$h.json"
  done
fi

[ "$COUNT" -gt 0 ] || fail "nothing to export"
log "staged $COUNT files"

# --- 4. Secret checks. Any hit stops the run before git is touched.

# 4a. Values from secrets.yaml must not appear in exported files.
# Only names of the secret and the file are printed, never the value.
if [ -f "$CONFIG_DIR/secrets.yaml" ]; then
  hits=0
  while IFS= read -r line; do
    case "$line" in ''|'#'*|' '*|'	'*) continue ;; esac
    key="${line%%:*}"
    val="${line#*:}"
    val="$(printf '%s' "$val" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' -e 's/^"\(.*\)"$/\1/' -e "s/^'\(.*\)'$/\1/")"
    [ "${#val}" -ge 6 ] || continue
    case "$val" in true|false|yes|no|null) continue ;; esac
    while IFS= read -r hit; do
      log "secret '$key' found in ${hit#"$STAGE"/}"
      hits=$((hits + 1))
    done < <(grep -rlF -- "$val" "$STAGE" || true)
  done < "$CONFIG_DIR/secrets.yaml"
  [ "$hits" -eq 0 ] || fail "$hits secret value(s) from secrets.yaml found in exported files; use !secret instead"
fi

# 4b. gitleaks must be present and must prove it works on a canary first.
command -v "$GITLEAKS_BIN" >/dev/null 2>&1 || fail "gitleaks not found, refusing to export"
gitleaks_dir() {
  if "$GITLEAKS_BIN" dir --help >/dev/null 2>&1; then
    "$GITLEAKS_BIN" dir --no-banner --redact --exit-code 1 --log-level warn "$1"
  else
    "$GITLEAKS_BIN" detect --no-git --no-banner --redact --exit-code 1 --log-level warn --source "$1"
  fi
}
CANARY="$(mktemp -d)"
# A random token in GitHub's format, made at runtime so it is never stored anywhere.
printf 'token: ghp_%s\n' "$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 36)" > "$CANARY/canary.yaml"
if gitleaks_dir "$CANARY" >/dev/null 2>&1; then
  rm -rf "$CANARY"
  fail "gitleaks self-test failed: it did not flag a fake token"
fi
rm -rf "$CANARY"

if ! gitleaks_dir "$STAGE"; then
  fail "gitleaks found possible secrets (shown redacted above); nothing was exported"
fi
log "secret checks passed"

# --- 5. Dry run: show what would be exported, touch no network.
if [ "$DRY_RUN" = "true" ]; then
  log "dry run: these files would be exported:"
  (cd "$STAGE" && find . -type f | LC_ALL=C sort | sed 's|^\./|  |')
  log "dry run finished; set dry_run: false to push"
  exit 0
fi

# --- 6. Push. The token is passed through GIT_ASKPASS only, never in the URL.
case "$URL" in
  https://*@*) fail "repository_url must not contain credentials" ;;
  https://*) ;;
  file://*) [ "${ALLOW_FILE_URL:-}" = "1" ] || fail "repository_url must start with https://" ;;
  *) fail "repository_url must start with https://" ;;
esac
TOKEN="$(opt .token)"
[ -n "$TOKEN" ] || fail "token is empty"

ASKPASS="$(mktemp)"
trap 'rm -f "$INCLUDES_FILE" "$ASKPASS"' EXIT
cat > "$ASKPASS" <<'EOF'
#!/bin/sh
case "$1" in
  Username*) printf '%s\n' "$GIT_EXPORT_USER" ;;
  *) printf '%s\n' "$GIT_EXPORT_TOKEN" ;;
esac
EOF
chmod 700 "$ASKPASS"
export GIT_ASKPASS="$ASKPASS" GIT_TERMINAL_PROMPT=0
export GIT_EXPORT_USER="$USERNAME" GIT_EXPORT_TOKEN="$TOKEN"
g() { git -C "$REPO" -c credential.helper= -c core.askPass="$ASKPASS" "$@"; }

if [ ! -d "$REPO/.git" ]; then
  rm -rf "$REPO"
  mkdir -p "$REPO"
  git -C "$REPO" init -q -b "$BRANCH"
fi
g remote remove origin 2>/dev/null || true
g remote add origin "$URL"
g config user.name "$AUTHOR_NAME"
g config user.email "$AUTHOR_EMAIL"

if g fetch -q --depth 1 origin "$BRANCH" 2>/dev/null; then
  g checkout -q -B "$BRANCH" FETCH_HEAD
else
  log "remote branch '$BRANCH' not found, starting it"
  g checkout -q --orphan "$BRANCH" 2>/dev/null || true
fi

# Replace the working tree with the staged files.
find "$REPO" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} +
cp -R "$STAGE"/. "$REPO"/

g add -A
if g diff --cached --quiet; then
  log "no changes"
  exit 0
fi
g diff --cached --stat
g commit -q -m "Export $(date '+%Y-%m-%d %H:%M')"
g push -q origin "HEAD:$BRANCH"
log "pushed to $BRANCH"
