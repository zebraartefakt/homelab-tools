#!/usr/bin/env bash
# =============================================================================
# tests/run-tests.sh -- einfacher Bash-Test-Runner fuer inventory/host-
# inventory.sh, ohne Netz/Docker-Abhaengigkeit fuer die eigentlichen Tests
# (syft/grype/ss/systemctl werden als Fixtures/Stubs ersetzt). Einzige
# Ausnahme: fehlt ein natives "jq" auf PATH, wird einmalig ein statisches jq
# aus dem gepinnten jq-Docker-Image nach tests/.bin/ extrahiert (gitignored,
# bleibt lokal) -- Docker wird dafuer nur beim allerersten Lauf in dieser
# Umgebung gebraucht, nicht fuer die Tests selbst.
# =============================================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
SCRIPT="$REPO_DIR/inventory/host-inventory.sh"
FIXTURES="$TESTS_DIR/fixtures"

PASS=0
FAIL=0
CURRENT_TEST=""

ok() { PASS=$((PASS + 1)); echo "  ok - $CURRENT_TEST"; }
not_ok() { FAIL=$((FAIL + 1)); echo "  NOT OK - $CURRENT_TEST: $1"; }

assert_eq() {
  local actual="$1" expected="$2" msg="${3:-}"
  if [ "$actual" = "$expected" ]; then
    ok
  else
    not_ok "$msg erwartet '$expected', bekommen '$actual'"
  fi
}

run_test() {
  CURRENT_TEST="$1"
  shift
  "$@"
}

# Ein natives jq fuer diese Sandbox sicherstellen (nicht Teil des Skripts
# selbst -- das verlangt echtes jq auf PATH, siehe REQUIRED_BINS).
ensure_jq() {
  if command -v jq >/dev/null 2>&1; then return; fi
  mkdir -p "$TESTS_DIR/.bin"
  if [ ! -x "$TESTS_DIR/.bin/jq" ]; then
    echo "bootstrap: kein natives jq gefunden, extrahiere aus ghcr.io/jqlang/jq:latest nach tests/.bin/ ..." >&2
    local cid
    cid="$(docker create ghcr.io/jqlang/jq:latest)"
    docker cp "$cid:/jq" "$TESTS_DIR/.bin/jq" >/dev/null 2>&1 \
      || docker cp "$cid:/usr/bin/jq" "$TESTS_DIR/.bin/jq" >/dev/null
    docker rm "$cid" >/dev/null
    chmod +x "$TESTS_DIR/.bin/jq"
  fi
  export PATH="$TESTS_DIR/.bin:$PATH"
}
ensure_jq

# Die Fixture-Stub-Verzeichnisse unten (fake-bin-*) enthalten auch einen
# "docker"-Stub, der IMMER "docker info" fehlschlagen laesst -- sonst wuerde
# das Skript in dieser Sandbox das echte, auf den Docker-Socket des ECHTEN
# Hosts durchgereichte "docker" auf PATH finden und gegen reale Container
# laufen statt gegen die Fixtures (beobachtet: 41 echte Container auf media
# sichtbar, obwohl diese Tests isoliert/offline laufen sollen). Die
# Stub-Verzeichnisse werden deshalb IMMER vor dem geerbten PATH eingehaengt.

# =============================================================================
echo "== strip_nix_store_hash =="
# shellcheck disable=SC1090
source "$SCRIPT"
# host-inventory.sh sourced oben per `set -euo pipefail` -- "set -e" wirkt
# shellbreit und wuerde sonst diesen Runner beim ersten fehlschlagenden
# Integrationstest (gewollt nichtnull exitender main()-Aufruf) sofort
# stillschweigend abbrechen, statt weiterzutesten. Nur "-e" zuruecknehmen,
# "-u"/"pipefail" von oben bleiben aktiv.
set +e

test_strip_hash_basic() {
  local out
  out="$(printf '/nix/store/abcdefghijklmnopqrstuvwxyzabcdef-hello-1.2.3\n' | strip_nix_store_hash)"
  assert_eq "$out" "hello-1.2.3" "strip_nix_store_hash (einfacher Fall)"
}
run_test "strip_nix_store_hash entfernt 32-stelligen Hash-Praefix" test_strip_hash_basic

test_strip_hash_multiple_dashes() {
  local out
  out="$(printf '/nix/store/0123456789abcdefghijklmnopqrstuv-brotli-1.2.1-lib\n' | strip_nix_store_hash)"
  assert_eq "$out" "brotli-1.2.1-lib" "strip_nix_store_hash (mehrteiliger Output-Suffix)"
}
run_test "strip_nix_store_hash laesst Name mit mehreren Bindestrichen intakt" test_strip_hash_multiple_dashes

test_strip_hash_no_prefix() {
  local out
  out="$(printf 'already-stripped-1.0.0\n' | strip_nix_store_hash)"
  assert_eq "$out" "already-stripped-1.0.0" "strip_nix_store_hash (kein Store-Pfad-Praefix)"
}
run_test "strip_nix_store_hash laesst Zeilen ohne Store-Pfad-Praefix unveraendert" test_strip_hash_no_prefix

# =============================================================================
echo "== summarize_vulns =="

test_summarize_vulns_sample() {
  local out="$TESTS_DIR/.tmp-vulns-sample.json"
  summarize_vulns "$FIXTURES/grype/sample.json" "image:test:v1" "$out"
  local count id1 sev1 cvss1 fixed1 id2 cvss2 sev2 fixed2
  count="$(jq 'length' "$out")"
  id1="$(jq -r '.[0].id' "$out")"
  sev1="$(jq -r '.[0].severity' "$out")"
  cvss1="$(jq -r '.[0].cvss' "$out")"
  fixed1="$(jq -c '.[0].fixed_versions' "$out")"
  id2="$(jq -r '.[1].id' "$out")"
  sev2="$(jq -r '.[1].severity' "$out")"
  cvss2="$(jq -r '.[1].cvss' "$out")"
  fixed2="$(jq -c '.[1].fixed_versions' "$out")"
  rm -f "$out"
  [ "$count" = "2" ] || { not_ok "erwartet 2 Treffer, bekommen $count"; return; }
  [ "$id1" = "CVE-2024-0001" ] || { not_ok "id[0] falsch: $id1"; return; }
  [ "$sev1" = "Critical" ] || { not_ok "severity[0] falsch: $sev1"; return; }
  [ "$cvss1" = "9.8" ] || { not_ok "cvss[0] sollte max(7.5,9.8)=9.8 sein, bekommen $cvss1"; return; }
  [ "$fixed1" = '["1.2.4"]' ] || { not_ok "fixed_versions[0] falsch: $fixed1"; return; }
  [ "$id2" = "CVE-2024-0002" ] || { not_ok "id[1] falsch: $id2"; return; }
  [ "$sev2" = "Unknown" ] || { not_ok "severity[1] sollte Fallback 'Unknown' sein, bekommen $sev2"; return; }
  [ "$cvss2" = "null" ] || { not_ok "cvss[1] sollte null sein (kein cvss-Feld), bekommen $cvss2"; return; }
  [ "$fixed2" = '[]' ] || { not_ok "fixed_versions[1] sollte [] sein (leeres fix-Objekt), bekommen $fixed2"; return; }
  ok
}
run_test "summarize_vulns: max-CVSS, Unknown/[]-Fallbacks, source-Label" test_summarize_vulns_sample

test_summarize_vulns_empty() {
  local out="$TESTS_DIR/.tmp-vulns-empty.json"
  summarize_vulns "$FIXTURES/grype/empty.json" "host" "$out"
  local count
  count="$(jq 'length' "$out")"
  rm -f "$out"
  assert_eq "$count" "0" "summarize_vulns auf leerer matches[]"
}
run_test "summarize_vulns liefert [] bei leerem grype-Ergebnis" test_summarize_vulns_empty

# =============================================================================
echo "== detect_os =="

test_detect_os_nixos() {
  OS_RELEASE_FILE="$FIXTURES/os-release-nixos"
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release"
  ERRORS_FILE="$TESTS_DIR/.tmp-errors-detect-nixos"
  : >"$ERRORS_FILE"
  detect_os
  rm -f "$ERRORS_FILE"
  [ "$OS_ID" = "nixos" ] || { not_ok "OS_ID sollte 'nixos' sein, bekommen '$OS_ID'"; return; }
  [ "$OS_VERSION" = "26.05" ] || { not_ok "OS_VERSION falsch: $OS_VERSION"; return; }
  [ "$OS_EXTRA_JSON" = "{}" ] || { not_ok "os.extra sollte fuer NixOS leer bleiben, bekommen $OS_EXTRA_JSON"; return; }
  ok
}
run_test "detect_os erkennt NixOS-Fixture korrekt" test_detect_os_nixos

test_detect_os_flatcar() {
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar"
  # shellcheck disable=SC2034 # von der gesourceten detect_os() gelesen
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release"
  ERRORS_FILE="$TESTS_DIR/.tmp-errors-detect-flatcar"
  : >"$ERRORS_FILE"
  detect_os
  rm -f "$ERRORS_FILE"
  [ "$OS_ID" = "flatcar" ] || { not_ok "OS_ID sollte 'flatcar' sein, bekommen '$OS_ID'"; return; }
  [ "$OS_VERSION" = "4230.2.0" ] || { not_ok "OS_VERSION falsch: $OS_VERSION"; return; }
  local board
  board="$(printf '%s' "$OS_EXTRA_JSON" | jq -r '.FLATCAR_BOARD')"
  [ "$board" = "amd64-usr" ] || { not_ok "os.extra.FLATCAR_BOARD falsch: $board"; return; }
  ok
}
run_test "detect_os erkennt Flatcar-Fixture + liest flatcar-release in os.extra" test_detect_os_flatcar

test_detect_os_missing_file() {
  # shellcheck disable=SC2034 # von der gesourceten detect_os() gelesen
  OS_RELEASE_FILE="$FIXTURES/does-not-exist"
  ERRORS_FILE="$TESTS_DIR/.tmp-errors-detect-missing"
  : >"$ERRORS_FILE"
  detect_os
  local errcount
  errcount="$(wc -l <"$ERRORS_FILE")"
  rm -f "$ERRORS_FILE"
  [ "$OS_ID" = "unknown" ] || { not_ok "OS_ID sollte bei fehlender Datei 'unknown' sein, bekommen '$OS_ID'"; return; }
  [ "$errcount" -ge 1 ] || { not_ok "fehlendes os-release sollte einen Fehler vermerken"; return; }
  ok
}
run_test "detect_os faellt bei fehlendem os-release auf 'unknown' zurueck + vermerkt Fehler" test_detect_os_missing_file

# =============================================================================
echo "== JSON-Schema (host.json / vulns.json / status.json) =="

HOST_SCHEMA_FILTER='
  has("schema") and has("host") and has("generated_at") and has("kernel")
  and has("uptime_s") and has("config_rev")
  and (has("os") and (.os|has("name")) and (.os|has("version")) and (.os|has("build_id")))
  and (has("units") and (.units|has("running")) and (.units|has("failed")) and (.units|has("timers")))
  and (has("listening") and (.listening|type=="array"))
  and (has("containers") and (.containers|type=="array"))
  and (has("images") and (.images|type=="array"))
  and (.schema|type=="number") and (.uptime_s|type=="number")
'
VULNS_SCHEMA_FILTER='
  type == "array" and all(.[];
    has("id") and has("severity") and has("package")
    and has("installed_version") and has("fixed_versions") and has("source")
  )
'
STATUS_SCHEMA_FILTER='
  has("ok") and has("generated_at") and has("duration_s") and has("errors")
  and (.ok|type=="boolean") and (.duration_s|type=="number") and (.errors|type=="array")
'

validates() {
  local file="$1" filter="$2"
  jq -e "$filter" "$file" >/dev/null 2>&1
}

test_host_schema_valid() {
  if validates "$FIXTURES/schema/host.valid.json" "$HOST_SCHEMA_FILTER"; then ok; else not_ok "gueltiges host.json wurde abgelehnt"; fi
}
run_test "host.json-Schema akzeptiert gueltiges Fixture" test_host_schema_valid

test_host_schema_invalid() {
  if validates "$FIXTURES/schema/host.invalid.json" "$HOST_SCHEMA_FILTER"; then not_ok "unvollstaendiges host.json wurde faelschlich akzeptiert"; else ok; fi
}
run_test "host.json-Schema lehnt Fixture ohne os/units/listening/containers/images ab" test_host_schema_invalid

test_vulns_schema_valid() {
  if validates "$FIXTURES/schema/vulns.valid.json" "$VULNS_SCHEMA_FILTER"; then ok; else not_ok "gueltiges vulns.json wurde abgelehnt"; fi
}
run_test "vulns.json-Schema akzeptiert gueltiges Fixture" test_vulns_schema_valid

test_vulns_schema_invalid() {
  if validates "$FIXTURES/schema/vulns.invalid.json" "$VULNS_SCHEMA_FILTER"; then not_ok "unvollstaendiges vulns.json wurde faelschlich akzeptiert"; else ok; fi
}
run_test "vulns.json-Schema lehnt Eintrag ohne package/installed_version/... ab" test_vulns_schema_invalid

test_status_schema_valid() {
  if validates "$FIXTURES/schema/status.valid.json" "$STATUS_SCHEMA_FILTER"; then ok; else not_ok "gueltiges status.json wurde abgelehnt"; fi
}
run_test "status.json-Schema akzeptiert gueltiges Fixture" test_status_schema_valid

test_status_schema_invalid() {
  if validates "$FIXTURES/schema/status.invalid.json" "$STATUS_SCHEMA_FILTER"; then not_ok "status.json ohne 'ok' wurde faelschlich akzeptiert"; else ok; fi
}
run_test "status.json-Schema lehnt Fixture ohne 'ok' ab" test_status_schema_invalid

# Die vom echten Skript erzeugten Dateien muessen dasselbe Schema erfuellen
# wie die Fixtures -- siehe die beiden Integrationstests unten, die
# "validates" auf ihre eigene Ausgabe anwenden.

# =============================================================================
echo "== Integration: main() Fehlerpfad (Scan-Schritt schlaegt fehl) =="

test_errorpath_soft() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-soft-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$FIXTURES/fake-bin-syft-fails:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  local ok_val errcount
  if [ ! -d "$out_dir/latest" ]; then
    not_ok "latest/ wurde trotz Scan-Fehler nicht geschrieben (Log: $(cat "$out_dir.log" 2>/dev/null))"
    rm -rf "$out_dir" "$out_dir.log"
    return
  fi
  ok_val="$(jq -r '.ok' "$out_dir/latest/status.json")"
  errcount="$(jq '.errors | length' "$out_dir/latest/status.json")"
  local schema_ok=1
  validates "$out_dir/latest/host.json" "$HOST_SCHEMA_FILTER" || schema_ok=0
  validates "$out_dir/latest/status.json" "$STATUS_SCHEMA_FILTER" || schema_ok=0
  validates "$out_dir/latest/vulns.json" "$VULNS_SCHEMA_FILTER" || schema_ok=0
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -ne 0 ] || { not_ok "Skript sollte bei ok=false mit != 0 enden"; return; }
  [ "$ok_val" = "false" ] || { not_ok "status.ok sollte 'false' sein, bekommen '$ok_val'"; return; }
  [ "$errcount" -ge 1 ] || { not_ok "status.errors sollte mind. 1 Eintrag haben"; return; }
  [ "$schema_ok" -eq 1 ] || { not_ok "host.json/status.json/vulns.json erfuellen nach einem Teilfehler nicht mehr das Schema"; return; }
  ok
}
run_test "main(): fehlschlagender syft-Scan -> ok=false, errors gefuellt, latest/ trotzdem geschrieben und schema-konform" test_errorpath_soft

# =============================================================================
echo "== Integration: main() Erfolgspfad (gestubbte Tools) =="

test_happy_path() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-ok-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  if [ ! -d "$out_dir/latest" ]; then
    not_ok "latest/ wurde im Erfolgspfad nicht geschrieben (Log: $(cat "$out_dir.log" 2>/dev/null))"
    rm -rf "$out_dir" "$out_dir.log"
    return
  fi
  local ok_val host_name schema_ok=1
  ok_val="$(jq -r '.ok' "$out_dir/latest/status.json")"
  host_name="$(jq -r '.host' "$out_dir/latest/host.json")"
  validates "$out_dir/latest/host.json" "$HOST_SCHEMA_FILTER" || schema_ok=0
  validates "$out_dir/latest/status.json" "$STATUS_SCHEMA_FILTER" || schema_ok=0
  validates "$out_dir/latest/vulns.json" "$VULNS_SCHEMA_FILTER" || schema_ok=0
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -eq 0 ] || { not_ok "Skript sollte im Erfolgspfad mit 0 enden, bekommen $rc"; return; }
  [ "$ok_val" = "true" ] || { not_ok "status.ok sollte 'true' sein, bekommen '$ok_val'"; return; }
  [ "$host_name" = "test-host" ] || { not_ok "host.json 'host' falsch: $host_name"; return; }
  [ "$schema_ok" -eq 1 ] || { not_ok "host.json/status.json/vulns.json erfuellen im Erfolgspfad nicht das Schema"; return; }
  ok
}
run_test "main(): gestubbtes syft+grype -> ok=true, latest/ schema-konform" test_happy_path

# =============================================================================
echo "== Integration: main() CONFIG_REV_CMD schlaegt fehl (G12/v0.1.2-Bug) =="
# Regressionstest fuer den G12/v0.1.2-Bug: CONFIG_REV_CMD lief ueber
# "bash -c ..." mit "2>/dev/null" -- auf G12 fehlte "bash" im von
# writeShellApplication zusammengestellten PATH (nur runtimeInputs, "bash"
# ist dort nur Shebang-Interpreter, kein runtimeInput), wodurch
# CONFIG_REV_CMD mit "bash: command not found" fehlschlug, aber wegen des
# verschluckten stderr unsichtbar blieb UND status.ok faelschlich auf
# false zog, obwohl alle Scan-Ergebnisse gueltig waren.
test_config_rev_warning() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-configrev-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  CONFIG_REV_CMD="definitely-not-a-real-command-xyz" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  if [ ! -d "$out_dir/latest" ]; then
    not_ok "latest/ wurde bei fehlschlagendem CONFIG_REV_CMD nicht geschrieben (Log: $(cat "$out_dir.log" 2>/dev/null))"
    rm -rf "$out_dir" "$out_dir.log"
    return
  fi
  local ok_val errcount warncount warntext config_rev_val
  ok_val="$(jq -r '.ok' "$out_dir/latest/status.json")"
  errcount="$(jq '.errors | length' "$out_dir/latest/status.json")"
  warncount="$(jq '.warnings | length' "$out_dir/latest/status.json")"
  warntext="$(jq -r '.warnings[0]' "$out_dir/latest/status.json")"
  config_rev_val="$(jq -r '.config_rev' "$out_dir/latest/host.json")"
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -eq 0 ] || { not_ok "Skript sollte bei fehlschlagendem CONFIG_REV_CMD trotzdem mit 0 enden, bekommen $rc"; return; }
  [ "$ok_val" = "true" ] || { not_ok "status.ok sollte trotz fehlschlagendem CONFIG_REV_CMD 'true' bleiben (config_rev ist Metadatum, kein Scan-Ergebnis), bekommen '$ok_val'"; return; }
  [ "$errcount" -eq 0 ] || { not_ok "status.errors sollte bei einem reinen config_rev-Problem leer bleiben, bekommen $errcount Eintraege"; return; }
  [ "$warncount" -ge 1 ] || { not_ok "status.warnings sollte mind. 1 Eintrag haben"; return; }
  case "$warntext" in
    *config_rev*) ;;
    *) not_ok "warnings[0] sollte 'config_rev' erwaehnen, bekommen '$warntext'"; return ;;
  esac
  case "$warntext" in
    *"command not found"*|*"definitely-not-a-real-command-xyz"*) ;;
    *) not_ok "warnings[0] sollte den stderr-Grund des fehlgeschlagenen CONFIG_REV_CMD enthalten statt ihn zu verschlucken, bekommen '$warntext'"; return ;;
  esac
  [ "$config_rev_val" = "null" ] || { not_ok "host.json config_rev sollte bei fehlschlagendem CONFIG_REV_CMD null sein, bekommen '$config_rev_val'"; return; }
  ok
}
run_test "main(): fehlschlagendes CONFIG_REV_CMD -> ok=true + warnings gefuellt (mit Grund), errors bleibt leer" test_config_rev_warning

test_rotation() {
  local out_dir jq_bin_dir rc1 rc2
  out_dir="$TESTS_DIR/.tmp-run-rot-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  run_once() {
    OUTPUT_DIR="$out_dir" \
    GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
    TOOL_MODE=native \
    OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
    FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
    HOST_NAME="test-host" \
    PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
      bash "$SCRIPT" >/dev/null 2>&1
  }
  run_once; rc1=$?
  local first_gen
  first_gen="$(jq -r '.generated_at' "$out_dir/latest/host.json" 2>/dev/null)"
  sleep 1
  run_once; rc2=$?
  local prev_exists second_gen
  prev_exists=0
  [ -d "$out_dir/previous" ] && prev_exists=1
  second_gen="$(jq -r '.generated_at' "$out_dir/previous/host.json" 2>/dev/null)"
  rm -rf "$out_dir"

  [ "$rc1" -eq 0 ] && [ "$rc2" -eq 0 ] || { not_ok "einer der beiden Laeufe schlug fehl (rc1=$rc1 rc2=$rc2)"; return; }
  [ "$prev_exists" -eq 1 ] || { not_ok "previous/ wurde beim zweiten Lauf nicht angelegt"; return; }
  [ "$second_gen" = "$first_gen" ] || { not_ok "previous/ sollte den generated_at des ERSTEN Laufs tragen (erwartet '$first_gen', bekommen '$second_gen')"; return; }
  ok
}
run_test "main(): zweiter Lauf rotiert altes latest/ nach previous/" test_rotation

test_tmpdir_unwritable() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-tmpdir-$$"
  local bogus_tmpdir="$TESTS_DIR/.tmp-unwritable-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir" "$bogus_tmpdir"
  mkdir -p "$bogus_tmpdir"
  chmod 000 "$bogus_tmpdir"

  TMPDIR="$bogus_tmpdir" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?

  # Das geerbte TMPDIR bleibt unberuehrt (Skript muss sein eigenes, auf
  # OUTPUT_DIR basierendes TMPDIR exportieren statt das hier absichtlich
  # nicht beschreibbare zu benutzen) -- chmod wieder lesbar machen, um das
  # nachpruefen und aufraeumen zu koennen.
  chmod 755 "$bogus_tmpdir"
  local bogus_empty=1
  [ -z "$(ls -A "$bogus_tmpdir" 2>/dev/null)" ] || bogus_empty=0
  rm -rf "$bogus_tmpdir"

  local ok_val=""
  if [ -d "$out_dir/latest" ]; then
    ok_val="$(jq -r '.ok' "$out_dir/latest/status.json" 2>/dev/null)"
  fi
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -eq 0 ] || { not_ok "Skript sollte trotz nicht beschreibbarem geerbtem TMPDIR mit 0 enden, bekommen $rc"; return; }
  [ "$ok_val" = "true" ] || { not_ok "status.ok sollte trotzdem 'true' sein, bekommen '$ok_val'"; return; }
  [ "$bogus_empty" -eq 1 ] || { not_ok "im nicht beschreibbaren geerbten TMPDIR wurde trotzdem etwas angelegt"; return; }
  ok
}
run_test "main(): nicht beschreibbares geerbtes TMPDIR -> Skript ignoriert es (eigenes TMPDIR unter OUTPUT_DIR) und funktioniert" test_tmpdir_unwritable

# =============================================================================
echo "== Integration: main() mit auf runtimeInputs beschraenktem PATH =="
# Regressionstest fuer den G12/v0.1.1-Bug "hostname: command not found": die
# obigen Tests haengen "$PATH" (das volle, geerbte PATH der Testumgebung) ans
# Ende an -- ein Kommando, das im Skript aufgerufen aber in
# nix/host-inventory-package.nix's runtimeInputs vergessen wurde, faellt
# dadurch unbemerkt durch, wenn es zufaellig trotzdem irgendwo im geerbten
# PATH der Testumgebung installiert ist (so wie "hostname" hier im
# claude-runner-Container, aber nicht im von writeShellApplication
# zusammengestellten PATH auf G12). Dieser Test baut ein PATH NUR aus
# Symlinks auf die in runtimeInputs gelisteten Pakete (bzw. deren
# Fixture-Stubs) zusammen, ohne Fallback auf das geerbte PATH.

build_runtimeinputs_only_bindir() {
  local dir="$1" bin real
  mkdir -p "$dir"
  # coreutils/gnugrep/gnused/gawk: vom Testhost uebernommen -- das sind die
  # Pakete, die nix/host-inventory-package.nix als runtimeInputs listet,
  # hier nur unter ihren realen Binary-Namen gespiegelt. "bash" ist fuer die
  # "#!/usr/bin/env bash"-Shebang der untenstehenden Fixture-Stubs noetig
  # (ein reines Test-Artefakt -- echte syft/grype/docker/ss/systemctl-
  # Binaries sind native ELF-Programme ohne diese Anforderung).
  for bin in mktemp date mv rm mkdir sort head tr wc printf uname cat dirname \
             grep sed awk bash; do
    real="$(command -v "$bin" 2>/dev/null)" || { not_ok "Testhost hat kein '$bin', Test kann nicht laufen"; return 1; }
    ln -sf "$real" "$dir/$bin"
  done
  ln -sf "$(command -v jq)" "$dir/jq"
  # git: fuer den required_bins-Preflight UND fuer CONFIG_REV_CMD (siehe
  # test_restricted_runtimeinputs_path unten -- Regressionstest fuer den
  # G12/v0.1.2-Bug, bei dem CONFIG_REV_CMD ueber ein per PATH aufgeloestes
  # "bash" lief, das in runtimeInputs fehlte).
  ln -sf "$(command -v git)" "$dir/git"
  for bin in syft grype docker ss systemctl; do
    ln -sf "$FIXTURES/fake-bin-ok/$bin" "$dir/$bin"
  done
}

test_restricted_runtimeinputs_path() {
  local out_dir bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-restricted-$$"
  bin_dir="$TESTS_DIR/.tmp-bin-restricted-$$"
  rm -rf "$out_dir" "$bin_dir"
  build_runtimeinputs_only_bindir "$bin_dir" || { rm -rf "$out_dir" "$bin_dir"; return; }

  CONFIG_REV_CMD="git -C $REPO_DIR rev-parse HEAD" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="" \
  PATH="$bin_dir" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  local log host_name="" config_rev_val=""
  log="$(cat "$out_dir.log" 2>/dev/null)"
  if [ -d "$out_dir/latest" ]; then
    host_name="$(jq -r '.host' "$out_dir/latest/host.json" 2>/dev/null)"
    config_rev_val="$(jq -r '.config_rev' "$out_dir/latest/host.json" 2>/dev/null)"
  fi
  rm -rf "$out_dir" "$out_dir.log" "$bin_dir"

  [ "$rc" -eq 0 ] || { not_ok "Skript sollte mit einem auf runtimeInputs beschraenkten PATH erfolgreich laufen, bekommen rc=$rc (Log: $log)"; return; }
  [ -n "$host_name" ] && [ "$host_name" != "null" ] || { not_ok "HOST_NAME-Fallback lieferte keinen Namen unter restriktivem PATH (Log: $log)"; return; }
  [ -n "$config_rev_val" ] && [ "$config_rev_val" != "null" ] || { not_ok "config_rev sollte unter auf runtimeInputs beschraenktem PATH (CONFIG_REV_CMD laeuft ueber 'eval', nicht ueber ein per PATH aufgeloestes 'bash') gefuellt sein (Log: $log)"; return; }
  ok
}
run_test "main(): laeuft mit auf runtimeInputs-Binaries beschraenktem PATH (kein externes 'hostname' verfuegbar) -- HOST_NAME-Fallback nutzt 'uname -n', CONFIG_REV_CMD liefert config_rev" test_restricted_runtimeinputs_path

# =============================================================================
echo "== Integration: main() CONTAINERS=auto|docker|none (Host ganz ohne Container-Runtime) =="
# Regressionstest: ein Host ganz ohne Container-Runtime (z.B. ein reiner
# Rechen-Host, kein docker-Binary ueberhaupt) wertete ein fehlendes docker
# bisher immer als Fehler (ok=false) -- der Normalzustand dort, keine
# Teilausfall-Flagge. Wie test_restricted_runtimeinputs_path oben wird PATH
# bewusst NUR aus expliziten Symlinks aufgebaut, OHNE Fallback auf das geerbte PATH --
# sonst wuerde das echte, auf den Docker-Socket des Testhosts durchgereichte
# "docker" gefunden (siehe Kommentar oben "docker"-Stub) und "kein
# docker-Binary" waere gar nicht testbar.

build_bindir_with_docker() {
  local dir="$1" docker_stub="$2" bin real
  mkdir -p "$dir"
  for bin in mktemp date mv rm mkdir sort head tr wc printf uname cat dirname \
             grep sed awk bash; do
    real="$(command -v "$bin" 2>/dev/null)" || { not_ok "Testhost hat kein '$bin', Test kann nicht laufen"; return 1; }
    ln -sf "$real" "$dir/$bin"
  done
  ln -sf "$(command -v jq)" "$dir/jq"
  ln -sf "$(command -v git)" "$dir/git"
  for bin in syft grype ss systemctl; do
    ln -sf "$FIXTURES/fake-bin-no-docker/$bin" "$dir/$bin"
  done
  # Nur verlinken, wenn ein docker-Stub uebergeben wurde -- leer heisst
  # bewusst KEIN docker auf PATH (simuliert einen Host ganz ohne
  # Container-Runtime).
  [ -n "$docker_stub" ] && ln -sf "$docker_stub" "$dir/docker"
  return 0
}

run_with_bindir() {
  local bin_dir="$1" out_dir="$2" containers="$3"
  shift 3
  CONTAINERS="$containers" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$bin_dir" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
}

test_containers_auto_no_docker() {
  local out_dir bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-containers-auto-$$"
  bin_dir="$TESTS_DIR/.tmp-bin-containers-auto-$$"
  rm -rf "$out_dir" "$bin_dir"
  build_bindir_with_docker "$bin_dir" "" || { rm -rf "$out_dir" "$bin_dir"; return; }

  run_with_bindir "$bin_dir" "$out_dir" "auto"
  rc=$?
  local log ok_val="" errcount="" warncount="" warntext="" collected=""
  log="$(cat "$out_dir.log" 2>/dev/null)"
  if [ -d "$out_dir/latest" ]; then
    ok_val="$(jq -r '.ok' "$out_dir/latest/status.json" 2>/dev/null)"
    errcount="$(jq '.errors | length' "$out_dir/latest/status.json" 2>/dev/null)"
    warncount="$(jq '.warnings | length' "$out_dir/latest/status.json" 2>/dev/null)"
    warntext="$(jq -r '.warnings[0]' "$out_dir/latest/status.json" 2>/dev/null)"
    collected="$(jq -r '.containers_collected' "$out_dir/latest/host.json" 2>/dev/null)"
  fi
  rm -rf "$out_dir" "$out_dir.log" "$bin_dir"

  [ "$rc" -eq 0 ] || { not_ok "CONTAINERS=auto ohne docker-Binary sollte mit 0 enden, bekommen $rc (Log: $log)"; return; }
  [ "$ok_val" = "true" ] || { not_ok "status.ok sollte trotz fehlendem docker 'true' bleiben, bekommen '$ok_val'"; return; }
  [ "$errcount" = "0" ] || { not_ok "status.errors sollte leer bleiben, bekommen $errcount Eintraege"; return; }
  [ "$warncount" -ge 1 ] 2>/dev/null || { not_ok "status.warnings sollte mind. 1 Eintrag haben"; return; }
  case "$warntext" in
    *containers*) ;;
    *) not_ok "warnings[0] sollte 'containers' erwaehnen, bekommen '$warntext'"; return ;;
  esac
  [ "$collected" = "false" ] || { not_ok "host.json.containers_collected sollte 'false' sein, bekommen '$collected'"; return; }
  ok
}
run_test "main(): CONTAINERS=auto + kein docker-Binary -> ok=true, Warnung statt Fehler, containers_collected=false" test_containers_auto_no_docker

test_containers_docker_mode_no_docker() {
  local out_dir bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-containers-docker-$$"
  bin_dir="$TESTS_DIR/.tmp-bin-containers-docker-$$"
  rm -rf "$out_dir" "$bin_dir"
  build_bindir_with_docker "$bin_dir" "" || { rm -rf "$out_dir" "$bin_dir"; return; }

  run_with_bindir "$bin_dir" "$out_dir" "docker"
  rc=$?
  local log ok_val="" errcount="" errtext="" collected=""
  log="$(cat "$out_dir.log" 2>/dev/null)"
  if [ -d "$out_dir/latest" ]; then
    ok_val="$(jq -r '.ok' "$out_dir/latest/status.json" 2>/dev/null)"
    errcount="$(jq '.errors | length' "$out_dir/latest/status.json" 2>/dev/null)"
    errtext="$(jq -r '.errors[0]' "$out_dir/latest/status.json" 2>/dev/null)"
    collected="$(jq -r '.containers_collected' "$out_dir/latest/host.json" 2>/dev/null)"
  fi
  rm -rf "$out_dir" "$out_dir.log" "$bin_dir"

  [ "$rc" -ne 0 ] || { not_ok "CONTAINERS=docker ohne docker-Binary sollte mit != 0 enden (Verhalten wie bisher)"; return; }
  [ "$ok_val" = "false" ] || { not_ok "status.ok sollte 'false' sein, bekommen '$ok_val' (Log: $log)"; return; }
  [ "$errcount" -ge 1 ] 2>/dev/null || { not_ok "status.errors sollte mind. 1 Eintrag haben"; return; }
  case "$errtext" in
    *docker*) ;;
    *) not_ok "errors[0] sollte 'docker' erwaehnen, bekommen '$errtext'"; return ;;
  esac
  [ "$collected" = "false" ] || { not_ok "host.json.containers_collected sollte 'false' sein, bekommen '$collected'"; return; }
  ok
}
run_test "main(): CONTAINERS=docker + kein docker-Binary -> ok=false, Fehler (Verhalten wie bisher)" test_containers_docker_mode_no_docker

test_containers_auto_docker_info_fails() {
  local out_dir bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-containers-infofail-$$"
  bin_dir="$TESTS_DIR/.tmp-bin-containers-infofail-$$"
  rm -rf "$out_dir" "$bin_dir"
  # docker-Binary IST vorhanden, aber "docker info" schlaegt fehl (siehe
  # fake-bin-syft-fails/docker) -- das bleibt unter CONTAINERS=auto
  # weiterhin ein Fehler, nur das Fehlen des Binaries selbst wird zur
  # Warnung herabgestuft.
  build_bindir_with_docker "$bin_dir" "$FIXTURES/fake-bin-syft-fails/docker" || { rm -rf "$out_dir" "$bin_dir"; return; }

  run_with_bindir "$bin_dir" "$out_dir" "auto"
  rc=$?
  local log ok_val="" errcount="" collected=""
  log="$(cat "$out_dir.log" 2>/dev/null)"
  if [ -d "$out_dir/latest" ]; then
    ok_val="$(jq -r '.ok' "$out_dir/latest/status.json" 2>/dev/null)"
    errcount="$(jq '.errors | length' "$out_dir/latest/status.json" 2>/dev/null)"
    collected="$(jq -r '.containers_collected' "$out_dir/latest/host.json" 2>/dev/null)"
  fi
  rm -rf "$out_dir" "$out_dir.log" "$bin_dir"

  [ "$rc" -ne 0 ] || { not_ok "CONTAINERS=auto mit vorhandenem, aber nicht erreichbarem docker sollte mit != 0 enden"; return; }
  [ "$ok_val" = "false" ] || { not_ok "status.ok sollte 'false' sein (erreichbares, aber kaputtes docker bleibt ein Fehler), bekommen '$ok_val' (Log: $log)"; return; }
  [ "$errcount" -ge 1 ] 2>/dev/null || { not_ok "status.errors sollte mind. 1 Eintrag haben"; return; }
  [ "$collected" = "false" ] || { not_ok "host.json.containers_collected sollte 'false' sein, bekommen '$collected'"; return; }
  ok
}
run_test "main(): CONTAINERS=auto + docker vorhanden aber 'docker info' schlaegt fehl -> weiterhin ok=false (nur fehlendes Binary wird zur Warnung)" test_containers_auto_docker_info_fails

test_containers_none_skips_silently() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-containers-none-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  CONTAINERS="none" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  HOST_NAME="test-host" \
  PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  local log ok_val="" errcount="" warncount="" collected="" schema_ok=1
  log="$(cat "$out_dir.log" 2>/dev/null)"
  if [ -d "$out_dir/latest" ]; then
    ok_val="$(jq -r '.ok' "$out_dir/latest/status.json" 2>/dev/null)"
    errcount="$(jq '.errors | length' "$out_dir/latest/status.json" 2>/dev/null)"
    warncount="$(jq '.warnings | length' "$out_dir/latest/status.json" 2>/dev/null)"
    collected="$(jq -r '.containers_collected' "$out_dir/latest/host.json" 2>/dev/null)"
    validates "$out_dir/latest/host.json" "$HOST_SCHEMA_FILTER" || schema_ok=0
  fi
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -eq 0 ] || { not_ok "CONTAINERS=none sollte mit 0 enden, bekommen $rc (Log: $log)"; return; }
  [ "$ok_val" = "true" ] || { not_ok "status.ok sollte 'true' sein, bekommen '$ok_val'"; return; }
  [ "$errcount" = "0" ] || { not_ok "status.errors sollte leer bleiben, bekommen $errcount Eintraege"; return; }
  [ "$warncount" = "0" ] || { not_ok "status.warnings sollte bei CONTAINERS=none leer bleiben (kein Vermerk), bekommen $warncount Eintraege"; return; }
  [ "$collected" = "false" ] || { not_ok "host.json.containers_collected sollte 'false' sein, bekommen '$collected'"; return; }
  [ "$schema_ok" -eq 1 ] || { not_ok "host.json erfuellt mit CONTAINERS=none nicht mehr das Schema"; return; }
  ok
}
run_test "main(): CONTAINERS=none ueberspringt Container-/Image-Inventar ohne Warnung, containers_collected=false" test_containers_none_skips_silently

test_containers_invalid_value() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-containers-invalid-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  CONTAINERS="bogus" \
  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  FLATCAR_RELEASE_FILE="$FIXTURES/flatcar-release" \
  PATH="$FIXTURES/fake-bin-ok:$jq_bin_dir:$PATH" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  local out_dir_exists=0
  [ -e "$out_dir" ] && out_dir_exists=1
  local log_mentions_containers=0
  grep -q "CONTAINERS" "$out_dir.log" 2>/dev/null && log_mentions_containers=1
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -ne 0 ] || { not_ok "ungueltiges CONTAINERS sollte mit != 0 abbrechen"; return; }
  [ "$out_dir_exists" -eq 0 ] || { not_ok "OUTPUT_DIR sollte beim Preflight-Abbruch gar nicht erst angelegt werden"; return; }
  [ "$log_mentions_containers" -eq 1 ] || { not_ok "Fehlermeldung sollte den ungueltigen CONTAINERS-Wert benennen"; return; }
  ok
}
run_test "main(): ungueltiger CONTAINERS-Wert bricht mit klarer Fehlermeldung VOR jedem Schreibzugriff ab" test_containers_invalid_value

# =============================================================================
echo "== Integration: main() Fehlerpfad (hart benoetigtes Werkzeug fehlt) =="

test_errorpath_hard() {
  local out_dir jq_bin_dir rc
  out_dir="$TESTS_DIR/.tmp-run-hard-$$"
  jq_bin_dir="$(dirname "$(command -v jq)")"
  rm -rf "$out_dir"

  OUTPUT_DIR="$out_dir" \
  GRYPE_CACHE_DIR="$out_dir/.grype-cache" \
  TOOL_MODE=native \
  OS_RELEASE_FILE="$FIXTURES/os-release-flatcar" \
  PATH="$FIXTURES/fake-bin-missing-ss:$jq_bin_dir:/usr/bin:/bin" \
    bash "$SCRIPT" >"$out_dir.log" 2>&1
  rc=$?
  local out_dir_exists=0
  [ -e "$out_dir" ] && out_dir_exists=1
  local log_mentions_ss=0
  grep -q "'ss' fehlt" "$out_dir.log" 2>/dev/null && log_mentions_ss=1
  rm -rf "$out_dir" "$out_dir.log"

  [ "$rc" -ne 0 ] || { not_ok "Skript sollte bei fehlendem 'ss' mit != 0 abbrechen"; return; }
  [ "$out_dir_exists" -eq 0 ] || { not_ok "OUTPUT_DIR sollte beim Preflight-Abbruch gar nicht erst angelegt werden"; return; }
  [ "$log_mentions_ss" -eq 1 ] || { not_ok "Fehlermeldung sollte das fehlende 'ss' benennen"; return; }
  ok
}
run_test "main(): fehlendes 'ss' bricht VOR jedem Schreibzugriff ab (kein latest/, kein OUTPUT_DIR)" test_errorpath_hard

# =============================================================================
echo "== Nix-Modul: CONFIG_REV_CMD-Quoting (host-inventory-module.nix) =="
# Regressionstest fuer den G12/v0.1.1-Bug, bei dem CONFIG_REV_CMD mit
# Leerzeichen (z.B. "git -C /opt/vps-nixos rev-parse HEAD") als roher,
# selbstgebauter String in "serviceConfig.Environment" landete -- systemd
# splittet eine unquotierte "Environment="-Zeile an jedem Leerzeichen in
# mehrere Variablen. Volle Verifikation braucht echtes Nix (per "environment
# = {...}" ausgewertet + "nix flake check", siehe README.md "Tests"); hier
# nur die statische Pruefung, dass das Modul weiterhin ueber das quotierende
# "environment"-Attrset laeuft statt ueber einen handgebauten String.
MODULE_FILE="$REPO_DIR/nix/host-inventory-module.nix"

test_module_uses_environment_attrset() {
  grep -qE '^\s*environment\s*=' "$MODULE_FILE" \
    || { not_ok "Modul sollte CONFIG_REV_CMD/OUTPUT_DIR/... ueber ein 'environment = {...}'-Attrset setzen (korrektes Quoting durch systemd-lib.nix), nicht ueber eine selbstgebaute 'Environment'-Liste"; return; }
  grep -qE 'CONFIG_REV_CMD[[:space:]]*=[[:space:]]*cfg\.configRevCommand' "$MODULE_FILE" \
    || { not_ok "CONFIG_REV_CMD sollte unveraendert (kein String-Zusammenbau) aus cfg.configRevCommand uebernommen werden"; return; }
  grep -qE '"CONFIG_REV_CMD=\$\{' "$MODULE_FILE" \
    && { not_ok "Modul baut CONFIG_REV_CMD weiterhin als rohen 'NAME=\${...}'-String zusammen -- das zerschneidet Leerzeichen in der generierten Unit"; return; }
  ok
}
run_test "host-inventory-module.nix: CONFIG_REV_CMD laeuft ueber das quotierende 'environment'-Attrset, nicht ueber einen rohen String" test_module_uses_environment_attrset

# =============================================================================
echo
echo "== Ergebnis: $PASS ok, $FAIL failed =="
[ "$FAIL" -eq 0 ]
