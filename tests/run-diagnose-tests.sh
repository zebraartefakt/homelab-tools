#!/usr/bin/env bash
# =============================================================================
# tests/run-diagnose-tests.sh -- Bash-Test-Runner fuer watchers/lib/diagnose.sh
# (Diagnosepaket + Fehlernormalisierung), ohne Netz/systemd/Docker: "systemctl"
# und "journalctl" werden je Testfall durch kleine Stub-Skripte in einem
# frischen Bin-Verzeichnis ersetzt (vorn im PATH), die ihre Antworten aus
# Fixture-Dateien des jeweiligen Testfalls lesen. Die reinen Funktionen
# (normalize_error, redact_secrets, diag_pick_error_line, diag_truncate_*)
# werden direkt gesourced geprueft -- diagnose.sh ist dafuer bewusst
# doppelnutzbar, siehe Kopfkommentar dort.
#
# Alle Scratch-Dateien landen unter tests/.tmp-diag-*/ (nicht /tmp), siehe
# CLAUDE.md "Nie nach /tmp ... schreiben".
# =============================================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
LIB="$REPO_DIR/watchers/lib/diagnose.sh"

# shellcheck source=lib/ensure-jq.sh
. "$TESTS_DIR/lib/ensure-jq.sh"
ensure_jq

PASS=0
FAIL=0
CURRENT_TEST=""

ok() { PASS=$((PASS + 1)); echo "  ok - $CURRENT_TEST"; }
not_ok() { FAIL=$((FAIL + 1)); echo "  NOT OK - $CURRENT_TEST: $1"; }

run_test() {
  CURRENT_TEST="$1"
  shift
  "$@"
}

assert_eq() {
  local actual="$1" expected="$2" msg="${3:-}"
  if [ "$actual" = "$expected" ]; then
    ok
  else
    not_ok "$msg erwartet '$expected', bekommen '$actual'"
  fi
}

# Die reinen Funktionen einmal in diese Shell holen. diagnose.sh setzt beim
# Sourcen bewusst KEINE Shell-Optionen (kein "set -e" quer durch den Runner),
# siehe Kopfkommentar dort.
# shellcheck source=../watchers/lib/diagnose.sh
. "$LIB"

# Baut ein frisches Arbeitsverzeichnis mit:
#   $WORK/bin/        -- vorn im PATH: systemctl-/journalctl-Stubs
#   $WORK/fixtures/   -- Antworten der Stubs, je Unit/InvocationID eine Datei:
#                        props-<unit>        "systemctl show <unit> -p ..."
#                        execstart-<unit>    "... -p ExecStart --value"
#                        unitfile-<unit>     "systemctl cat <unit>"
#                        journal-<invid>     "journalctl _SYSTEMD_INVOCATION_ID="
#                        journal-unit-<unit> "journalctl -u <unit>"
#   $WORK/calls.log   -- jeder Stub-Aufruf (fuer "nur lesende Befehle")
new_work_dir() {
  WORK="$TESTS_DIR/.tmp-diag-$$-$RANDOM"
  rm -rf "$WORK"
  mkdir -p "$WORK/bin" "$WORK/fixtures"
  : > "$WORK/calls.log"

  cat > "$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
printf 'systemctl %s\n' "$*" >> "$STUB_CALL_LOG"
cmd="${1:-}"
shift || true
case "$cmd" in
  show)
    unit="${1:-}"
    shift || true
    rest="$*"
    case "$rest" in
      *--value*)
        case "$rest" in
          *InvocationID*)
            awk -v u="$unit" '$1==u{print $2}' "$STUB_INVOCATIONS_FILE" 2>/dev/null
            ;;
          *ExecStart*)
            cat "$STUB_FIXTURE_DIR/execstart-$unit" 2>/dev/null
            ;;
        esac
        ;;
      *)
        cat "$STUB_FIXTURE_DIR/props-$unit" 2>/dev/null
        ;;
    esac
    ;;
  cat)
    cat "$STUB_FIXTURE_DIR/unitfile-${1:-}" 2>/dev/null
    ;;
  --failed)
    cat "$STUB_FAILED_UNITS_FILE" 2>/dev/null
    ;;
  *)
    echo "systemctl-stub: unerwarteter (womoeglich veraendernder) Aufruf: $cmd $*" >&2
    exit 64
    ;;
esac
exit 0
EOF
  chmod +x "$WORK/bin/systemctl"

  cat > "$WORK/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
printf 'journalctl %s\n' "$*" >> "$STUB_CALL_LOG"
inv=""
unit=""
want_unit=0
for a in "$@"; do
  if [ "$want_unit" = 1 ]; then unit="$a"; want_unit=0; continue; fi
  case "$a" in
    _SYSTEMD_INVOCATION_ID=*) inv="${a#*=}" ;;
    -u | --unit) want_unit=1 ;;
    --unit=*) unit="${a#*=}" ;;
  esac
done
if [ -n "$inv" ]; then
  cat "$STUB_FIXTURE_DIR/journal-$inv" 2>/dev/null
elif [ -n "$unit" ]; then
  cat "$STUB_FIXTURE_DIR/journal-unit-$unit" 2>/dev/null
fi
exit 0
EOF
  chmod +x "$WORK/bin/journalctl"

  : > "$WORK/invocations"
  : > "$WORK/failed-units"
}

cleanup_work_dir() { rm -rf "$WORK"; }

# Fuehrt diagnose.sh als eigenstaendiges Skript aus (wie der Watcher es tut)
# und legt das Paket nach $WORK/pkg.json.
run_diagnose() { # <unit> [state] [NAME=wert ...]
  local unit="$1"
  local state="${2:-failed}"
  shift 2 2>/dev/null || shift 1
  STUB_CALL_LOG="$WORK/calls.log" \
  STUB_FIXTURE_DIR="$WORK/fixtures" \
  STUB_INVOCATIONS_FILE="$WORK/invocations" \
  STUB_FAILED_UNITS_FILE="$WORK/failed-units" \
  HOST_LABEL="testhost" \
  PATH="$WORK/bin:$PATH" \
    env "$@" bash "$LIB" "$unit" "$state" >"$WORK/pkg.json" 2>"$WORK/pkg.err"
  RC=$?
}

pkg_field() { jq -r "$1" "$WORK/pkg.json"; }

# n Bytes Fuelltext (ASCII, eine Zeile) -- fuer die Kuerzungsgrenzen.
padding() { head -c "$1" /dev/zero | tr '\0' 'x'; }

# =============================================================================
echo "== normalize_error: stabil gegenueber Lauf-zu-Lauf-Rauschen =="

test_same_cause_different_noise_same_norm() {
  local a b
  a="$(normalize_error "2026-12-09T05:00:15Z ERROR: cannot connect to db (pid 1234) after 30s, cache a1b2c3d4e5f6, used 512MB (80%)")"
  b="$(normalize_error "2026-12-11T06:11:02Z ERROR: cannot connect to db (pid 98765) after 45s, cache ffeeddccbbaa, used 256MB (12%)")"
  if [ "$a" = "$b" ] && [ -n "$a" ]; then
    ok
  else
    not_ok "gleiche Ursache sollte dasselbe error_norm ergeben: '$a' vs '$b'"
  fi
}
run_test "gleiche Ursache mit anderen Zeitstempeln/PIDs/Hashes/Laufzeiten/Groessen ergibt dasselbe error_norm" test_same_cause_different_noise_same_norm

test_different_causes_differ() {
  local a b
  a="$(normalize_error "error: cannot connect to db at 05:00:15")"
  b="$(normalize_error "fatal: no space left on device at 05:00:15")"
  if [ "$a" != "$b" ]; then ok; else not_ok "verschiedene Ursachen ergaben dasselbe error_norm: '$a'"; fi
}
run_test "verschiedene Ursachen ergeben verschiedenes error_norm" test_different_causes_differ

test_versions_stay_distinguishable() {
  local a b
  a="$(normalize_error "wp core update: major.minor Sprung 7.1 -> 7.2, Abbruch per design")"
  b="$(normalize_error "wp core update: major.minor Sprung 7.2 -> 7.3, Abbruch per design")"
  if [ "$a" = "$b" ]; then
    not_ok "Versionsnummern duerfen NICHT normalisiert werden, sonst sind zwei Major-Spruenge ununterscheidbar: '$a'"
    return
  fi
  case "$a" in *"7.1 -> 7.2"*) ;; *) not_ok "Versionsnummern sollten unveraendert erhalten bleiben, bekommen '$a'"; return ;; esac
  ok
}
run_test "Versionsnummern bleiben stehen -- '7.1 -> 7.2' und '7.2 -> 7.3' bleiben unterscheidbar" test_versions_stay_distinguishable

test_store_paths_normalized() {
  local a b
  a="$(normalize_error "error: /nix/store/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa-foo-1.0/bin/foo not found")"
  b="$(normalize_error "error: /nix/store/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-foo-1.0/bin/foo not found")"
  if [ "$a" != "$b" ]; then not_ok "/nix/store-Pfade sollten zu <store> werden: '$a' vs '$b'"; return; fi
  case "$a" in *"<store>"*) ok ;; *) not_ok "erwartet Platzhalter <store> in '$a'" ;; esac
}
run_test "Store-Pfade werden zu <store> zusammengefasst" test_store_paths_normalized

test_normalize_reads_stdin() {
  local out
  out="$(printf 'ERROR: Timed Out after 12s\n' | normalize_error)"
  assert_eq "$out" "error: timed out after <dur>" "normalize_error ohne Argument (stdin):"
}
run_test "normalize_error liest ohne Argument von stdin und kleinschreibt/kuerzt Laufzeiten" test_normalize_reads_stdin

# =============================================================================
echo "== Auswahl der Fehlerzeile (NICHT einfach die letzte Journalzeile) =="

test_boilerplate_only_yields_nothing() {
  local out
  out="$(printf 'Starting Foo...\nMain process exited, code=exited, status=1/FAILURE\nFailed with result %s.\nUnit foo.service entered failed state.\n' "'exit-code'" | diag_pick_error_line)" || out=""
  assert_eq "$out" "" "reine systemd-Standardzeilen sollten keine Fehlerzeile liefern:"
}
run_test "nur systemd-Standardzeilen im Journal -> keine Fehlerzeile (error_norm bleibt leer)" test_boilerplate_only_yields_nothing

test_service_line_preferred_over_boilerplate() {
  local out
  out="$(printf 'Starting Foo...\nfoo: cannot open config: no such file or directory\nMain process exited, code=exited, status=1/FAILURE\nFailed with result %s.\n' "'exit-code'" | diag_pick_error_line)"
  assert_eq "$out" "foo: cannot open config: no such file or directory" "Dienst-Zeile sollte der systemd-Boilerplate vorgezogen werden:"
}
run_test "Meldung des Dienstes selbst wird der systemd-Standardzeile vorgezogen" test_service_line_preferred_over_boilerplate

test_last_error_line_wins() {
  local out
  out="$(printf 'warning: retrying\nerror: first problem\nerror: second problem\nFailed with result %s.\n' "'exit-code'" | diag_pick_error_line)"
  assert_eq "$out" "error: second problem" "von mehreren Fehlerzeilen sollte die letzte gewinnen:"
}
run_test "von mehreren Fehlerzeilen des Dienstes gewinnt die letzte (bei Tracebacks die eigentliche Ursache)" test_last_error_line_wins

# =============================================================================
echo "== Schwaerzen =="

test_redact_shell_assignment() {
  local out
  out="$(printf 'FOO_TOKEN=supersecret\nnormal=keepme\n' | redact_secrets)"
  case "$out" in
    *supersecret*) not_ok "Secret-Zuweisung wurde nicht geschwaerzt: $out"; return ;;
  esac
  case "$out" in
    *keepme*) ok ;;
    *) not_ok "harmlose Zuweisung sollte erhalten bleiben: $out" ;;
  esac
}
run_test "Shell-Zuweisung mit Secret-Namen wird geschwaerzt, harmlose Zuweisung bleibt stehen" test_redact_shell_assignment

test_redact_json_and_pem() {
  local out beg end dash kind
  # Marker werden zur Laufzeit zusammengesetzt, damit kein vollstaendiges
  # Schluessel-Muster im Repo steht (Secret-Scanner schlagen sonst auf dieser
  # Test-Attrappe an). Der "Schluessel" selbst ist bewusst Dummy-Text.
  dash="$(printf '%5s' '' | tr ' ' '-')"
  kind="PRIVATE"
  beg="${dash}BEGIN OPENSSH ${kind} KEY${dash}"
  end="${dash}END OPENSSH ${kind} KEY${dash}"
  out="$(printf '"api_key": "abc123"\n%s\nzzz\n%s\n' "$beg" "$end" | redact_secrets)"
  case "$out" in *abc123* | *zzz*) not_ok "JSON-Feld bzw. PEM-Block nicht geschwaerzt: $out"; return ;; esac
  case "$out" in *REDACTED*) ok ;; *) not_ok "erwartet REDACTED-Platzhalter: $out" ;; esac
}
run_test "JSON-Feld mit Secret-Namen und kompletter PEM-Block werden geschwaerzt" test_redact_json_and_pem

# =============================================================================
echo "== collect_diagnostics: Schema und Felder =="

# Legt die ueblichen Fixtures fuer eine fehlgeschlagene oneshot-Unit an.
fixture_failed_unit() { # <unit> <invocation-id> <journal-text>
  local unit="$1" inv="$2" journal="$3"
  printf '%s %s\n' "$unit" "$inv" > "$WORK/invocations"
  cat > "$WORK/fixtures/props-$unit" <<EOF
Id=$unit
Description=Testfixture $unit
LoadState=loaded
ActiveState=failed
SubState=failed
Type=oneshot
Result=exit-code
ExecMainStatus=1
ExecMainCode=1
NRestarts=0
InvocationID=$inv
FragmentPath=/etc/systemd/system/$unit
ConditionResult=yes
ActiveEnterTimestamp=Wed 2026-12-09 05:00:14 UTC
InactiveEnterTimestamp=Wed 2026-12-09 05:00:15 UTC
StateChangeTimestamp=Wed 2026-12-09 05:00:15 UTC
EOF
  printf '{ path=/usr/local/bin/%s-run ; argv[]=/usr/local/bin/%s-run ; pid=1234 ; status=1 ; start_time=[Wed 2026-12-09 05:00:14 UTC] }\n' "$unit" "$unit" \
    > "$WORK/fixtures/execstart-$unit"
  printf '# /etc/systemd/system/%s\n[Unit]\nDescription=Testfixture\n[Service]\nType=oneshot\nExecStart=/usr/local/bin/%s-run\n' "$unit" "$unit" \
    > "$WORK/fixtures/unitfile-$unit"
  printf '%s\n' "$journal" > "$WORK/fixtures/journal-$inv"
}

test_full_schema() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: cannot open config: no such file or directory"
  run_diagnose foo.service failed
  local missing
  missing="$(jq -r '["schema","state","host","unit","unit_type","active_state","sub_state","invocation_id","failed_since","result","exec_main_status","config_rev","unit_rev","error_norm","status_text","journal_tail","unit_file","truncated"] - (. | keys) | join(",")' "$WORK/pkg.json")"
  local state host unit utype inv result status failed_since
  state="$(pkg_field .state)"; host="$(pkg_field .host)"; unit="$(pkg_field .unit)"
  utype="$(pkg_field .unit_type)"; inv="$(pkg_field .invocation_id)"
  result="$(pkg_field .result)"; status="$(pkg_field '.exec_main_status|tostring')"
  failed_since="$(pkg_field .failed_since)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ -z "$missing" ] || { not_ok "fehlende Felder im Paket: $missing"; return; }
  [ "$state" = "failed" ] || { not_ok "state erwartet 'failed', bekommen '$state'"; return; }
  [ "$host" = "testhost" ] || { not_ok "host erwartet 'testhost' (HOST_LABEL), bekommen '$host'"; return; }
  [ "$unit" = "foo.service" ] || { not_ok "unit erwartet 'foo.service', bekommen '$unit'"; return; }
  [ "$utype" = "oneshot" ] || { not_ok "unit_type erwartet 'oneshot', bekommen '$utype'"; return; }
  [ "$inv" = "INV1" ] || { not_ok "invocation_id erwartet 'INV1', bekommen '$inv'"; return; }
  [ "$result" = "exit-code" ] || { not_ok "result erwartet 'exit-code', bekommen '$result'"; return; }
  [ "$status" = "1" ] || { not_ok "exec_main_status erwartet Zahl 1, bekommen '$status'"; return; }
  [ "$failed_since" = "2026-12-09T05:00:15Z" ] || { not_ok "failed_since erwartet ISO-8601-Z aus InactiveEnterTimestamp, bekommen '$failed_since'"; return; }
  ok
}
run_test "Diagnosepaket enthaelt alle vereinbarten Felder (Abschnitt 3.1) mit den erwarteten Werten" test_full_schema

test_exec_main_status_is_number() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  run_diagnose foo.service failed
  local t
  t="$(jq -r '.exec_main_status | type' "$WORK/pkg.json")"
  cleanup_work_dir
  assert_eq "$t" "number" "exec_main_status sollte eine JSON-Zahl sein (Schema 3.1):"
}
run_test "exec_main_status steht als JSON-Zahl im Paket, nicht als String" test_exec_main_status_is_number

test_config_rev_from_command() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  run_diagnose foo.service failed CONFIG_REV_CMD="printf deadbee"
  local rev
  rev="$(pkg_field .config_rev)"
  cleanup_work_dir
  assert_eq "$rev" "deadbee" "config_rev aus CONFIG_REV_CMD:"
}
run_test "config_rev wird per CONFIG_REV_CMD ermittelt (gleiche Konvention wie host-inventory.sh)" test_config_rev_from_command

test_only_reading_commands() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  run_diagnose foo.service failed
  local bad
  bad="$(grep -E 'systemctl (start|stop|restart|reload|reset-failed|enable|disable|kill|daemon-reload)' "$WORK/calls.log" || true)"
  local rc_local="$RC"
  cleanup_work_dir
  [ "$rc_local" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $rc_local"; return; }
  [ -z "$bad" ] || { not_ok "diagnose.sh darf nur lesende Befehle absetzen, gefunden: $bad"; return; }
  ok
}
run_test "diagnose.sh setzt nur lesende systemctl-/journalctl-Befehle ab" test_only_reading_commands

# =============================================================================
echo "== collect_diagnostics: error_norm =="

test_same_cause_same_error_norm_end_to_end() {
  new_work_dir
  fixture_failed_unit foo.service INV1 \
    "2026-12-09T05:00:15Z foo[1234]: ERROR: cannot reach backend after 30s (request 9f8e7d6c5b4a)"
  run_diagnose foo.service failed
  local a
  a="$(pkg_field .error_norm)"
  cleanup_work_dir

  new_work_dir
  fixture_failed_unit foo.service INV2 \
    "2026-12-14T06:30:01Z foo[98765]: ERROR: cannot reach backend after 7s (request 112233445566)"
  run_diagnose foo.service failed
  local b
  b="$(pkg_field .error_norm)"
  cleanup_work_dir

  [ -n "$a" ] || { not_ok "error_norm sollte gefuellt sein, war leer"; return; }
  [ "$a" = "$b" ] || { not_ok "gleiche Ursache in zwei Laeufen sollte dasselbe error_norm ergeben: '$a' vs '$b'"; return; }
  case "$a" in *"result=exit-code status=1"*) ;; *) not_ok "error_norm sollte Result und Exit-Code nennen: '$a'"; return ;; esac
  ok
}
run_test "gleiche Ursache in zwei Laeufen (andere Zeit/PID/ID) -> gleiches error_norm, inkl. Result+Exit-Code" test_same_cause_same_error_norm_end_to_end

test_different_cause_same_unit_differs() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: ERROR: cannot reach backend after 30s"
  run_diagnose foo.service failed
  local a
  a="$(pkg_field .error_norm)"
  cleanup_work_dir

  new_work_dir
  fixture_failed_unit foo.service INV2 "foo: FATAL: no space left on device while writing dump"
  run_diagnose foo.service failed
  local b
  b="$(pkg_field .error_norm)"
  cleanup_work_dir

  [ -n "$a" ] && [ -n "$b" ] || { not_ok "beide error_norm sollten gefuellt sein: '$a' / '$b'"; return; }
  [ "$a" != "$b" ] || { not_ok "verschiedene Ursachen derselben Unit muessen verschiedene error_norm ergeben: '$a'"; return; }
  ok
}
run_test "verschiedene Ursachen derselben Unit ergeben verschiedenes error_norm (kein falsch zusammengelegter Vorfall)" test_different_cause_same_unit_differs

test_boilerplate_journal_leaves_error_norm_empty() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "$(printf 'Starting foo...\nMain process exited, code=exited, status=1/FAILURE\nFailed with result %s.' "'exit-code'")"
  run_diagnose foo.service failed
  local norm journal
  norm="$(pkg_field .error_norm)"
  journal="$(pkg_field .journal_tail)"
  cleanup_work_dir
  [ -z "$norm" ] || { not_ok "nur systemd-Standardzeilen -> error_norm muss leer bleiben, bekommen '$norm'"; return; }
  case "$journal" in *"Failed with result"*) ok ;; *) not_ok "journal_tail sollte die Zeilen trotzdem enthalten: '$journal'" ;; esac
}
run_test "Journal nur mit systemd-Standardzeilen -> error_norm leer (Empfaenger startet im Zweifel einen Job)" test_boilerplate_journal_leaves_error_norm_empty

test_no_invocation_id_leaves_error_norm_empty() {
  new_work_dir
  cat > "$WORK/fixtures/props-foo.service" <<'EOF'
Id=foo.service
ActiveState=failed
SubState=failed
Type=oneshot
Result=exit-code
ExecMainStatus=1
InvocationID=
EOF
  printf 'foo: error: cannot open config\n' > "$WORK/fixtures/journal-unit-foo.service"
  run_diagnose foo.service failed
  local norm journal
  norm="$(pkg_field .error_norm)"
  journal="$(pkg_field .journal_tail)"
  cleanup_work_dir
  [ -z "$norm" ] || { not_ok "ohne InvocationID laesst sich der letzte Lauf nicht eingrenzen -> error_norm muss leer bleiben, bekommen '$norm'"; return; }
  case "$journal" in *"cannot open config"*) ok ;; *) not_ok "journal_tail sollte den -u-Fallback enthalten: '$journal'" ;; esac
}
run_test "ohne InvocationID bleibt error_norm leer, journal_tail kommt aber aus dem -u-Fallback" test_no_invocation_id_leaves_error_norm_empty

test_error_norm_only_from_last_run() {
  new_work_dir
  fixture_failed_unit foo.service INV2 "foo: error: current cause timeout"
  # Journal eines FRUEHEREN Laufs -- darf error_norm nicht beeinflussen.
  printf 'foo: error: old cause permission denied\n' > "$WORK/fixtures/journal-INV1"
  # Im lauf-uebergreifenden Journal steht die ALTE Ursache ZULETZT -- wer
  # hier (statt ueber die InvocationID) liest, bekommt sie und faellt auf.
  printf 'foo: error: current cause timeout\nfoo: error: old cause permission denied\n' \
    > "$WORK/fixtures/journal-unit-foo.service"
  run_diagnose foo.service failed
  local norm
  norm="$(pkg_field .error_norm)"
  cleanup_work_dir
  case "$norm" in
    *"old cause"*) not_ok "error_norm darf nur aus dem letzten Lauf stammen, enthielt aber die alte Ursache: '$norm'" ;;
    *"current cause"*) ok ;;
    *) not_ok "error_norm sollte die Ursache des letzten Laufs nennen, bekommen '$norm'" ;;
  esac
}
run_test "error_norm stammt nur aus dem letzten Lauf (InvocationID), nicht aus dem lauf-uebergreifenden Journal" test_error_norm_only_from_last_run

# =============================================================================
echo "== Groessen-Grenzen und Schwaerzen VOR dem Kuerzen =="

test_journal_truncated_to_8k_keeping_tail() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "STARTMARKER"
  {
    printf 'STARTMARKER\n'
    padding 9000
    printf '\nfoo: error: boom\nENDMARKER\n'
  } > "$WORK/fixtures/journal-INV1"
  run_diagnose foo.service failed
  local len trunc journal
  len="$(jq -r '.journal_tail | length' "$WORK/pkg.json")"
  trunc="$(pkg_field .truncated)"
  journal="$(pkg_field .journal_tail)"
  cleanup_work_dir

  [ "$len" = "8192" ] || { not_ok "journal_tail sollte auf genau 8192 Bytes gekuerzt sein, bekommen $len"; return; }
  [ "$trunc" = "true" ] || { not_ok "truncated sollte true sein, bekommen '$trunc'"; return; }
  case "$journal" in *STARTMARKER*) not_ok "beim Kuerzen soll der ANFANG wegfallen, STARTMARKER war noch da"; return ;; esac
  case "$journal" in *ENDMARKER*) ok ;; *) not_ok "das ENDE des Journals muss erhalten bleiben, ENDMARKER fehlt" ;; esac
}
run_test "Journal > 8 KiB wird auf 8192 Bytes gekuerzt (Ende behalten) und truncated=true gesetzt" test_journal_truncated_to_8k_keeping_tail

test_unit_file_truncated_to_4k() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  {
    printf '# /etc/systemd/system/foo.service\n[Service]\n# '
    padding 5000
    printf '\nExecStart=/usr/local/bin/foo-run\n'
  } > "$WORK/fixtures/unitfile-foo.service"
  run_diagnose foo.service failed
  local len trunc
  len="$(jq -r '.unit_file | length' "$WORK/pkg.json")"
  trunc="$(pkg_field .truncated)"
  cleanup_work_dir
  [ "$len" = "4096" ] || { not_ok "unit_file sollte auf genau 4096 Bytes gekuerzt sein, bekommen $len"; return; }
  assert_eq "$trunc" "true" "truncated-Flag bei gekuerzter Unit-Datei:"
}
run_test "Unit-Datei > 4 KiB wird auf 4096 Bytes gekuerzt und setzt truncated=true" test_unit_file_truncated_to_4k

test_not_truncated_flag_false() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  run_diagnose foo.service failed
  local trunc
  trunc="$(pkg_field .truncated)"
  cleanup_work_dir
  assert_eq "$trunc" "false" "truncated bei kleinem Paket:"
}
run_test "kleines Paket setzt truncated=false" test_not_truncated_flag_false

test_redaction_happens_before_truncation() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "x"
  # Die Secret-Zuweisung liegt so, dass der 8-KiB-Schnitt MITTEN in ihren
  # Wert fiele: nach ihr folgen genau 8000 Bytes Fuelltext. Wird erst
  # gekuerzt und dann geschwaerzt, taucht das Wert-Ende (SSSS...) im
  # journal_tail auf -- genau das soll nicht passieren.
  {
    padding 4000
    printf '\nfoo: MY_API_TOKEN='
    head -c 400 /dev/zero | tr '\0' 'S'
    printf '\n'
    padding 7998
    printf '\n'
  } > "$WORK/fixtures/journal-INV1"
  run_diagnose foo.service failed
  local journal len
  journal="$(pkg_field .journal_tail)"
  len="$(jq -r '.journal_tail | length' "$WORK/pkg.json")"
  cleanup_work_dir

  [ "$len" = "8192" ] || { not_ok "Vorbedingung: journal_tail sollte gekuerzt sein, bekommen $len"; return; }
  case "$journal" in
    *SSSSSSSSSSSSSSSSSSSS*)
      not_ok "Secret-Bruchstueck im journal_tail -- es wurde offenbar vor dem Schwaerzen gekuerzt"
      ;;
    *REDACTED*) ok ;;
    *) not_ok "erwartet: geschwaerzte Zeile im journal_tail (Schwaerzen vor Kuerzen), bekommen: ${journal:0:120}..." ;;
  esac
}
run_test "Schwaerzen passiert VOR dem Kuerzen -- kein Secret-Bruchstueck an der Schnittkante" test_redaction_happens_before_truncation

# =============================================================================
echo "== state=ok (erholte Unit) =="

test_state_ok_is_slim() {
  new_work_dir
  printf 'foo.service INV9\n' > "$WORK/invocations"
  cat > "$WORK/fixtures/props-foo.service" <<'EOF'
Id=foo.service
ActiveState=active
SubState=exited
Type=oneshot
Result=success
ExecMainStatus=0
InvocationID=INV9
EOF
  printf '# /etc/systemd/system/foo.service\n[Service]\nExecStart=/usr/local/bin/foo-run\n' \
    > "$WORK/fixtures/unitfile-foo.service"
  printf 'foo: error: boom\n' > "$WORK/fixtures/journal-INV9"
  run_diagnose foo.service ok
  local state journal unitfile norm active rev
  state="$(pkg_field .state)"; journal="$(pkg_field .journal_tail)"
  unitfile="$(pkg_field .unit_file)"; norm="$(pkg_field .error_norm)"
  active="$(pkg_field .active_state)"; rev="$(pkg_field .unit_rev)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$state" = "ok" ] || { not_ok "state erwartet 'ok', bekommen '$state'"; return; }
  [ "$active" = "active" ] || { not_ok "active_state erwartet 'active', bekommen '$active'"; return; }
  [ -z "$journal" ] || { not_ok "state=ok braucht kein Journal, bekommen '${journal:0:60}'"; return; }
  [ -z "$unitfile" ] || { not_ok "state=ok braucht keine Unit-Datei, bekommen '${unitfile:0:60}'"; return; }
  [ -z "$norm" ] || { not_ok "state=ok sollte kein error_norm haben, bekommen '$norm'"; return; }
  [ -n "$rev" ] || { not_ok "unit_rev sollte auch bei state=ok gesetzt sein (fuer 'wurde am Dienst etwas geaendert?')"; return; }
  ok
}
run_test "state=ok liefert ein schlankes Paket (kein Journal/Unit-Datei/error_norm), aber Zustand und unit_rev" test_state_ok_is_slim

# =============================================================================
echo "== unit_rev =="

# Fuehrt nur unit_rev() mit den Stubs des aktuellen WORK-Verzeichnisses aus.
run_unit_rev() { # <unit>
  STUB_CALL_LOG="$WORK/calls.log" \
  STUB_FIXTURE_DIR="$WORK/fixtures" \
  STUB_INVOCATIONS_FILE="$WORK/invocations" \
  PATH="$WORK/bin:$PATH" \
    bash -c '. "$1"; unit_rev "$2"' _ "$LIB" "$1"
}

test_unit_rev_stable_and_changes_with_unit_file() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  local a b c
  a="$(run_unit_rev foo.service)"
  b="$(run_unit_rev foo.service)"
  printf '# /etc/systemd/system/foo.service\n[Service]\nType=oneshot\nExecStart=/usr/local/bin/foo-run --neu\n' \
    > "$WORK/fixtures/unitfile-foo.service"
  c="$(run_unit_rev foo.service)"
  cleanup_work_dir

  [ -n "$a" ] || { not_ok "unit_rev sollte einen Hash liefern, war leer"; return; }
  [ "${#a}" -eq 12 ] || { not_ok "unit_rev sollte 12 Zeichen lang sein, bekommen '${#a}' ('$a')"; return; }
  [ "$a" = "$b" ] || { not_ok "unit_rev sollte bei unveraenderter Definition stabil sein: '$a' vs '$b'"; return; }
  [ "$a" != "$c" ] || { not_ok "geaenderte Unit-Datei muss unit_rev aendern, blieb aber '$a'"; return; }
  ok
}
run_test "unit_rev ist bei unveraenderter Unit-Definition stabil und aendert sich mit der Unit-Datei" test_unit_rev_stable_and_changes_with_unit_file

test_unit_rev_follows_execstart_script_content() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  # Flatcar-Fall: das Skript bleibt am selben Pfad liegen, nur sein INHALT
  # aendert sich -- "systemctl cat" allein saehe das nicht.
  local script="$WORK/foo-run"
  printf '#!/usr/bin/env bash\necho alt\n' > "$script"
  printf '{ path=%s ; argv[]=%s ; pid=1234 ; status=1 }\n' "$script" "$script" \
    > "$WORK/fixtures/execstart-foo.service"
  local a b
  a="$(run_unit_rev foo.service)"
  printf '#!/usr/bin/env bash\necho neu\n' > "$script"
  b="$(run_unit_rev foo.service)"
  cleanup_work_dir

  [ -n "$a" ] || { not_ok "unit_rev sollte einen Hash liefern, war leer"; return; }
  [ "$a" != "$b" ] || { not_ok "geaenderter INHALT des ExecStart-Skripts muss unit_rev aendern (Flatcar: gleicher Pfad), blieb aber '$a'"; return; }
  ok
}
run_test "unit_rev beruecksichtigt den INHALT des ExecStart-Skripts (gleicher Pfad, geaendertes Skript)" test_unit_rev_follows_execstart_script_content

test_unit_rev_ignores_runtime_fields() {
  new_work_dir
  fixture_failed_unit foo.service INV1 "foo: error: boom"
  local a b
  a="$(run_unit_rev foo.service)"
  # Gleiche Definition, aber neuer Lauf: pid/status/start_time wechseln.
  printf '{ path=/usr/local/bin/foo.service-run ; argv[]=/usr/local/bin/foo.service-run ; pid=99999 ; status=137 ; start_time=[Thu 2026-12-11 06:30:00 UTC] }\n' \
    > "$WORK/fixtures/execstart-foo.service"
  b="$(run_unit_rev foo.service)"
  cleanup_work_dir
  assert_eq "$b" "$a" "unit_rev darf sich durch wechselnde Laufzeitfelder (pid/status/start_time) NICHT aendern:"
}
run_test "unit_rev ignoriert Laufzeitfelder der ExecStart-Eigenschaft (pid/status/start_time)" test_unit_rev_ignores_runtime_fields

test_unit_rev_empty_without_definition() {
  new_work_dir
  local out rc_local
  out="$(run_unit_rev nicht-vorhanden.service)"
  rc_local=$?
  cleanup_work_dir
  [ "$rc_local" -ne 0 ] || { not_ok "unit_rev sollte ohne lesbare Definition != 0 zurueckgeben"; return; }
  assert_eq "$out" "" "unit_rev ohne lesbare Unit-Definition:"
}
run_test "unit_rev bleibt leer, wenn sich die Unit-Definition nicht lesen laesst" test_unit_rev_empty_without_definition

# =============================================================================
echo
echo "== Ergebnis: $PASS ok, $FAIL failed =="
[ "$FAIL" -eq 0 ]
