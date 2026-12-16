#!/usr/bin/env bash
# =============================================================================
# watchers/failed-units-watcher.sh -- hostneutraler Kern der
# failed-units-watcher-Logik fuer G12 (NixOS) und perspektivisch media
# (Flatcar), siehe README.md "Gemeinsame Bausteine". Portiert aus der
# urspruenglich G12-eigenen Kopie (vps-nixos
# modules/services/failed-units-watcher.nix), die wiederum vom Medienserver-
# Vorbild (mediaserver-stacks scripts/failed-units-watcher.sh) abgeleitet war
# und dort um InvocationID-Tracking/24h-Reminder erweitert wurde. Verhalten
# bewusst 1:1 aus der G12-Fassung uebernommen -- nur die konkreten Werte
# (ntfy-URL/-Topic, State-Verzeichnis, Host-Label, optionaler Alert-Hook)
# sind jetzt Umgebungsvariablen statt inline-Bash im Nix-Modul.
#
# ZWEI-LAEUFE-BESTAETIGUNG: eine Unit wird NICHT schon beim ersten Antreffen
# in "systemctl --failed" gemeldet, sondern erst, wenn sie auch im naechsten
# Lauf noch mit DERSELBEN InvocationID failed ist -- vermeidet Meldungen fuer
# Units, die sich von selbst innerhalb eines Pruefintervalls erholen. Dafuer
# gibt es eine eigene State-Datei fuer noch unbestaetigte Kandidaten
# (pending-failed.txt, "<unit> <InvocationID>"); Units, die sich vor der
# Bestaetigung erholen, fallen einfach aus dieser Liste heraus (sie wird bei
# jedem Lauf komplett aus der aktuellen failed-Liste neu aufgebaut).
#
# WIEDERHOLTE MELDUNG BEI DAUERHAFT FEHLSCHLAGENDEN UNITS: State-Zeilen fuer
# bereits bestaetigte Units sind "<unit> <InvocationID> <letzte-Meldung-
# Epoch>". Eine weiterhin (mit UNVERAENDERTER InvocationID) failende Unit
# wird erneut gemeldet, wenn seit der letzten Meldung >= REMIND_AFTER_SECONDS
# vergangen sind -- deckt Faelle ab, in denen systemd eine Unit ohne
# InvocationID-Wechsel dauerhaft im "failed"-Zustand belassen kann (z.B. kein
# erneuter Start, kein "systemctl reset-failed").
#
# SELBSTBEZUEGLICHKEIT ("Watcher schaukelt sich nicht an sich selbst auf"):
# bei jedem erfolgreichen Lauf (auch wenn nichts Neues gefunden wurde) wird
# die State-Datei auf den AKTUELLEN Stand gesetzt -- nicht nur ergaenzt.
# Schlaegt der ntfy-Push selbst fehl, bleibt die State-Datei bewusst
# UNVERAENDERT -- der naechste Lauf versucht dieselbe Meldung erneut, statt
# eine verpasste Benachrichtigung stillschweigend zu verschlucken, OHNE dass
# dabei bei jedem Retry eine weitere Nachricht draufgepackt wird. Faellt der
# Watcher dadurch selbst aus (Type=oneshot, kein Restart=): zum Zeitpunkt, an
# dem der naechste Timer-Tick ihn erneut startet, ist die eigene Unit bereits
# aus dem "failed"-Zustand heraus in "activating"/"running" -- der Lauf sieht
# sich selbst in der eigenen "systemctl --failed"-Abfrage also nicht als
# failed und kann sich dadurch nicht selbst aufschaukeln.
#
# ALERT-HOOK: ALERT_HOOK_CMD ist optional und bewusst generisch gehalten --
# der tatsaechliche claude-runner-Trigger (Token/Health-Check/Dedup-Key,
# siehe G12s eigene Herleitung in modules/services/failed-units-watcher.nix)
# ist runner-/host-spezifisch und gehoert deshalb NICHT in dieses
# hostneutrale Skript, sondern in ein separates Hook-Skript, das der
# jeweilige Host (aktuell nur G12, siehe Etappe 6c) bereitstellt und per
# ALERT_HOOK_CMD einhaengt. Wird kein Hook konfiguriert (z.B. llm), entfaellt
# der entsprechende Abschnitt in der ntfy-Nachricht komplett, statt eine
# host-spezifische "uebersprungen, weil..."-Formulierung zu raten. Der Hook
# wird je bestaetigter Unit als "<ALERT_HOOK_CMD> <unit>" aufgerufen; sein
# stdout+stderr landet als Notiz in der Nachricht, ein Fehlschlag (Exit!=0)
# verhindert die ntfy-Meldung selbst NIE.
#
# HOOK-VERTRAG, ERWEITERUNG: zusaetzlich zu "$1 = Unit" (unveraendert)
# bekommt der Hook das Diagnosepaket der Unit (watchers/lib/diagnose.sh,
# siehe README.md "Diagnosepaket") auf STDIN. Vier Eigenschaften sind dabei
# bewusst so gebaut:
#   1. STDIN IST EINE DATEI, KEINE PIPE. Das Paket wird vorher in eine Datei
#      unter STATE_DIR geschrieben und per "< datei" eingehaengt. Ein
#      bestehender Hook, der stdin gar nicht liest (alle heutigen Hooks),
#      merkt davon nichts: niemand schreibt in eine Pipe, die er nicht
#      liest, also kann er weder blockieren noch beim Beenden SIGPIPE
#      ausloesen. Mit "echo paket | hook" waere genau das moeglich gewesen.
#   2. EIGENES ZEITLIMIT. Sowohl das Einsammeln des Diagnosepakets
#      (DIAG_TIMEOUT_SECONDS) als auch der Hook selbst
#      (ALERT_HOOK_TIMEOUT_SECONDS) laufen unter "timeout". Die erste
#      ntfy-Meldung darf nie davon abhaengen, dass ein Hook (z.B. ein
#      nicht erreichbarer Runner, der in einen TCP-Timeout laeuft)
#      zurueckkommt -- ein haengender Hook wird abgebrochen und sein
#      Zeitlimit zur Notizzeile.
#   3. JEDER FEHLER WIRD ZUR NOTIZZEILE, NIE ZUM ABBRUCH: fehlendes jq,
#      nicht lesbares diagnose.sh, Exit!=0, Zeitlimit -- alles landet als
#      Text in der ntfy-Nachricht, die Meldung selbst geht trotzdem raus.
#   4. BEGRENZTE AUSGABE. Die Notiz je Hook wird auf
#      ALERT_HOOK_NOTE_MAX_BYTES Bytes gekuerzt (Anfang behalten, Hinweis
#      angehaengt). Ein gespraechiger oder Amok laufender Hook (ein "set -x"
#      im Hook reicht) soll die Nachricht nicht so aufblaehen, dass ntfy sie
#      ablehnt und damit genau die Meldung verloren geht, um die es hier
#      geht. Das Zeitlimit allein genuegt dafuer nicht -- in 20 Sekunden
#      passen Megabytes Text.
#
# ERHOLTE UNITS (ALERT_HOOK_RECOVERY, Default AUS): war eine Unit gemeldet
# und ist sie im naechsten Lauf nicht mehr failed, kann der Hook mit einem
# Paket aufgerufen werden, dessen "state" "ok" statt "failed" ist -- der
# Empfaenger kann einen Vorfall damit als erledigt verbuchen. Das passiert
# NUR, wenn der Host es ausdruecklich einschaltet: ein bestehender Hook
# unterscheidet die Faelle nicht (er sieht in beiden nur "<cmd> <unit>",
# siehe Punkt 1 oben: stdin liest er ja nicht) und wuerde fuer eine wieder
# gesunde Unit einen Triage-Job starten -- genau verkehrt herum. Die
# ok-Aufrufe landen ausserdem nur im Journal, nie in ntfy: eine erholte Unit
# ist keine Alarmmeldung, und eine zusaetzliche "alles wieder gut"-Push-
# Nachricht hat niemand bestellt. Zustellgarantie ist "mindestens einmal":
# schlaegt der ntfy-Push im selben Lauf fehl, bleibt der State unveraendert
# (s.o.) und der naechste Lauf ruft den Hook fuer dieselbe erholte Unit
# erneut auf -- der Empfaenger muss ok-Meldungen also idempotent behandeln.
set -uo pipefail

NTFY_URL="${NTFY_URL:?NTFY_URL muss gesetzt sein}"
NTFY_USER="${NTFY_USER:-homelab-alerts}"
NTFY_TOPIC="${NTFY_TOPIC:-homelab-alerts}"
NTFY_PASSWORD_FILE="${NTFY_PASSWORD_FILE:?NTFY_PASSWORD_FILE muss gesetzt sein}"
STATE_DIR="${STATE_DIR:-/var/lib/failed-units-watcher}"
REMIND_AFTER_SECONDS="${REMIND_AFTER_SECONDS:-86400}"
HOST_LABEL="${HOST_LABEL:-$(uname -n)}"
ALERT_HOOK_CMD="${ALERT_HOOK_CMD:-}"
ALERT_HOOK_TIMEOUT_SECONDS="${ALERT_HOOK_TIMEOUT_SECONDS:-20}"
# Obergrenze fuer die Notizzeile EINES Hooks in der Nachricht, siehe
# Kopfkommentar "HOOK-VERTRAG" Punkt 4.
ALERT_HOOK_NOTE_MAX_BYTES="${ALERT_HOOK_NOTE_MAX_BYTES:-2000}"
ALERT_HOOK_RECOVERY="${ALERT_HOOK_RECOVERY:-0}"
DIAG_TIMEOUT_SECONDS="${DIAG_TIMEOUT_SECONDS:-15}"
# Diagnosepaket-Bibliothek (siehe Kopfkommentar "HOOK-VERTRAG"). Default:
# neben diesem Skript. Im Nix-Paket liegt das Skript als einzelne Datei im
# Store, dort setzt der Wrapper DIAGNOSE_LIB explizit (siehe
# nix/failed-units-watcher-package.nix).
DIAGNOSE_LIB="${DIAGNOSE_LIB:-$(dirname "${BASH_SOURCE[0]}")/lib/diagnose.sh}"

# diagnose.sh laeuft als EIGENER Prozess (eigenes Zeitlimit, ein Fehler dort
# kann diesen Lauf nicht mitreissen) und liest seine Konfiguration aus der
# Umgebung. Per systemd "Environment=" gesetzte Werte sind ohnehin
# exportiert; HOST_LABEL kann hier aber auch aus dem "uname -n"-Default
# stammen und muss deshalb aktiv exportiert werden.
export HOST_LABEL

log() { echo "failed-units-watcher: $*" >&2; }

# Zahlenoptionen EINMAL hier pruefen statt an jeder Verwendungsstelle: ein
# versehentlich nicht-numerischer Wert (per "extraEnv" oder von Hand gesetzt)
# wuerde sonst mitten im Melde-Pfad ein "integer expression expected"
# ausloesen -- unter "set -e" (so laeuft das Skript im Nix-Paket, siehe
# writeShellApplication) waere das das Ende des Laufs und damit genau der
# ntfy-Meldung, die alle Vorsichtsmassnahmen hier schuetzen sollen. Lieber
# mit dem Default weiterlaufen und den falschen Wert ins Journal schreiben.
num_or_default() { # <name> <wert> <default>
  case "$2" in
    '' | *[!0-9]*)
      log "$1='$2' ist keine Zahl -- nutze Default $3"
      printf '%s' "$3"
      ;;
    *) printf '%s' "$2" ;;
  esac
}
ALERT_HOOK_TIMEOUT_SECONDS="$(num_or_default ALERT_HOOK_TIMEOUT_SECONDS "$ALERT_HOOK_TIMEOUT_SECONDS" 20)"
ALERT_HOOK_NOTE_MAX_BYTES="$(num_or_default ALERT_HOOK_NOTE_MAX_BYTES "$ALERT_HOOK_NOTE_MAX_BYTES" 2000)"
DIAG_TIMEOUT_SECONDS="$(num_or_default DIAG_TIMEOUT_SECONDS "$DIAG_TIMEOUT_SECONDS" 15)"
REMIND_AFTER_SECONDS="$(num_or_default REMIND_AFTER_SECONDS "$REMIND_AFTER_SECONDS" 86400)"

state_file="$STATE_DIR/last-known-failed.txt"
pending_file="$STATE_DIR/pending-failed.txt"
now="$(date +%s)"

# Scratch-Verzeichnis fuer die Diagnosepakete -- bewusst unter STATE_DIR
# (plattenbasiert) statt /tmp: auf media ist /tmp ein RAM-tmpfs, dessen
# Volllaufen am 05.12.2026 alle Docker-Healthchecks kippen liess (siehe
# CLAUDE.md "Nie nach /tmp schreiben").
hook_tmp_dir=""
cleanup_hook_tmp() {
  if [ -n "$hook_tmp_dir" ]; then rm -rf "$hook_tmp_dir"; fi
  return 0
}
trap cleanup_hook_tmp EXIT

declare -A prev_invocation
declare -A prev_notified
if [ -f "$state_file" ]; then
  while read -r unit invocation notified; do
    [ -n "$unit" ] || continue
    prev_invocation["$unit"]="$invocation"
    prev_notified["$unit"]="$notified"
  done < "$state_file"
fi

declare -A pending_invocation
if [ -f "$pending_file" ]; then
  while read -r unit invocation; do
    [ -n "$unit" ] || continue
    pending_invocation["$unit"]="$invocation"
  done < "$pending_file"
fi

mapfile -t current_units < <(systemctl --failed --plain --no-legend | awk '{print $1}' | sort -u)

declare -A cur_invocation
declare -A cur_notified
declare -A cur_pending
to_notify=()

for unit in "${current_units[@]}"; do
  invocation="$(systemctl show "$unit" -p InvocationID --value)"
  cur_invocation["$unit"]="$invocation"

  prev_inv="${prev_invocation[$unit]:-}"
  prev_not="${prev_notified[$unit]:-0}"
  pend_inv="${pending_invocation[$unit]:-}"

  if [ -n "$prev_inv" ] && [ "$prev_inv" = "$invocation" ]; then
    # Bereits bestaetigt und unveraendert seit dem letzten Lauf failed --
    # nur der Reminder kann hier noch ausloesen.
    if [ $(( now - prev_not )) -ge "$REMIND_AFTER_SECONDS" ]; then
      to_notify+=("$unit")
      cur_notified["$unit"]="$now"
    else
      cur_notified["$unit"]="$prev_not"
    fi
  elif [ -n "$pend_inv" ] && [ "$pend_inv" = "$invocation" ]; then
    # War im VORHERIGEN Lauf bereits (mit dieser InvocationID) unbestaetigt
    # pending -- jetzt immer noch dieselbe failed -> jetzt bestaetigt melden.
    to_notify+=("$unit")
    cur_notified["$unit"]="$now"
  else
    # Entweder voellig neu, oder eine bekannte Unit mit einer neuen
    # InvocationID (= ein neuer Lauf ist erneut fehlgeschlagen) -- beides
    # muss erst noch bestaetigt werden.
    cur_pending["$unit"]="$invocation"
  fi
done

write_state() {
  : > "$state_file"
  : > "$pending_file"
  for unit in "${current_units[@]}"; do
    if [ -n "${cur_pending[$unit]:-}" ]; then
      printf '%s %s\n' "$unit" "${cur_pending[$unit]}" >> "$pending_file"
    else
      printf '%s %s %s\n' "$unit" "${cur_invocation[$unit]}" "${cur_notified[$unit]}" >> "$state_file"
    fi
  done
}

# --- Alert-Hook -------------------------------------------------------------
# Wahrheitswert-Option, grosszuegig geparst (1/true/yes/on).
is_enabled() {
  case "${1:-}" in
    1 | true | TRUE | yes | YES | on | ON) return 0 ;;
    *) return 1 ;;
  esac
}

# Fuehrt einen Befehl mit Zeitlimit aus. Fehlt "timeout" auf PATH, laeuft er
# ohne Limit statt gar nicht -- ein fehlendes coreutils-Binary darf den
# Watcher nicht lahmlegen (vgl. den "kein bash im PATH"-Fall in
# inventory/host-inventory.sh).
run_limited() {
  local secs="$1"
  shift
  if [ "$secs" -gt 0 ] && command -v timeout >/dev/null 2>&1; then
    timeout "$secs" "$@"
  else
    "$@"
  fi
}

# Begrenzt die Notiz EINES Hooks auf ALERT_HOOK_NOTE_MAX_BYTES Bytes, siehe
# Kopfkommentar "HOOK-VERTRAG" Punkt 4. Behalten wird der ANFANG: dort steht
# bei einem gespraechigen Hook die eigentliche Antwort ("Job gestartet: ..."),
# das Rauschen kommt hinterher.
limit_note() { # <text>
  local text="$1" len
  len="$(printf '%s' "$text" | wc -c | tr -d ' ')"
  if [ "$ALERT_HOOK_NOTE_MAX_BYTES" -le 0 ] || [ "$len" -le "$ALERT_HOOK_NOTE_MAX_BYTES" ]; then
    printf '%s' "$text"
    return 0
  fi
  printf '%s [Hook-Ausgabe gekuerzt: %s von %s Bytes]' \
    "$(printf '%s' "$text" | head -c "$ALERT_HOOK_NOTE_MAX_BYTES")" \
    "$ALERT_HOOK_NOTE_MAX_BYTES" "$len"
}

# Scratch-Verzeichnis EINMAL in der Haupt-Shell anlegen, nie erst in einer
# Kommandosubstitution: call_alert_hook laeuft in "$(...)", eine dort gesetzte
# globale Variable waere nach dem Subshell-Ende wieder weg -- der EXIT-Trap
# saehe nichts zum Aufraeumen und die .diag-Verzeichnisse blieben liegen.
ensure_hook_tmp_dir() {
  if [ -z "$hook_tmp_dir" ]; then
    hook_tmp_dir="$(mktemp -d "$STATE_DIR/.diag-XXXXXX" 2>/dev/null)" || hook_tmp_dir=""
  fi
  return 0
}

# Baut das Diagnosepaket fuer <unit> und setzt diag_pkg_file auf dessen Pfad.
# Bei jedem Problem: Rueckgabewert 1 + Grund in diag_reason (der Aufrufer
# macht daraus eine Notizzeile). Bewusst ueber globale Variablen statt per
# stdout -- eine Kommandosubstitution waere wieder eine Subshell, aus der
# diag_reason nicht zurueckkaeme.
diag_reason=""
diag_pkg_file=""
build_diag_package() { # <unit> <state>
  local unit="$1" state="$2" file safe_unit rc=0
  diag_reason=""
  diag_pkg_file=""
  if [ ! -r "$DIAGNOSE_LIB" ]; then
    diag_reason="diagnose.sh nicht lesbar ($DIAGNOSE_LIB)"
    return 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    diag_reason="jq fehlt auf PATH"
    return 1
  fi
  if [ -z "$hook_tmp_dir" ]; then
    diag_reason="kein Scratch-Verzeichnis unter STATE_DIR anlegbar"
    return 1
  fi
  safe_unit="$(printf '%s' "$unit" | tr -c 'A-Za-z0-9._-' '_')"
  file="$hook_tmp_dir/$state-$safe_unit.json"
  run_limited "$DIAG_TIMEOUT_SECONDS" bash "$DIAGNOSE_LIB" "$unit" "$state" \
    >"$file" 2>"$file.err" || rc=$?
  if [ "$rc" -eq 124 ]; then
    diag_reason="Diagnose-Zeitlimit (${DIAG_TIMEOUT_SECONDS}s) ueberschritten"
    return 1
  fi
  if [ "$rc" -ne 0 ] || [ ! -s "$file" ]; then
    # Auch der Grund selbst ist begrenzt: eine einzelne riesige Fehlerzeile
    # aus diagnose.sh darf die ntfy-Nachricht nicht sprengen.
    diag_reason="diagnose.sh fehlgeschlagen (Exit $rc): $(tail -n1 "$file.err" 2>/dev/null | head -c 200)"
    return 1
  fi
  diag_pkg_file="$file"
  return 0
}

# Ruft den Hook fuer EINE Unit auf und gibt die Notizzeile aus -- siehe
# Kopfkommentar "HOOK-VERTRAG". Der Rueckgabewert ist immer 0: ein Problem
# mit dem Hook ist eine Notiz, kein Abbruchgrund.
call_alert_hook() { # <unit> <state>
  local unit="$1" state="$2" pkg="" note="" reason="" rc=0
  if build_diag_package "$unit" "$state"; then
    pkg="$diag_pkg_file"
  else
    reason="$diag_reason"
    # Kein Paket -> trotzdem aufrufen, aber mit leerem stdin: der bisherige
    # Vertrag ("<cmd> <unit>") gilt weiter, der Hook entscheidet selbst, was
    # er ohne Paket tut (z.B. wie bisher blind einen Job starten).
    pkg="/dev/null"
  fi
  note="$(run_limited "$ALERT_HOOK_TIMEOUT_SECONDS" "$ALERT_HOOK_CMD" "$unit" <"$pkg" 2>&1)" || rc=$?
  # Zuerst die rohe Hook-Ausgabe begrenzen, DANN die eigenen Anmerkungen
  # (Zeitlimit/Exit/fehlendes Paket) anhaengen -- die sind kurz und muessen
  # erhalten bleiben, sonst steht der Grund nicht mehr in der Nachricht.
  note="$(limit_note "$note")"
  if [ "$rc" -eq 124 ]; then
    note="Hook-Zeitlimit (${ALERT_HOOK_TIMEOUT_SECONDS}s) ueberschritten, abgebrochen${note:+ -- bisherige Ausgabe: $note}"
  elif [ "$rc" -ne 0 ]; then
    note="Hook fehlgeschlagen (Exit $rc): ${note:-unbekannter Grund}"
  fi
  if [ -z "$note" ]; then
    note="(keine Ausgabe)"
  fi
  if [ -n "$reason" ]; then
    note="$note [ohne Diagnosepaket: $reason]"
  fi
  printf '%s' "$note"
  return 0
}

# --- Erholte Units ----------------------------------------------------------
# Zuvor GEMELDETE Units (also Zeilen aus last-known-failed.txt, nicht blosse
# pending-Kandidaten), die jetzt nicht mehr failed sind. Bewusst VOR dem
# Fruehausstieg "nichts zu melden" abgearbeitet -- der Normalfall einer
# erholten Unit ist ja gerade, dass es sonst nichts zu melden gibt.
if [ -n "$ALERT_HOOK_CMD" ] && is_enabled "$ALERT_HOOK_RECOVERY"; then
  ensure_hook_tmp_dir
  for unit in "${!prev_notified[@]}"; do
    if [ -z "${cur_invocation[$unit]:-}" ]; then
      log "erholt: $unit -> Hook (state=ok): $(call_alert_hook "$unit" ok)"
    fi
  done
fi

if [ "${#to_notify[@]}" -eq 0 ]; then
  # Nichts (neu) zu melden -- State trotzdem auffrischen, damit erholte
  # Units beim naechsten Ausfall wieder als "neu" gelten.
  write_state
  exit 0
fi

hook_notes=""
if [ -n "$ALERT_HOOK_CMD" ]; then
  ensure_hook_tmp_dir
  for unit in "${to_notify[@]}"; do
    note="$(call_alert_hook "$unit" failed)"
    hook_notes="$hook_notes
$unit: $note"
  done
fi

msg="$(printf 'Fehlgeschlagene systemd-Unit(s) auf %s -- neu bestaetigt (durchgehend failed seit mindestens einem Pruefintervall) oder weiterhin fehlgeschlagen:\n%s' "$HOST_LABEL" "$(printf '%s\n' "${to_notify[@]}")")"
if [ -n "$hook_notes" ]; then
  msg="$msg

Alert-Hook-Ergebnis:$hook_notes"
fi

ntfy_password="$(cat "$NTFY_PASSWORD_FILE")"

if curl -fsS -m 10 -u "${NTFY_USER}:$ntfy_password" \
    -H "Title: ${HOST_LABEL}: fehlgeschlagene systemd-Unit(s)" \
    -H "Priority: high" \
    -H "Tags: warning" \
    -d "$msg" \
    "${NTFY_URL}/${NTFY_TOPIC}" >/dev/null; then
  write_state
else
  log "ntfy-Push fehlgeschlagen, State NICHT aktualisiert (Retry beim naechsten Lauf)."
  exit 1
fi
