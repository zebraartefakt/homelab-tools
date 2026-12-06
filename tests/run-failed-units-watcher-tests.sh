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

  cat > "$WORK/bin/systemctl" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  --failed)
    cat "$FAILED_UNITS_FILE"
    ;;
  show)
    unit="$2"
    awk -v u="$unit" '$1==u{print $2}' "$INVOCATIONS_FILE"
    ;;
  *)
    exit 1
    ;;
esac
EOF
  chmod +x "$WORK/bin/systemctl"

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
run_watcher() {
  FAILED_UNITS_FILE="$WORK/failed-units" \
  INVOCATIONS_FILE="$WORK/invocations" \
  CURL_COUNT_FILE="$WORK/curl.count" \
  CURL_BODY_FILE="$WORK/curl.body" \
  CURL_FAIL_FLAG="$WORK/curl.fail-flag" \
  STATE_DIR="$WORK/state" \
  NTFY_URL="http://ntfy.invalid:8880" \
  NTFY_PASSWORD_FILE="$WORK/ntfy-password" \
  HOST_LABEL="testhost" \
  PATH="$WORK/bin:$PATH" \
  env "$@" bash "$SCRIPT" >"$WORK/run.log" 2>&1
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
