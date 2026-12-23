#!/usr/bin/env bash
# Local tests for export.sh. Uses a fake HA config, a fake gitleaks and a
# local bare repository. Needs only bash, git and jq.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
EXPORT="$HERE/../config_git_export/export.sh"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
PASS=0; FAILN=0
ok()  { PASS=$((PASS+1)); printf 'ok   %s\n' "$1"; }
bad() { FAILN=$((FAILN+1)); printf 'FAIL %s\n' "$1"; [ -n "${2:-}" ] && sed 's/^/     | /' "$2"; }

SECRET_VALUE="Sup3rS3cretPassw0rd"

# --- fake gitleaks: flags GitHub-style tokens and private keys
mkdir -p "$T/bin"
cat > "$T/bin/gitleaks" <<'EOF'
#!/usr/bin/env bash
[ "${2:-}" = "--help" ] && exit 0
dir="${@: -1}"
if grep -rEq 'ghp_[A-Za-z0-9]{36}|BEGIN [A-Z ]*PRIVATE KEY' "$dir"; then
  echo "Finding: REDACTED"; exit 1
fi
exit 0
EOF
cat > "$T/bin/gitleaks-broken" <<'EOF'
#!/usr/bin/env bash
exit 0
EOF
chmod +x "$T/bin/gitleaks" "$T/bin/gitleaks-broken"

make_config() {
  rm -rf "$T/cfg"; mkdir -p "$T/cfg"
  local c="$T/cfg"
  printf 'homeassistant:\n  name: Home\nhttp:\n  api_password: !secret http_pw\n' > "$c/configuration.yaml"
  printf -- '- id: "1"\n  alias: Test\n  actions: []\n' > "$c/automations.yaml"
  printf 'hello:\n  sequence: []\n' > "$c/scripts.yaml"
  printf '[]\n' > "$c/scenes.yaml"
  printf 'http_pw: "%s"\nshort: abc\nflag: true\n' "$SECRET_VALUE" > "$c/secrets.yaml"
  mkdir -p "$c/.storage" "$c/zigbee2mqtt" "$c/backups" "$c/blueprints/automation/x" "$c/custom_components/foo"
  echo '{"token":"x"}' > "$c/.storage/auth"
  echo 'network_key: [1,2,3]' > "$c/zigbee2mqtt/configuration.yaml"
  echo 'tar' > "$c/backups/b.tar"
  echo 'blueprint: {}' > "$c/blueprints/automation/x/bp.yaml"
  echo 'binary' > "$c/blueprints/automation/x/image.png"
  echo 'hidden: 1' > "$c/blueprints/automation/x/.hidden.yaml"
  echo 'x' > "$c/home-assistant_v2.db"
  head -c 1200000 /dev/zero | tr '\0' 'a' > "$c/blueprints/automation/x/big.yaml"
  ln -s "$c/secrets.yaml" "$c/blueprints/automation/x/link.yaml"
  echo 'foo: 1' > "$c/custom_components/foo/x.yaml"
}

opts() { # $1 dry_run, $2 include json, $3 url
  jq -n --argjson dry "$1" --argjson inc "$2" --arg url "${3:-https://example.invalid/repo.git}" \
    '{repository_url:$url, username:"git", token:"tok_SHOULD_NOT_LEAK_123", branch:"main",
      author_name:"Test", author_email:"t@localhost", interval_minutes:0, dry_run:$dry, include:$inc}' \
    > "$T/options.json"
}
DEFAULT_INC='["configuration.yaml","automations.yaml","scripts.yaml","scenes.yaml","blueprints","templates"]'

run() { # extra env as args
  rm -rf "$T/data"; mkdir -p "$T/data"
  env OPTIONS_FILE="$T/options.json" CONFIG_DIR="$T/cfg" DATA_DIR="$T/data" \
      GITLEAKS_BIN="$T/bin/gitleaks" "$@" bash "$EXPORT" > "$T/out" 2>&1
}
run_keep() { # same, but keeps DATA_DIR (repo) between runs
  mkdir -p "$T/data"
  env OPTIONS_FILE="$T/options.json" CONFIG_DIR="$T/cfg" DATA_DIR="$T/data" \
      GITLEAKS_BIN="$T/bin/gitleaks" "$@" bash "$EXPORT" > "$T/out" 2>&1
}
checksum() { (cd "$T/cfg" && find . -type f -exec shasum {} + | sort | shasum); }

# 1. clean dry run
make_config; BEFORE="$(checksum)"; opts true "$DEFAULT_INC"
if run && grep -q 'dry run finished' "$T/out"; then ok "clean dry run passes"; else bad "clean dry run passes" "$T/out"; fi
listed="$(sed -n '/would be exported/,/dry run finished/p' "$T/out")"
for want in configuration.yaml automations.yaml scripts.yaml scenes.yaml blueprints/automation/x/bp.yaml; do
  echo "$listed" | grep -q "  $want$" && ok "exports $want" || bad "exports $want" "$T/out"
done
for never in secrets.yaml .storage zigbee2mqtt backups image.png .hidden big.yaml link.yaml .db custom_components; do
  echo "$listed" | grep -q -- "$never" && bad "never exports $never" "$T/out" || ok "never exports $never"
done
[ "$(checksum)" = "$BEFORE" ] && ok "config folder unchanged" || bad "config folder unchanged"

# 2. secret value copied into an automation
make_config; opts true "$DEFAULT_INC"
printf -- '- id: "2"\n  alias: Leak\n  password: %s\n' "$SECRET_VALUE" >> "$T/cfg/automations.yaml"
if ! run && grep -q "secret 'http_pw' found in automations.yaml" "$T/out"; then ok "secrets.yaml value blocks export"; else bad "secrets.yaml value blocks export" "$T/out"; fi
grep -q "$SECRET_VALUE" "$T/out" && bad "secret value never printed" "$T/out" || ok "secret value never printed"

# 3. token-looking string found by gitleaks
make_config; opts true "$DEFAULT_INC"
printf 'leak:\n  token: ghp_%s\n' "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789" >> "$T/cfg/scripts.yaml"
if ! run && grep -q 'gitleaks found possible secrets' "$T/out"; then ok "gitleaks finding blocks export"; else bad "gitleaks finding blocks export" "$T/out"; fi

# 4. gitleaks that finds nothing fails its self-test
make_config; opts true "$DEFAULT_INC"
if ! run GITLEAKS_BIN="$T/bin/gitleaks-broken" && grep -q 'self-test failed' "$T/out"; then ok "broken gitleaks stops the run"; else bad "broken gitleaks stops the run" "$T/out"; fi

# 5. gitleaks missing
if ! run GITLEAKS_BIN="/nonexistent/gitleaks" && grep -q 'gitleaks not found' "$T/out"; then ok "missing gitleaks stops the run"; else bad "missing gitleaks stops the run" "$T/out"; fi

# 6. bad include entries
for inc in '../etc' '/etc/passwd' 'secrets.yaml' '.storage' '*.yaml' 'zigbee2mqtt' 'backups' 'home-assistant_v2.db'; do
  opts true "[\"automations.yaml\",\"$inc\"]"
  if ! run && grep -q 'include entry' "$T/out"; then ok "rejects include '$inc'"; else bad "rejects include '$inc'" "$T/out"; fi
done

# 7. URL with credentials
opts false "$DEFAULT_INC" "https://user:pw@github.com/x/y.git"
if ! run && grep -q 'must not contain credentials' "$T/out"; then ok "rejects URL with login"; else bad "rejects URL with login" "$T/out"; fi
opts false "$DEFAULT_INC" "http://github.com/x/y.git"
if ! run && grep -q 'must start with https' "$T/out"; then ok "rejects plain http"; else bad "rejects plain http" "$T/out"; fi

# 8. real push to a local bare repository
git init -q --bare -b main "$T/remote.git"
make_config; opts false "$DEFAULT_INC" "file://$T/remote.git"
rm -rf "$T/data"
if run_keep ALLOW_FILE_URL=1 && grep -q 'pushed to main' "$T/out"; then ok "first push"; else bad "first push" "$T/out"; fi
files="$(git --git-dir="$T/remote.git" ls-tree -r --name-only main | tr '\n' ' ')"
[ "$files" = "automations.yaml blueprints/automation/x/bp.yaml configuration.yaml scenes.yaml scripts.yaml " ] \
  && ok "remote has exactly the allowlist" || bad "remote has exactly the allowlist ($files)"
if run_keep ALLOW_FILE_URL=1 && grep -q 'no changes' "$T/out"; then ok "second run: no changes"; else bad "second run: no changes" "$T/out"; fi
printf -- '- id: "3"\n  alias: New\n  actions: []\n' >> "$T/cfg/automations.yaml"
rm "$T/cfg/scenes.yaml"
if run_keep ALLOW_FILE_URL=1 && grep -q 'pushed to main' "$T/out"; then ok "change is pushed"; else bad "change is pushed" "$T/out"; fi
n="$(git --git-dir="$T/remote.git" rev-list --count main)"
[ "$n" = "2" ] && ok "history appended (2 commits)" || bad "history appended ($n commits)"
git --git-dir="$T/remote.git" ls-tree -r --name-only main | grep -q scenes.yaml && bad "deleted file removed" || ok "deleted file removed"
# Fresh data dir must still work against existing remote history.
rm -rf "$T/data"; printf '# c\n' >> "$T/cfg/scripts.yaml"
if run_keep ALLOW_FILE_URL=1 && grep -q 'pushed to main' "$T/out"; then ok "push after data reset"; else bad "push after data reset" "$T/out"; fi
n="$(git --git-dir="$T/remote.git" rev-list --count main)"
[ "$n" = "3" ] && ok "history kept after data reset (3 commits)" || bad "history kept after data reset ($n commits)"
if grep -rq 'tok_SHOULD_NOT_LEAK_123' "$T/out" "$T/data/repo/.git/config" "$T/remote.git" 2>/dev/null; then
  bad "token not in log, git config or remote"
else
  ok "token not in log, git config or remote"
fi

# 9. integration settings from .storage/core.config_entries
make_config
cat > "$T/cfg/.storage/core.config_entries" <<'EOF'
{"version":1,"data":{"entries":[
 {"entry_id":"AL1","domain":"adaptive_lighting","title":"Kitchen / Entry / Bathroom",
  "data":{"name":"Kitchen / Entry / Bathroom"},
  "options":{"sleep_brightness":5,"take_over_control":true,"lights":["light.kitchen_top_lamp"],"api_key":"should-be-redacted-1"}},
 {"entry_id":"AL2","domain":"adaptive_lighting","title":"Work Station Lamp","data":{},"options":{"max_brightness":80}},
 {"entry_id":"TG1","domain":"telegram_bot","title":"Bot","data":{"api_key":"TELEGRAM_SHOULD_NOT_APPEAR"},"options":{}},
 {"entry_id":"X1","domain":"adaptive_light","title":"Kitchen Zone","data":{"nested":{"auth_token":"nested-should-be-redacted"}},"options":{"timeout":60}}
]}}
EOF
opts true "$DEFAULT_INC"
jq '. + {config_entries:["adaptive_lighting","adaptive_light"]}' "$T/options.json" > "$T/o2" && mv "$T/o2" "$T/options.json"
if run && grep -q 'dry run finished' "$T/out"; then ok "config entries dry run passes"; else bad "config entries dry run passes" "$T/out"; fi
listed="$(sed -n '/would be exported/,/dry run finished/p' "$T/out")"
for want in config_entries/adaptive_lighting/kitchen_entry_bathroom.json config_entries/adaptive_lighting/work_station_lamp.json config_entries/adaptive_light/kitchen_zone.json; do
  echo "$listed" | grep -q "  $want$" && ok "exports $want" || bad "exports $want" "$T/out"
done
echo "$listed" | grep -q telegram && bad "other integrations not exported" "$T/out" || ok "other integrations not exported"
f="$T/data/stage/config_entries/adaptive_lighting/kitchen_entry_bathroom.json"
[ "$(jq -r .options.sleep_brightness "$f")" = "5" ] && ok "AL options kept" || bad "AL options kept"
[ "$(jq -r .options.api_key "$f")" = "REDACTED" ] && ok "credential-like key redacted" || bad "credential-like key redacted"
[ "$(jq -r .data.nested.auth_token "$T/data/stage/config_entries/adaptive_light/kitchen_zone.json")" = "REDACTED" ] && ok "nested credential redacted" || bad "nested credential redacted"
grep -rq 'TELEGRAM_SHOULD_NOT_APPEAR\|should-be-redacted' "$T/data/stage" && bad "no secret text in stage" || ok "no secret text in stage"
# bad domain name
jq '.config_entries=["../x"]' "$T/options.json" > "$T/o2" && mv "$T/o2" "$T/options.json"
if ! run && grep -q 'config_entries: domain names' "$T/out"; then ok "rejects bad domain"; else bad "rejects bad domain" "$T/out"; fi
# option missing entirely (older installs) must still work
jq 'del(.config_entries)' "$T/options.json" > "$T/o2" && mv "$T/o2" "$T/options.json"
if run && ! grep -q config_entries "$T/out"; then ok "works without config_entries option"; else bad "works without config_entries option" "$T/out"; fi

# 10. own cards from www
make_config; mkdir -p "$T/cfg/www/community/x"
echo 'const a = 1;' > "$T/cfg/www/my-card.js"; echo 'x' > "$T/cfg/www/photo.jpg"; echo 'x' > "$T/cfg/www/community/x/x.js"; echo 'x' > "$T/cfg/blueprints/automation/x/a.js"
opts true '["automations.yaml","blueprints","www"]'
if run; then ok "www dry run passes"; else bad "www dry run passes" "$T/out"; fi
grep -q '  www/my-card.js$' "$T/out" && ok "exports own card" || bad "exports own card" "$T/out"
grep -q 'community\|photo.jpg\|a.js' "$T/out" && bad "no HACS cards, pictures or other js" "$T/out" || ok "no HACS cards, pictures or other js"
printf 'const t = "%s";\n' "$SECRET_VALUE" >> "$T/cfg/www/my-card.js"
if ! run && grep -q "found in www/my-card.js" "$T/out"; then ok "secret in a card blocks export"; else bad "secret in a card blocks export" "$T/out"; fi

# 11. dashboards and helpers from .storage
make_config; S="$T/cfg/.storage"
echo '{"version":1,"key":"lovelace.home_3d","data":{"config":{"title":"Home 3D","views":[{"card":{"access_token":"dash-should-be-redacted"}}]}}}' > "$S/lovelace.home_3d"
echo '{"data":{"items":[{"url_path":"home-3d"}]}}' > "$S/lovelace_dashboards"
echo '{"data":{"items":[{"url":"/local/home-3d.js?v=1"}]}}' > "$S/lovelace_resources"
echo '{"data":{"items":[{"id":"mood","options":["Normal"]}]}}' > "$S/input_select"
echo '{"data":{"items":[{"person":"PERSON_NOT_EXPORTED"}]}}' > "$S/person"
opts true "$DEFAULT_INC"; jq '. + {dashboards:true, helpers:true}' "$T/options.json" > "$T/o2" && mv "$T/o2" "$T/options.json"
if run; then ok "dashboards dry run passes"; else bad "dashboards dry run passes" "$T/out"; fi
for want in dashboards/_list.json dashboards/_resources.json dashboards/home_3d.json helpers/input_select.json; do
  grep -q "  $want$" "$T/out" && ok "exports $want" || bad "exports $want" "$T/out"
done
[ "$(jq -r .config.title "$T/data/stage/dashboards/home_3d.json")" = "Home 3D" ] && ok "dashboard kept" || bad "dashboard kept"
grep -rq 'dash-should-be-redacted\|PERSON_NOT_EXPORTED' "$T/data/stage" && bad "only chosen .storage files, redacted" || ok "only chosen .storage files, redacted"
[ -e "$T/data/stage/.storage" ] && bad "no .storage folder in the export" || ok "no .storage folder in the export"
jq '.dashboards=false | .helpers=false' "$T/options.json" > "$T/o2" && mv "$T/o2" "$T/options.json"
if run && ! grep -q '  dashboards/\|  helpers/' "$T/out"; then ok "both can be turned off"; else bad "both can be turned off" "$T/out"; fi

echo
echo "passed: $PASS, failed: $FAILN"
[ "$FAILN" -eq 0 ]
