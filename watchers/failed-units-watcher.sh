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
set -uo pipefail

NTFY_URL="${NTFY_URL:?NTFY_URL muss gesetzt sein}"
NTFY_USER="${NTFY_USER:-homelab-alerts}"
NTFY_TOPIC="${NTFY_TOPIC:-homelab-alerts}"
NTFY_PASSWORD_FILE="${NTFY_PASSWORD_FILE:?NTFY_PASSWORD_FILE muss gesetzt sein}"
STATE_DIR="${STATE_DIR:-/var/lib/failed-units-watcher}"
REMIND_AFTER_SECONDS="${REMIND_AFTER_SECONDS:-86400}"
HOST_LABEL="${HOST_LABEL:-$(uname -n)}"
ALERT_HOOK_CMD="${ALERT_HOOK_CMD:-}"

log() { echo "failed-units-watcher: $*" >&2; }

state_file="$STATE_DIR/last-known-failed.txt"
pending_file="$STATE_DIR/pending-failed.txt"
now="$(date +%s)"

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

if [ "${#to_notify[@]}" -eq 0 ]; then
  # Nichts (neu) zu melden -- State trotzdem auffrischen, damit erholte
  # Units beim naechsten Ausfall wieder als "neu" gelten.
  write_state
  exit 0
fi

hook_notes=""
if [ -n "$ALERT_HOOK_CMD" ]; then
  for unit in "${to_notify[@]}"; do
    note="$("$ALERT_HOOK_CMD" "$unit" 2>&1)" || note="Hook fehlgeschlagen: ${note:-unbekannter Grund}"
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
