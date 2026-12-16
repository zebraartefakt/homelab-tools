#!/usr/bin/env bash
# =============================================================================
# tests/run-failed-units-watcher-tests.sh -- Bash-Test-Runner fuer
# watchers/failed-units-watcher.sh, ohne Netz/Docker-Abhaengigkeit: "systemctl"
# und "curl" werden je Testfall durch kleine, selbst geschriebene Stub-
# Skripte in einem frischen Bin-Verzeichnis ersetzt (vorn im PATH), die
# InvocationID/failed-Liste sowie den ntfy-Push unter Kontrolle des jeweiligen
# Testfalls simulieren. Kein Zugriff auf einen echten systemd/ntfy-Server
# noetig. Alle Scratch-Dateien landen unter tests/.tmp-fuw-*/ (nicht /tmp),
# siehe CLAUDE.md "Nie nach /tmp ... schreiben".
# =============================================================================
set -uo pipefail

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$TESTS_DIR/.." && pwd)"
SCRIPT="$REPO_DIR/watchers/failed-units-watcher.sh"

# Das Diagnosepaket (watchers/lib/diagnose.sh) baut sein JSON per jq -- hier
# wird der echte Pfad gegangen, nicht gestubbt, damit der Hook-Vertrag
# ("Paket auf stdin") End-zu-Ende geprueft wird. Fuer diagnose.sh selbst gibt
# es den eigenen Runner tests/run-diagnose-tests.sh.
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

# Baut ein frisches Arbeitsverzeichnis mit:
#   $WORK/state/           -- STATE_DIR
#   $WORK/bin/              -- vorn im PATH, enthaelt systemctl-/curl-Stubs
#   $WORK/ntfy-password     -- NTFY_PASSWORD_FILE (Test-Platzhalterwert, kein
#                               echtes Secret)
#   $WORK/failed-units      -- von "systemctl --failed" zurueckgegebene Units
#   $WORK/invocations        -- "<unit> <InvocationID>"-Zuordnung fuer den
#                               "systemctl show"-Stub
#   $WORK/curl.count/.body   -- vom curl-Stub geschriebene Aufruf-Spuren
# setzt WORK als globale Variable fuer den jeweiligen Testfall.
new_work_dir() {
  WORK="$TESTS_DIR/.tmp-fuw-$$-$RANDOM"
  rm -rf "$WORK"
  mkdir -p "$WORK/state" "$WORK/bin"
  printf 'test-ntfy-password\n' > "$WORK/ntfy-password"
  : > "$WORK/failed-units"
  : > "$WORK/invocations"

  mkdir -p "$WORK/fixtures"

  cat > "$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
cmd="${1:-}"
shift || true
case "$cmd" in
  --failed)
    cat "$FAILED_UNITS_FILE"
    ;;
  show)
    # Zwei Aufrufformen: der Watcher fragt nur "-p InvocationID --value",
    # watchers/lib/diagnose.sh dagegen einen ganzen Eigenschaftsblock bzw.
    # "-p ExecStart... --value". Antworten kommen aus $FIXTURE_DIR, fehlende
    # Fixture = leere Antwort (so verhaelt sich systemd bei unbekannten
    # Eigenschaften auch).
    unit="${1:-}"
    shift || true
    rest="$*"
    case "$rest" in
      *--value*)
        case "$rest" in
          *InvocationID*) awk -v u="$unit" '$1==u{print $2}' "$INVOCATIONS_FILE" ;;
          *ExecStart*) cat "$FIXTURE_DIR/execstart-$unit" 2>/dev/null ;;
        esac
        ;;
      *)
        cat "$FIXTURE_DIR/props-$unit" 2>/dev/null
        ;;
    esac
    ;;
  cat)
    cat "$FIXTURE_DIR/unitfile-${1:-}" 2>/dev/null
    ;;
  *)
    exit 1
    ;;
esac
exit 0
EOF
  chmod +x "$WORK/bin/systemctl"

  # journalctl-Stub: liefert das Journal des jeweiligen Laufs
  # (_SYSTEMD_INVOCATION_ID=) bzw. der Unit (-u) aus $FIXTURE_DIR. Muss es
  # geben, damit die Tests nie das echte journalctl eines Entwicklerhosts
  # befragen.
  cat > "$WORK/bin/journalctl" <<'EOF'
#!/usr/bin/env bash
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
  cat "$FIXTURE_DIR/journal-$inv" 2>/dev/null
elif [ -n "$unit" ]; then
  cat "$FIXTURE_DIR/journal-unit-$unit" 2>/dev/null
fi
exit 0
EOF
  chmod +x "$WORK/bin/journalctl"

  cat > "$WORK/bin/curl" <<'EOF'
#!/usr/bin/env bash
prev=""
for a in "$@"; do
  if [ "$prev" = "-d" ]; then printf '%s' "$a" > "$CURL_BODY_FILE"; fi
  prev="$a"
done
echo x >> "$CURL_COUNT_FILE"
if [ -f "${CURL_FAIL_FLAG:-/nonexistent}" ]; then exit 1; fi
exit 0
EOF
  chmod +x "$WORK/bin/curl"
}

cleanup_work_dir() { rm -rf "$WORK"; }

# Fuehrt das Skript mit den fuer alle Tests gemeinsamen Env-Variablen aus
# (STATE_DIR/NTFY_*/FAILED_UNITS_FILE/INVOCATIONS_FILE/CURL_*), plus was der
# Aufrufer zusaetzlich per "$@" an NAME=wert-Paaren mitgibt (z.B.
# REMIND_AFTER_SECONDS, ALERT_HOOK_CMD). Schreibt stdout+stderr nach
# "$WORK/run.log" und setzt RC.
#
# WATCHER_BASH_FLAG="-e" laesst denselben Lauf unter "set -e" laufen -- genau
# so startet das Skript im Nix-Paket, denn writeShellApplication stellt
# "set -o errexit -o nounset -o pipefail" voran. Ein Codepfad, der nur unter
# errexit abbricht (klassisch: eine Zuweisung aus einem Befehl, der
# erwartbar != 0 liefert), waere auf G12 kaputt und in den normalen Tests
# unsichtbar.
WATCHER_BASH_FLAG=""

run_watcher() {
  FAILED_UNITS_FILE="$WORK/failed-units" \
  INVOCATIONS_FILE="$WORK/invocations" \
  FIXTURE_DIR="$WORK/fixtures" \
  CURL_COUNT_FILE="$WORK/curl.count" \
  CURL_BODY_FILE="$WORK/curl.body" \
  CURL_FAIL_FLAG="$WORK/curl.fail-flag" \
  STATE_DIR="$WORK/state" \
  NTFY_URL="http://ntfy.invalid:8880" \
  NTFY_PASSWORD_FILE="$WORK/ntfy-password" \
  HOST_LABEL="testhost" \
  PATH="$WORK/bin:$PATH" \
  env "$@" bash ${WATCHER_BASH_FLAG:+"$WATCHER_BASH_FLAG"} "$SCRIPT" >"$WORK/run.log" 2>&1
  RC=$?
}

curl_call_count() {
  if [ -f "$WORK/curl.count" ]; then wc -l < "$WORK/curl.count" | tr -d ' '; else echo 0; fi
}

# =============================================================================
echo "== Zwei-Laeufe-Bestaetigung =="

test_first_sighting_goes_pending_no_notify() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"

  run_watcher
  local count pending state
  count="$(curl_call_count)"
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 0 ] || { not_ok "ntfy sollte beim ersten Antreffen NICHT aufgerufen werden, wurde aber ${count}x aufgerufen"; return; }
  [ "$pending" = "foo.service INV1" ] || { not_ok "pending-failed.txt erwartet 'foo.service INV1', bekommen '$pending'"; return; }
  [ -z "$state" ] || { not_ok "last-known-failed.txt sollte beim ersten Antreffen leer bleiben, bekommen '$state'"; return; }
  ok
}
run_test "neu auftauchende Unit wird NICHT sofort gemeldet, sondern nur als pending vermerkt" test_first_sighting_goes_pending_no_notify

test_second_sighting_same_invocation_confirms() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"

  run_watcher
  local count body state pending
  count="$(curl_call_count)"
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte beim zweiten Lauf (gleiche InvocationID, weiterhin pending) genau 1x aufgerufen werden, bekommen $count"; return; }
  case "$body" in *foo.service*) ;; *) not_ok "ntfy-Nachricht sollte 'foo.service' enthalten: $body"; return ;; esac
  case "$state" in "foo.service INV1 "*) ;; *) not_ok "last-known-failed.txt erwartet 'foo.service INV1 <epoch>', bekommen '$state'"; return ;; esac
  [ -z "$pending" ] || { not_ok "pending-failed.txt sollte nach Bestaetigung leer sein, bekommen '$pending'"; return; }
  ok
}
run_test "im naechsten Lauf weiterhin failende (gleiche InvocationID) pending-Unit wird jetzt bestaetigt gemeldet" test_second_sighting_same_invocation_confirms

test_recovered_pending_unit_drops_out() {
  new_work_dir
  : > "$WORK/failed-units"
  : > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"

  run_watcher
  local count pending
  count="$(curl_call_count)"
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 0 ] || { not_ok "erholte Unit darf keine ntfy-Meldung ausloesen"; return; }
  [ -z "$pending" ] || { not_ok "erholte Unit sollte aus pending-failed.txt herausfallen, bekommen '$pending'"; return; }
  ok
}
run_test "Unit, die sich vor der Bestaetigung erholt, faellt aus pending-failed.txt heraus" test_recovered_pending_unit_drops_out

test_new_invocation_on_confirmed_unit_requires_reconfirmation() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV2\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  : > "$WORK/state/pending-failed.txt"
  printf 'foo.service INV1 1000\n' > "$WORK/state/last-known-failed.txt"

  run_watcher
  local count pending state
  count="$(curl_call_count)"
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 0 ] || { not_ok "eine mit neuer InvocationID erneut fehlgeschlagene Unit darf nicht sofort erneut gemeldet werden"; return; }
  [ "$pending" = "foo.service INV2" ] || { not_ok "sollte mit der neuen InvocationID wieder in pending-failed.txt landen, bekommen '$pending'"; return; }
  [ -z "$state" ] || { not_ok "last-known-failed.txt sollte die Unit verlieren, solange die neue InvocationID unbestaetigt ist, bekommen '$state'"; return; }
  ok
}
run_test "bereits bestaetigte Unit, die mit NEUER InvocationID erneut fehlschlaegt, braucht erneut zwei Laeufe" test_new_invocation_on_confirmed_unit_requires_reconfirmation

# =============================================================================
echo "== 24h-Reminder (bzw. konfigurierbares REMIND_AFTER_SECONDS) =="

test_reminder_not_due_yet() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  : > "$WORK/state/pending-failed.txt"
  printf 'foo.service INV1 %s\n' "$(date +%s)" > "$WORK/state/last-known-failed.txt"

  run_watcher REMIND_AFTER_SECONDS=999999
  local count state
  count="$(curl_call_count)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 0 ] || { not_ok "Reminder sollte vor Ablauf von REMIND_AFTER_SECONDS NICHT erneut melden"; return; }
  case "$state" in "foo.service INV1 "*) ;; *) not_ok "State sollte unveraendert 'foo.service INV1 <epoch>' bleiben, bekommen '$state'"; return ;; esac
  ok
}
run_test "noch nicht faellige Reminder-Frist loest keine erneute ntfy-Meldung aus" test_reminder_not_due_yet

test_reminder_due_renotifies() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  : > "$WORK/state/pending-failed.txt"
  printf 'foo.service INV1 1\n' > "$WORK/state/last-known-failed.txt"

  run_watcher REMIND_AFTER_SECONDS=0
  local count state
  count="$(curl_call_count)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 1 ] || { not_ok "faellige Reminder-Frist sollte genau 1 erneute ntfy-Meldung ausloesen, bekommen $count"; return; }
  case "$state" in "foo.service INV1 1") not_ok "notified-Zeitstempel sollte aktualisiert worden sein, blieb aber '1'"; return ;; esac
  ok
}
run_test "faellige Reminder-Frist (unveraenderte InvocationID, durchgehend failed) loest erneute ntfy-Meldung aus" test_reminder_due_renotifies

# =============================================================================
echo "== ntfy-Push-Fehlschlag: State bleibt unangetastet =="

test_ntfy_failure_keeps_state_untouched() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"
  : > "$WORK/curl.fail-flag"

  run_watcher
  local pending state
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -ne 0 ] || { not_ok "Skript sollte bei fehlgeschlagenem ntfy-Push mit != 0 abbrechen"; return; }
  [ "$pending" = "foo.service INV1" ] || { not_ok "pending-failed.txt sollte beim fehlgeschlagenen Push UNVERAENDERT bleiben, bekommen '$pending'"; return; }
  [ -z "$state" ] || { not_ok "last-known-failed.txt sollte beim fehlgeschlagenen Push leer bleiben, bekommen '$state'"; return; }
  ok
}
run_test "fehlgeschlagener ntfy-Push laesst State-Dateien unangetastet und bricht mit Exitcode != 0 ab (Retry naechster Lauf)" test_ntfy_failure_keeps_state_untouched

# =============================================================================
echo "== Optionaler Alert-Hook =="

test_no_hook_omits_section() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"

  run_watcher
  local body
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  cleanup_work_dir

  case "$body" in
    *"Alert-Hook-Ergebnis"*) not_ok "ohne ALERT_HOOK_CMD sollte die Nachricht keinen Alert-Hook-Abschnitt enthalten: $body"; return ;;
  esac
  ok
}
run_test "ohne konfigurierten Alert-Hook entfaellt der Alert-Hook-Abschnitt in der ntfy-Nachricht" test_no_hook_omits_section

test_hook_success_included_in_message() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"
  cat > "$WORK/bin/my-hook" <<'EOF'
#!/usr/bin/env bash
echo "Triage-Job 42 gestartet fuer $1"
EOF
  chmod +x "$WORK/bin/my-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/my-hook"
  local body count
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte trotz Hook genau 1x aufgerufen werden, bekommen $count"; return; }
  case "$body" in *"Alert-Hook-Ergebnis"*"Triage-Job 42 gestartet fuer foo.service"*) ;; *) not_ok "ntfy-Nachricht sollte die Hook-Ausgabe enthalten: $body"; return ;; esac
  ok
}
run_test "konfigurierter Alert-Hook: stdout landet als Notiz in der ntfy-Nachricht" test_hook_success_included_in_message

test_hook_failure_does_not_block_ntfy() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'foo.service INV1\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"
  cat > "$WORK/bin/my-failing-hook" <<'EOF'
#!/usr/bin/env bash
echo "boom" >&2
exit 3
EOF
  chmod +x "$WORK/bin/my-failing-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/my-failing-hook"
  local body count rc_local state
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "ein fehlschlagender Hook darf die ntfy-Meldung/den Gesamtlauf nicht blockieren, bekommen RC=$rc_local"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte trotz fehlschlagendem Hook genau 1x aufgerufen werden, bekommen $count"; return; }
  case "$body" in *"Hook fehlgeschlagen"*"boom"*) ;; *) not_ok "ntfy-Nachricht sollte den Hook-Fehlschlag inkl. Ausgabe nennen: $body"; return ;; esac
  case "$state" in "foo.service INV1 "*) ;; *) not_ok "State sollte trotz Hook-Fehlschlag aktualisiert werden, bekommen '$state'"; return ;; esac
  ok
}
run_test "fehlschlagender Alert-Hook verhindert die ntfy-Meldung NICHT, Fehlschlag landet nur als Notiz" test_hook_failure_does_not_block_ntfy

# =============================================================================
echo "== Hook-Vertrag: Diagnosepaket auf stdin =="

# Bringt <unit> in den Zustand "im letzten Lauf pending, jetzt bestaetigt" --
# der naechste run_watcher meldet sie also.
setup_confirmable_unit() { # <unit> <invocation-id>
  printf '%s\n' "$1" > "$WORK/failed-units"
  printf '%s %s\n' "$1" "$2" > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf '%s %s\n' "$1" "$2" > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"
  cat > "$WORK/fixtures/props-$1" <<EOF
Id=$1
ActiveState=failed
SubState=failed
Type=oneshot
Result=exit-code
ExecMainStatus=1
InvocationID=$2
InactiveEnterTimestamp=Wed 2026-12-09 05:00:15 UTC
EOF
  printf '# /etc/systemd/system/%s\n[Service]\nExecStart=/usr/local/bin/run\n' "$1" \
    > "$WORK/fixtures/unitfile-$1"
  printf '%s: error: cannot open config: no such file or directory\n' "$1" \
    > "$WORK/fixtures/journal-$2"
}

# Hook, der $1 und stdin protokolliert -- und festhaelt, ob stdin eine PIPE
# oder eine DATEI ist (siehe Skript-Kopfkommentar "HOOK-VERTRAG", Punkt 1).
write_recording_hook() { # <pfad>
  cat > "$1" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$HOOK_ARG_FILE"
if [ -p /dev/stdin ]; then
  printf 'pipe\n' >> "$HOOK_STDIN_KIND_FILE"
else
  printf 'file\n' >> "$HOOK_STDIN_KIND_FILE"
fi
cat > "$HOOK_STDIN_FILE"
echo "Triage-Job gestartet"
EOF
  chmod +x "$1"
}

test_hook_receives_package_on_stdin() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local arg kind unit state host norm count
  arg="$(cat "$WORK/hook.arg" 2>/dev/null)"
  kind="$(cat "$WORK/hook.stdin-kind" 2>/dev/null)"
  unit="$(jq -r '.unit' "$WORK/hook.stdin" 2>/dev/null)"
  state="$(jq -r '.state' "$WORK/hook.stdin" 2>/dev/null)"
  host="$(jq -r '.host' "$WORK/hook.stdin" 2>/dev/null)"
  norm="$(jq -r '.error_norm' "$WORK/hook.stdin" 2>/dev/null)"
  count="$(curl_call_count)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$arg" = "foo.service" ] || { not_ok "\$1 muss weiterhin die Unit sein, bekommen '$arg'"; return; }
  [ "$kind" = "file" ] || { not_ok "stdin muss eine DATEI sein (keine Pipe -> kein SIGPIPE/Blockieren fuer Hooks, die stdin nicht lesen), bekommen '$kind'"; return; }
  [ "$unit" = "foo.service" ] || { not_ok "Paket auf stdin sollte .unit=foo.service haben, bekommen '$unit'"; return; }
  [ "$state" = "failed" ] || { not_ok "Paket auf stdin sollte .state=failed haben, bekommen '$state'"; return; }
  [ "$host" = "testhost" ] || { not_ok "Paket auf stdin sollte .host=testhost (HOST_LABEL) haben, bekommen '$host'"; return; }
  case "$norm" in *"cannot open config"*) ;; *) not_ok ".error_norm sollte die Dienst-Fehlerzeile enthalten, bekommen '$norm'"; return ;; esac
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte genau 1x aufgerufen werden, bekommen $count"; return; }
  ok
}
run_test "Alert-Hook bekommt das Diagnosepaket auf stdin (als Datei, nicht als Pipe), \$1 bleibt die Unit" test_hook_receives_package_on_stdin

test_hook_ignoring_stdin_neither_hangs_nor_fails() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  # Grosses Paket (Journal ueber der 8-KiB-Grenze), damit ein Hook, der
  # stdin nicht liest, bei einer Pipe-Loesung garantiert aufgefallen waere.
  {
    printf 'foo: error: cannot open config\n'
    head -c 12000 /dev/zero | tr '\0' 'x'
    printf '\n'
  } > "$WORK/fixtures/journal-INV1"
  cat > "$WORK/bin/ignores-stdin-hook" <<'EOF'
#!/usr/bin/env bash
echo "ignoriere stdin bewusst"
exit 0
EOF
  chmod +x "$WORK/bin/ignores-stdin-hook"

  local start end
  start="$(date +%s)"
  run_watcher ALERT_HOOK_CMD="$WORK/bin/ignores-stdin-hook" ALERT_HOOK_TIMEOUT_SECONDS=20
  end="$(date +%s)"
  local body count rc_local
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "ein Hook, der stdin nicht liest, darf nicht scheitern, bekommen RC=$rc_local"; return; }
  [ $((end - start)) -lt 10 ] || { not_ok "Lauf haette nicht blockieren duerfen, dauerte $((end - start))s"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte genau 1x aufgerufen werden, bekommen $count"; return; }
  case "$body" in *"ignoriere stdin bewusst"*) ;; *) not_ok "Hook-Ausgabe sollte in der Nachricht stehen: $body"; return ;; esac
  case "$body" in *"Hook fehlgeschlagen"*) not_ok "ein Hook, der stdin ignoriert, darf nicht als fehlgeschlagen gelten (SIGPIPE): $body"; return ;; esac
  ok
}
run_test "Hook, der stdin gar nicht liest, haengt nicht und scheitert nicht (auch bei grossem Paket)" test_hook_ignoring_stdin_neither_hangs_nor_fails

test_hanging_hook_is_cut_off() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  cat > "$WORK/bin/hanging-hook" <<'EOF'
#!/usr/bin/env bash
echo "beginne Arbeit"
sleep 60
echo "fertig"
EOF
  chmod +x "$WORK/bin/hanging-hook"

  local start end
  start="$(date +%s)"
  run_watcher ALERT_HOOK_CMD="$WORK/bin/hanging-hook" ALERT_HOOK_TIMEOUT_SECONDS=1
  end="$(date +%s)"
  local body count rc_local state
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "ein haengender Hook darf den Lauf nicht scheitern lassen, bekommen RC=$rc_local"; return; }
  [ $((end - start)) -lt 30 ] || { not_ok "der Hook haette nach ~1s abgebrochen werden muessen, der Lauf dauerte $((end - start))s"; return; }
  [ "$count" -eq 1 ] || { not_ok "die ntfy-Meldung darf nie vom Hook abhaengen, erwartet 1 Push, bekommen $count"; return; }
  case "$body" in *"Zeitlimit"*) ;; *) not_ok "Nachricht sollte das Hook-Zeitlimit als Notiz nennen: $body"; return ;; esac
  case "$state" in "foo.service INV1 "*) ;; *) not_ok "State sollte trotz Hook-Abbruch aktualisiert werden, bekommen '$state'"; return ;; esac
  ok
}
run_test "haengender Hook wird nach ALERT_HOOK_TIMEOUT_SECONDS abgebrochen, ntfy-Meldung geht trotzdem raus" test_hanging_hook_is_cut_off

test_chatty_hook_output_is_capped() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  # Hook, der die Nachricht aufblaehen wuerde: viel Text in kurzer Zeit --
  # das Zeitlimit greift hier gerade NICHT (der Hook ist sofort fertig),
  # nur die Byte-Grenze kann das noch abfangen.
  cat > "$WORK/bin/chatty-hook" <<'HOOKEOF'
#!/usr/bin/env bash
echo "Job gestartet: 1234"
head -c 50000 /dev/zero | tr '\0' 'y'
echo
HOOKEOF
  chmod +x "$WORK/bin/chatty-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/chatty-hook" ALERT_HOOK_NOTE_MAX_BYTES=500
  local body count rc_local size
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  size="$(wc -c < "$WORK/curl.body" 2>/dev/null | tr -d ' ')"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "gespraechiger Hook darf den Lauf nicht scheitern lassen, bekommen RC=$rc_local"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte genau 1x aufgerufen werden, bekommen $count"; return; }
  [ "$size" -lt 5000 ] || { not_ok "Nachricht sollte durch die Byte-Grenze klein bleiben, bekommen $size Bytes"; return; }
  case "$body" in *"Job gestartet: 1234"*) ;; *) not_ok "der ANFANG der Hook-Ausgabe (die eigentliche Antwort) muss erhalten bleiben: $body"; return ;; esac
  case "$body" in *"gekuerzt"*) ;; *) not_ok "Nachricht sollte das Kuerzen der Hook-Ausgabe vermerken: $body"; return ;; esac
  ok
}
run_test "gespraechiger Hook wird auf ALERT_HOOK_NOTE_MAX_BYTES gekuerzt (Anfang bleibt, Hinweis angehaengt)" test_chatty_hook_output_is_capped

test_non_numeric_limit_falls_back_to_default() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  # Gespraechiger Hook + unsinniger Grenzwert, wie er per extraEnv/von Hand
  # passieren kann. Ohne Pruefung der Option schlaegt der Byte-Vergleich
  # stillschweigend fehl ("integer expression expected" in einer
  # if-Bedingung, die errexit ignoriert) -- das Kuerzen fiele also
  # unbemerkt AUS. Erwartet wird stattdessen der Default von 2000 Bytes.
  cat > "$WORK/bin/chatty-hook" <<'HOOKEOF'
#!/usr/bin/env bash
echo "Job gestartet: 1234"
head -c 50000 /dev/zero | tr '\0' 'y'
echo
HOOKEOF
  chmod +x "$WORK/bin/chatty-hook"

  WATCHER_BASH_FLAG="-e"
  run_watcher ALERT_HOOK_CMD="$WORK/bin/chatty-hook" \
    ALERT_HOOK_NOTE_MAX_BYTES=zweitausend
  WATCHER_BASH_FLAG=""
  local count rc_local size log
  count="$(curl_call_count)"
  rc_local="$RC"
  size="$(wc -c < "$WORK/curl.body" 2>/dev/null | tr -d ' ')"
  log="$(cat "$WORK/run.log" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "nicht-numerischer Wert darf den Lauf nicht scheitern lassen, bekommen RC=$rc_local"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte trotzdem genau 1x aufgerufen werden, bekommen $count"; return; }
  [ "$size" -lt 5000 ] || { not_ok "Default-Grenze haette greifen muessen, Nachricht ist $size Bytes gross"; return; }
  case "$log" in *"ist keine Zahl"*) ;; *) not_ok "der falsche Wert sollte im Journal vermerkt werden: $log"; return ;; esac
  ok
}
run_test "nicht-numerischer Wert einer Zahlenoption faellt sichtbar auf den Default zurueck (Kuerzen greift weiter)" test_non_numeric_limit_falls_back_to_default

test_missing_diagnose_lib_is_only_a_note() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    DIAGNOSE_LIB="$WORK/gibt-es-nicht/diagnose.sh" \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local body count rc_local arg stdin_size
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  arg="$(cat "$WORK/hook.arg" 2>/dev/null)"
  stdin_size="$(wc -c < "$WORK/hook.stdin" 2>/dev/null | tr -d ' ')"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "fehlendes diagnose.sh darf den Lauf nicht scheitern lassen, bekommen RC=$rc_local"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte trotzdem genau 1x aufgerufen werden, bekommen $count"; return; }
  [ "$arg" = "foo.service" ] || { not_ok "der Hook sollte weiterhin mit der Unit als \$1 aufgerufen werden, bekommen '$arg'"; return; }
  [ "$stdin_size" = "0" ] || { not_ok "ohne Paket sollte der Hook leeres stdin bekommen, bekommen $stdin_size Bytes"; return; }
  case "$body" in *"ohne Diagnosepaket"*) ok ;; *) not_ok "Nachricht sollte das fehlende Diagnosepaket als Notiz nennen: $body" ;; esac
}
run_test "nicht lesbares diagnose.sh wird zur Notizzeile -- Hook laeuft mit leerem stdin, ntfy-Meldung geht raus" test_missing_diagnose_lib_is_only_a_note

# =============================================================================
echo "== Hook-Vertrag: erholte Units (ALERT_HOOK_RECOVERY) =="

# Zustand "foo.service war gemeldet, ist jetzt nicht mehr failed".
setup_recovered_unit() { # <unit> <invocation-id>
  : > "$WORK/failed-units"
  printf '%s %s\n' "$1" "$2" > "$WORK/invocations"
  mkdir -p "$WORK/state"
  : > "$WORK/state/pending-failed.txt"
  printf '%s %s %s\n' "$1" "$2" "$(date +%s)" > "$WORK/state/last-known-failed.txt"
  cat > "$WORK/fixtures/props-$1" <<EOF
Id=$1
ActiveState=active
SubState=exited
Type=oneshot
Result=success
ExecMainStatus=0
InvocationID=$2
EOF
  printf '# /etc/systemd/system/%s\n[Service]\nExecStart=/usr/local/bin/run\n' "$1" \
    > "$WORK/fixtures/unitfile-$1"
}

test_recovery_hook_off_by_default() {
  new_work_dir
  setup_recovered_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local arg count rc_local
  arg="$(cat "$WORK/hook.arg" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $rc_local"; return; }
  [ -z "$arg" ] || { not_ok "ohne ALERT_HOOK_RECOVERY darf fuer eine erholte Unit KEIN Hook laufen (sonst startet ein bestehender Hook einen Job fuer eine gesunde Unit), bekommen '$arg'"; return; }
  [ "$count" -eq 0 ] || { not_ok "eine erholte Unit darf keine ntfy-Meldung ausloesen, bekommen $count"; return; }
  ok
}
run_test "erholte Unit loest ohne ALERT_HOOK_RECOVERY keinen Hook-Aufruf aus (Default aus)" test_recovery_hook_off_by_default

test_recovery_hook_on_sends_state_ok() {
  new_work_dir
  setup_recovered_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    ALERT_HOOK_RECOVERY=1 \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local arg state unit active count rc_local state_file_content
  arg="$(cat "$WORK/hook.arg" 2>/dev/null)"
  state="$(jq -r '.state' "$WORK/hook.stdin" 2>/dev/null)"
  unit="$(jq -r '.unit' "$WORK/hook.stdin" 2>/dev/null)"
  active="$(jq -r '.active_state' "$WORK/hook.stdin" 2>/dev/null)"
  count="$(curl_call_count)"
  rc_local="$RC"
  state_file_content="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $rc_local"; return; }
  [ "$arg" = "foo.service" ] || { not_ok "Hook sollte genau einmal mit der Unit als \$1 laufen, bekommen '$arg'"; return; }
  [ "$state" = "ok" ] || { not_ok "Paket der erholten Unit sollte .state=ok haben, bekommen '$state'"; return; }
  [ "$unit" = "foo.service" ] || { not_ok "Paket sollte .unit=foo.service haben, bekommen '$unit'"; return; }
  [ "$active" = "active" ] || { not_ok "Paket sollte den aktuellen Zustand mitgeben (.active_state=active), bekommen '$active'"; return; }
  [ "$count" -eq 0 ] || { not_ok "ein ok-Aufruf darf KEINE ntfy-Meldung ausloesen, bekommen $count"; return; }
  [ -z "$state_file_content" ] || { not_ok "die erholte Unit sollte aus last-known-failed.txt fallen, bekommen '$state_file_content'"; return; }
  ok
}
run_test "mit ALERT_HOOK_RECOVERY=1 bekommt der Hook fuer die erholte Unit ein Paket mit state=ok -- ohne ntfy-Meldung" test_recovery_hook_on_sends_state_ok

test_recovery_hook_ignores_never_notified_units() {
  new_work_dir
  : > "$WORK/failed-units"
  printf 'bar.service INVB\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  # bar.service war nur pending (nie gemeldet) -- fuer sie gibt es auch
  # nichts als erledigt zu melden.
  printf 'bar.service INVB\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    ALERT_HOOK_RECOVERY=1 \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local arg rc_local
  arg="$(cat "$WORK/hook.arg" 2>/dev/null)"
  rc_local="$RC"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $rc_local"; return; }
  [ -z "$arg" ] || { not_ok "fuer eine nie gemeldete (nur pending) Unit darf kein ok-Aufruf erfolgen, bekommen '$arg'"; return; }
  ok
}
run_test "ok-Aufruf gibt es nur fuer zuvor GEMELDETE Units, nicht fuer blosse pending-Kandidaten" test_recovery_hook_ignores_never_notified_units

# =============================================================================
echo "== Lauf unter 'set -e' (Nix-Paket-Form) =="

test_errexit_full_path() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  WATCHER_BASH_FLAG="-e"
  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  WATCHER_BASH_FLAG=""
  local count unit rc_local log
  count="$(curl_call_count)"
  unit="$(jq -r '.unit' "$WORK/hook.stdin" 2>/dev/null)"
  rc_local="$RC"
  log="$(cat "$WORK/run.log" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "unter 'set -e' bricht der Lauf ab (RC=$rc_local), Log: $log"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte auch unter 'set -e' genau 1x aufgerufen werden, bekommen $count"; return; }
  [ "$unit" = "foo.service" ] || { not_ok "Diagnosepaket sollte auch unter 'set -e' beim Hook ankommen, bekommen '$unit'"; return; }
  ok
}
run_test "voller Melde-Pfad (Diagnosepaket + Hook + ntfy) laeuft auch unter 'set -e' durch" test_errexit_full_path

test_errexit_with_failing_hook_and_missing_package() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  cat > "$WORK/bin/failing-hook" <<'EOF'
#!/usr/bin/env bash
echo "boom" >&2
exit 3
EOF
  chmod +x "$WORK/bin/failing-hook"

  WATCHER_BASH_FLAG="-e"
  run_watcher ALERT_HOOK_CMD="$WORK/bin/failing-hook" \
    DIAGNOSE_LIB="$WORK/gibt-es-nicht/diagnose.sh"
  WATCHER_BASH_FLAG=""
  local count rc_local body log
  count="$(curl_call_count)"
  rc_local="$RC"
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  log="$(cat "$WORK/run.log" 2>/dev/null)"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "fehlschlagender Hook + fehlendes Paket duerfen auch unter 'set -e' nicht abbrechen (RC=$rc_local), Log: $log"; return; }
  [ "$count" -eq 1 ] || { not_ok "ntfy sollte trotzdem genau 1x aufgerufen werden, bekommen $count"; return; }
  case "$body" in *"Hook fehlgeschlagen"*) ok ;; *) not_ok "Nachricht sollte den Hook-Fehlschlag als Notiz nennen: $body" ;; esac
}
run_test "fehlschlagender Hook und fehlendes Diagnosepaket brechen auch unter 'set -e' nicht ab" test_errexit_with_failing_hook_and_missing_package

test_no_scratch_dirs_left_behind() {
  new_work_dir
  setup_confirmable_unit foo.service INV1
  write_recording_hook "$WORK/bin/recording-hook"

  run_watcher ALERT_HOOK_CMD="$WORK/bin/recording-hook" \
    HOOK_ARG_FILE="$WORK/hook.arg" \
    HOOK_STDIN_FILE="$WORK/hook.stdin" \
    HOOK_STDIN_KIND_FILE="$WORK/hook.stdin-kind"
  local leftovers rc_local
  leftovers="$(find "$WORK/state" -maxdepth 1 -name '.diag-*' 2>/dev/null)"
  rc_local="$RC"
  cleanup_work_dir

  [ "$rc_local" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $rc_local"; return; }
  [ -z "$leftovers" ] || { not_ok "Scratch-Verzeichnis des Diagnosepakets sollte am Laufende weg sein, gefunden: $leftovers"; return; }
  ok
}
run_test "Scratch-Verzeichnis fuer Diagnosepakete wird am Laufende aufgeraeumt (EXIT-Trap)" test_no_scratch_dirs_left_behind

# =============================================================================
echo "== Mehrere Units gleichzeitig =="

test_mixed_pending_and_confirmed_units() {
  new_work_dir
  printf 'already-pending.service\nbrand-new.service\n' > "$WORK/failed-units"
  printf 'already-pending.service INVP\nbrand-new.service INVN\n' > "$WORK/invocations"
  mkdir -p "$WORK/state"
  printf 'already-pending.service INVP\n' > "$WORK/state/pending-failed.txt"
  : > "$WORK/state/last-known-failed.txt"

  run_watcher
  local count body pending state
  count="$(curl_call_count)"
  body="$(cat "$WORK/curl.body" 2>/dev/null)"
  pending="$(cat "$WORK/state/pending-failed.txt" 2>/dev/null)"
  state="$(cat "$WORK/state/last-known-failed.txt" 2>/dev/null)"
  cleanup_work_dir

  [ "$RC" -eq 0 ] || { not_ok "Erwarteter Exitcode 0, bekommen $RC"; return; }
  [ "$count" -eq 1 ] || { not_ok "genau ein ntfy-Push fuer die eine bestaetigte Unit erwartet, bekommen $count"; return; }
  case "$body" in *already-pending.service*) ;; *) not_ok "Nachricht sollte die bestaetigte Unit nennen: $body"; return ;; esac
  case "$body" in *brand-new.service*) not_ok "Nachricht sollte die noch unbestaetigte Unit NICHT nennen: $body"; return ;; esac
  [ "$pending" = "brand-new.service INVN" ] || { not_ok "brand-new.service sollte jetzt (erstes Antreffen) in pending-failed.txt stehen, bekommen '$pending'"; return; }
  case "$state" in "already-pending.service INVP "*) ;; *) not_ok "already-pending.service sollte jetzt bestaetigt in last-known-failed.txt stehen, bekommen '$state'"; return ;; esac
  ok
}
run_test "eine bestaetigte und eine ganz neue Unit im selben Lauf werden unabhaengig behandelt" test_mixed_pending_and_confirmed_units

# =============================================================================
echo "== Nix-Paket/-Modul: Verdrahtung des Diagnosepakets =="
# Statische Pruefungen (kein Nix noetig, vgl. den CONFIG_REV_CMD-Quoting-Test
# in tests/run-tests.sh): im Store liegt der Watcher als EINZELNE Datei, neben
# der es kein lib/ gibt -- vergisst das Paket DIAGNOSE_LIB, faellt das sonst
# erst im nixosTest (braucht KVM) oder im Betrieb auf G12 auf.

test_package_wires_diagnose_lib() {
  local pkg="$REPO_DIR/nix/failed-units-watcher-package.nix"
  grep -q 'watchers/lib/diagnose.sh' "$pkg" || { not_ok "Paket sollte watchers/lib/diagnose.sh mit in den Store legen"; return; }
  grep -q 'DIAGNOSE_LIB' "$pkg" || { not_ok "Paket sollte DIAGNOSE_LIB auf den Store-Pfad von diagnose.sh setzen"; return; }
  grep -q '^    jq$' "$pkg" || { not_ok "jq fehlt in runtimeInputs -- ohne jq gibt es kein Diagnosepaket"; return; }
  grep -q '^    gnused$' "$pkg" || { not_ok "gnused fehlt in runtimeInputs (Schwaerzen/Normalisieren per sed)"; return; }
  grep -q '^    gnugrep$' "$pkg" || { not_ok "gnugrep fehlt in runtimeInputs (Auswahl der Fehlerzeile per grep)"; return; }
  grep -q '^    bash$' "$pkg" || { not_ok "bash fehlt in runtimeInputs -- diagnose.sh wird als eigener Prozess gestartet"; return; }
  ok
}
run_test "nix/failed-units-watcher-package.nix verdrahtet diagnose.sh (DIAGNOSE_LIB) und dessen Werkzeuge" test_package_wires_diagnose_lib

test_module_exposes_new_env() {
  local mod="$REPO_DIR/nix/failed-units-watcher-module.nix"
  local v
  for v in ALERT_HOOK_TIMEOUT_SECONDS ALERT_HOOK_NOTE_MAX_BYTES ALERT_HOOK_RECOVERY DIAG_TIMEOUT_SECONDS CONFIG_REV_CMD; do
    grep -q "$v" "$mod" || { not_ok "$v wird vom Skript gelesen, aber vom Nix-Modul nicht gesetzt"; return; }
  done
  ok
}
run_test "nixosModules.failed-units-watcher setzt die neuen Umgebungsvariablen des Skripts" test_module_exposes_new_env

# =============================================================================
echo "== Pflicht-Konfiguration =="

test_missing_ntfy_url_aborts() {
  new_work_dir
  printf 'foo.service\n' > "$WORK/failed-units"
  printf 'foo.service INV1\n' > "$WORK/invocations"

  FAILED_UNITS_FILE="$WORK/failed-units" \
  INVOCATIONS_FILE="$WORK/invocations" \
  STATE_DIR="$WORK/state" \
  NTFY_PASSWORD_FILE="$WORK/ntfy-password" \
  PATH="$WORK/bin:$PATH" \
    bash "$SCRIPT" >"$WORK/run.log" 2>&1
  local rc_local=$?
  cleanup_work_dir

  [ "$rc_local" -ne 0 ] || { not_ok "ohne NTFY_URL sollte das Skript sofort abbrechen"; return; }
  ok
}
run_test "fehlendes NTFY_URL bricht das Skript sofort ab (set -u-Guard)" test_missing_ntfy_url_aborts

# =============================================================================
echo
echo "== Ergebnis: $PASS ok, $FAIL failed =="
[ "$FAIL" -eq 0 ]
