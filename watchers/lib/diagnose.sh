#!/usr/bin/env bash
# =============================================================================
# watchers/lib/diagnose.sh -- hostneutrales Diagnosepaket fuer eine
# fehlgeschlagene (oder wieder erholte) systemd-Unit. Wird von
# watchers/failed-units-watcher.sh je bestaetigter Unit aufgerufen und dem
# Alert-Hook auf stdin uebergeben (siehe README.md "Diagnosepaket" und
# "Alert-Hook"); der Empfaenger (z.B. ein claude-runner-Job) bildet daraus
# einen Vorfalls-Fingerabdruck, statt pro Fehlschlag blind einen neuen Job zu
# starten.
#
# DOPPELNUTZUNG, wie inventory/host-inventory.sh: direkt ausgefuehrt
# ("diagnose.sh <unit> [failed|ok]") schreibt das Paket als JSON nach stdout,
# gesourced stellt es nur die Funktionen bereit (collect_diagnostics,
# normalize_error, unit_rev, redact_secrets, ...) -- so koennen Tests die
# einzelnen Schritte ohne vollen Lauf pruefen, und der Watcher kann das
# Einsammeln als eigenen Prozess mit eigenem Zeitlimit starten, ohne dass ein
# Fehler hier die ntfy-Meldung gefaehrdet.
#
# NUR LESENDE BEFEHLE: "systemctl show", "systemctl cat", "journalctl" und
# optional CONFIG_REV_CMD (per Konvention etwas wie "git -C ... rev-parse"),
# sonst nichts -- dieses Skript darf den Zustand des Hosts nie veraendern.
#
# REIHENFOLGE SCHWAERZEN -> KUERZEN: Journal und Unit-Datei werden ZUERST
# vollstaendig geschwaerzt (redact_secrets) und erst DANACH auf
# DIAG_JOURNAL_MAX_BYTES/DIAG_UNIT_FILE_MAX_BYTES gekuerzt. Andersherum
# koennte das Kuerzen mitten in einem Secret schneiden und dessen Namensmuster
# ("FOO_TOKEN=") vom Wert trennen -- der Rest des Wertes stuende dann
# ungeschwaerzt im Paket.
#
# ERROR_NORM -- bewusst NICHT "die letzte Journalzeile": die letzten Zeilen
# eines fehlgeschlagenen Dienstes stammen fast immer von systemd selbst
# ("Failed with result 'exit-code'", "Main process exited, code=exited,
# status=1/FAILURE") und sind fuer JEDEN Fehlschlag jeder Unit identisch --
# ein Fingerabdruck darueber wuerde voellig verschiedene Probleme derselben
# Unit als denselben Vorfall ausweisen und damit genau den Job unterdruecken,
# der die neue Ursache haette finden sollen. Stattdessen:
#   1. nur Zeilen aus dem LETZTEN Lauf (journalctl _SYSTEMD_INVOCATION_ID=...)
#      -- sonst mischt sich die Ursache von vorgestern darunter;
#   2. systemd-Standardzeilen rauswerfen (DIAG_BOILERPLATE_RE);
#   3. von den verbleibenden Zeilen des Dienstes selbst die LETZTE mit
#      Fehlercharakter nehmen (DIAG_ERROR_RE) -- bei Tracebacks/Stacktraces
#      ist das die eigentliche Fehlermeldung, nicht der Rahmen darum herum;
#   4. Result und Exit-Code anhaengen (unterscheidet z.B. "timeout" von
#      "exit-code" bei sonst gleicher Meldung).
# Findet sich keine solche Zeile, bleibt error_norm LEER -- das ist kein
# Fehler, sondern das vereinbarte Zeichen fuer "unklar, im Zweifel einen Job
# starten" (siehe README.md "Diagnosepaket"). Lieber ein Job zu viel als ein
# Vorfall, der faelschlich als schon bekannt abgehakt wird.
#
# VERSIONSNUMMERN BLEIBEN STEHEN: anders als Zeitstempel/PIDs/Hashes werden
# Versionsnummern NICHT durch einen Platzhalter ersetzt. "major.minor sprung
# 7.1 -> 7.2" und "... 7.2 -> 7.3" sind verschiedene Vorfaelle (der zweite
# Sprung steht nach dem Fix fuer den ersten erneut an) und muessen
# verschiedene Fingerabdruecke ergeben; als "<VER> -> <VER>" waeren sie
# ununterscheidbar und der zweite Sprung bliebe als "schon bekannt" unbemerkt.
#
# UNIT_REV statt config_rev allein: config_rev ist die Revision des ganzen
# Host-Repos und aendert sich auch bei einem reinen Doku-Commit -- auf die
# Frage "wurde an DIESEM Dienst seit dem letzten Fehlschlag etwas geaendert?"
# taugt sie deshalb nicht. unit_rev hasht stattdessen die WIRKSAME
# Unit-Definition ("systemctl cat", inkl. Drop-ins) samt der ExecStart*-Pfade
# und -- fuer Hosts wie media (Flatcar), wo das Skript am selben Pfad liegen
# bleibt und sich nur sein Inhalt aendert -- samt des INHALTS dieser Skripte.
# =============================================================================

DIAG_SCHEMA=1
DIAG_JOURNAL_LINES="${DIAG_JOURNAL_LINES:-60}"
DIAG_JOURNAL_MAX_BYTES="${DIAG_JOURNAL_MAX_BYTES:-8192}"
DIAG_UNIT_FILE_MAX_BYTES="${DIAG_UNIT_FILE_MAX_BYTES:-4096}"
DIAG_STATUS_MAX_BYTES="${DIAG_STATUS_MAX_BYTES:-4096}"
DIAG_ERROR_NORM_MAX_BYTES="${DIAG_ERROR_NORM_MAX_BYTES:-400}"
# Groesste Datei, deren Inhalt noch in unit_rev einfliesst -- ein als
# ExecStart eingetragenes Binary (auf NixOS ohnehin store-adressiert, also
# schon ueber "systemctl cat" erfasst) soll nicht bei jedem Lauf
# megabyteweise durch sha256sum laufen.
DIAG_EXEC_HASH_MAX_BYTES="${DIAG_EXEC_HASH_MAX_BYTES:-1048576}"
DIAG_HOST="${HOST_LABEL:-$(uname -n)}"
DIAG_CONFIG_REV_CMD="${CONFIG_REV_CMD:-}"

diag_log() { echo "diagnose: $*" >&2; }

# --- Schwaerzen -------------------------------------------------------------
# Name-basiert wie src/redact.js im claude-runner (der beim Persistieren
# nochmals schwaerzt): jede Zuweisung/jedes JSON-Feld, dessen NAME eines der
# Schluesselwoerter enthaelt, wird geschwaerzt -- unabhaengig davon, ob der
# Wert geheim aussieht. Bewusst grobes Text-Matching, kein Parsen: deckt die
# ueblichen Schreibweisen ab, ist aber keine beweisbar vollstaendige Sperre
# (ein Dienst, der ein Secret ohne erkennbaren Namen ausgibt, umgeht das --
# deshalb die zweite Stufe im Runner).
DIAG_SECRET_NAME_RE='[A-Za-z0-9_]*(key|token|password|passwd|secret|private|credential)[A-Za-z0-9_]*'
DIAG_REDACTED='***REDACTED***'

redact_secrets() {
  sed -E \
    -e "/-----BEGIN [A-Z0-9 ]*PRIVATE KEY-----/,/-----END [A-Z0-9 ]*PRIVATE KEY-----/c\\-----BEGIN PRIVATE KEY----- $DIAG_REDACTED -----END PRIVATE KEY-----" \
    -e "s/AGE-SECRET-KEY-1[A-Z0-9]+/$DIAG_REDACTED/g" \
    -e "s/($DIAG_SECRET_NAME_RE)([[:space:]]*=[[:space:]]*)(\"[^\"]*\"|\x27[^\x27]*\x27|[^][:space:]\x27\"\x60,)}]+)/\\1\\3$DIAG_REDACTED/Ig" \
    -e "s/(\"$DIAG_SECRET_NAME_RE\"[[:space:]]*:[[:space:]]*)\"[^\"]*\"/\\1\"$DIAG_REDACTED\"/Ig" \
    -e "s#(://[^/[:space:]@]+):[^/[:space:]@]+@#\\1:$DIAG_REDACTED@#g"
}

# --- Normalisieren ----------------------------------------------------------
# systemd-/PID1-Standardzeilen: fuer jeden Fehlschlag jeder Unit gleich, als
# Fingerabdruck also wertlos (siehe Kopfkommentar "ERROR_NORM"). Bewusst nur
# systemds EIGENE Formulierungen -- "dependency failed to start: container
# ... is unhealthy" (docker compose) ist eine Dienst-Meldung und bleibt
# stehen, "Dependency failed for ..." (PID 1) fliegt raus.
DIAG_BOILERPLATE_RE='^(failed with result|main process exited|control process exited|unit .* entered failed state|unit .* has (successfully )?entered|failed to start|dependency failed for|started |starting |stopped |stopping |scheduled restart job|start request repeated too quickly|consumed .* cpu time|triggering onfailure|deactivated successfully|service restartsec|succeeded\.|finished |reached target|job .* finished)'
# Zeilen mit Fehlercharakter -- Meldungen des Dienstes SELBST, die eine
# Ursache benennen. Bewusst breit (deutsch/englisch, Tool-Jargon): eine
# verpasste Zeile bedeutet nur "error_norm bleibt leer" und damit im Zweifel
# einen Job, kein falsch zusammengelegter Vorfall.
DIAG_ERROR_RE='(error|fehler|fail|fatal|cannot|can.t|unable|denied|refused|not found|no such|timeout|timed out|unhealthy|invalid|missing|abbruch|abort|exception|traceback|panic|permission|exceeded|unreachable|conflict|locked|no space|oom|killed|unauthorized|forbidden|not permitted|crash|segfault|broken pipe|connection reset|does not exist|already in use|read-only)'

# normalize_error [text]  (ohne Argument: liest stdin)
# Macht aus einer rohen Fehlerzeile eine ueber Laeufe hinweg stabile Form:
# alles, was sich bei GLEICHER Ursache von Lauf zu Lauf aendert (Zeitstempel,
# PIDs, Hashes/Container-IDs, Laufzeiten, Groessen, /nix/store-Pfade), wird
# entfernt bzw. durch einen Platzhalter ersetzt -- Versionsnummern bewusst
# NICHT, siehe Kopfkommentar.
normalize_error() {
  local text
  if [ "$#" -gt 0 ]; then text="$*"; else text="$(cat)"; fi
  printf '%s\n' "$text" \
    | tr '[:upper:]' '[:lower:]' \
    | sed -E \
        -e 's#/nix/store/[^[:space:]\x27"]+#<store>#g' \
        -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}[t ][0-9]{2}:[0-9]{2}:[0-9]{2}([.,][0-9]+)?(z|[+-][0-9]{2}:?[0-9]{2})?/ /g' \
        -e 's/[0-9]{4}-[0-9]{2}-[0-9]{2}/ /g' \
        -e 's/[0-9]{2}\.[0-9]{2}\.[0-9]{4}/ /g' \
        -e 's/(jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec|mrz|mai|okt|dez)[a-z]*[[:space:]]+[0-9]{1,2}[[:space:]]+[0-9]{1,2}:[0-9]{2}:[0-9]{2}/ /g' \
        -e 's/[0-9]{1,2}:[0-9]{2}:[0-9]{2}([.,][0-9]+)?/ /g' \
        -e 's/\bpid[[:space:]]*[=:]?[[:space:]]*[0-9]+/pid <pid>/g' \
        -e 's/\[[0-9]+\]/[<pid>]/g' \
        -e 's/[0-9]+([.,][0-9]+)?[[:space:]]*(kib|mib|gib|tib|kb|mb|gb|tb|bytes|byte)\b/<size>/g' \
        -e 's/[0-9]+([.,][0-9]+)?[[:space:]]*%/<pct>/g' \
        -e 's/[0-9]+([.,][0-9]+)?[[:space:]]*(ms|us|ns|secs|sec|seconds|second|minutes|minute|mins|min|hours|hour|days|day|s|m|h)\b/<dur>/g' \
        -e 's/\b[0-9a-f]{8,}\b/<hash>/g' \
        -e 's/(<dur>)+/<dur>/g' \
        -e 's/(<size>)+/<size>/g' \
        -e 's/(<hash>)+/<hash>/g' \
    | tr -s '[:space:]' ' ' \
    | sed -E -e 's/^ //' -e 's/ $//'
}

# Waehlt aus dem (bereits geschwaerzten) Journal EINES Laufs die
# aussagekraeftigste Zeile aus -- siehe Kopfkommentar "ERROR_NORM".
# stdin: Journalzeilen, stdout: eine Zeile oder nichts.
diag_pick_error_line() {
  grep -v -i -E "$DIAG_BOILERPLATE_RE" \
    | grep -i -E "$DIAG_ERROR_RE" \
    | tail -n 1
}

# --- Hilfsfunktionen --------------------------------------------------------
# Liest eine Eigenschaft aus einem eingesammelten "systemctl show"-Block
# (NAME=wert je Zeile) -- ein einziger systemctl-Aufruf statt einem pro Feld.
diag_prop() { # <props-text> <name>
  printf '%s\n' "$1" | awk -v k="$2" 'index($0, k "=") == 1 { print substr($0, length(k) + 2); exit }'
}

diag_byte_len() { printf '%s' "$1" | wc -c | tr -d ' '; }

# Kuerzt auf hoechstens <max> BYTES (nicht Zeichen -- die Grenzen im
# Hook-Vertrag sind Byte-Grenzen). Rueckgabewert 10 = es wurde gekuerzt,
# damit der Aufrufer das truncated-Flag setzen kann.
diag_truncate_head() { # <max> <text>
  local max="$1" text="$2"
  if [ "$(diag_byte_len "$text")" -le "$max" ]; then printf '%s' "$text"; return 0; fi
  printf '%s' "$text" | head -c "$max"
  return 10
}

# Wie diag_truncate_head, behaelt aber das ENDE -- fuers Journal: die letzten
# Zeilen vor dem Fehlschlag sind die interessanten, der Anfang eines
# gespraechigen Dienstes ist Rauschen.
diag_truncate_tail() { # <max> <text>
  local max="$1" text="$2"
  if [ "$(diag_byte_len "$text")" -le "$max" ]; then printf '%s' "$text"; return 0; fi
  printf '%s' "$text" | tail -c "$max"
  return 10
}

# "Tue 2026-12-09 05:00:15 UTC" (systemctl-Format) -> "2026-12-09T05:00:15Z".
# Laesst sich der Wert nicht umrechnen, bleibt er unveraendert stehen (eine
# unlesbare Zeitangabe ist immer noch nuetzlicher als gar keine).
diag_iso_time() { # <raw>
  local raw="$1" out=""
  case "$raw" in "" | "n/a") return 0 ;; esac
  out="$(date -u -d "$raw" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)" || out=""
  printf '%s' "${out:-$raw}"
}

# Alle ExecStart*-Programmpfade der Unit, ohne Argumente/Laufzeitfelder
# (systemd haengt an jeden Eintrag pid=/status=/start_time= an -- die duerfen
# NICHT in unit_rev einfliessen, sonst aendert sich der Hash bei jedem Lauf).
diag_exec_paths() { # <unit>
  systemctl show "$1" -p ExecStart -p ExecStartPre -p ExecStartPost --value 2>/dev/null \
    | grep -o 'path=[^ ;]*' \
    | sed 's/^path=//' \
    | awk '!seen[$0]++'
}

# unit_rev -- 12 Hexzeichen ueber die wirksame Unit-Definition samt
# ExecStart*-Pfaden und (soweit lesbar und klein genug) deren Inhalt, siehe
# Kopfkommentar "UNIT_REV". Leere Ausgabe + Rueckgabewert 1, wenn sich die
# Definition nicht lesen laesst.
unit_rev() { # <unit>
  local unit="$1" cat_out="" p size
  cat_out="$(systemctl cat "$unit" 2>/dev/null)" || cat_out=""
  [ -n "$cat_out" ] || return 1
  {
    printf 'unit-cat\n%s\n' "$cat_out"
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf 'exec-path\n%s\n' "$p"
      if [ -f "$p" ] && [ -r "$p" ]; then
        size="$(wc -c <"$p" 2>/dev/null | tr -d ' ')" || size=""
        if [ -n "$size" ] && [ "$size" -le "$DIAG_EXEC_HASH_MAX_BYTES" ]; then
          printf 'exec-content\n'
          sha256sum <"$p" 2>/dev/null || printf 'unlesbar\n'
        fi
      fi
    done < <(diag_exec_paths "$unit")
  } | sha256sum | cut -c1-12
}

# --- Diagnosepaket ----------------------------------------------------------
# collect_diagnostics <unit> [failed|ok]
# Schreibt das Paket als JSON nach stdout. Das Feldschema ist IMMER
# vollstaendig -- auch bei state=ok und auch, wenn einzelne Schritte nichts
# liefern (dann leerer String bzw. null); Empfaenger duerfen sich auf die
# Feldnamen verlassen, siehe README.md "Diagnosepaket".
collect_diagnostics() {
  local unit="${1:?collect_diagnostics: <unit> fehlt}"
  local state="${2:-failed}"
  local props status_text invocation result exec_main_status unit_type
  local active_state sub_state failed_since config_rev rev journal=""
  local error_norm="" truncated=false line="" suffix="" rc=0
  local journal_red="" unit_file_red="" status_red="" journal_tail unit_file

  props="$(systemctl show "$unit" \
    -p Id -p Description -p LoadState -p ActiveState -p SubState -p Type \
    -p Result -p ExecMainStatus -p ExecMainCode -p NRestarts -p InvocationID \
    -p FragmentPath -p ConditionResult -p ActiveEnterTimestamp \
    -p InactiveEnterTimestamp -p StateChangeTimestamp 2>/dev/null)" || props=""

  invocation="$(diag_prop "$props" InvocationID)"
  result="$(diag_prop "$props" Result)"
  exec_main_status="$(diag_prop "$props" ExecMainStatus)"
  unit_type="$(diag_prop "$props" Type)"
  active_state="$(diag_prop "$props" ActiveState)"
  sub_state="$(diag_prop "$props" SubState)"

  failed_since="$(diag_iso_time "$(diag_prop "$props" InactiveEnterTimestamp)")"
  if [ -z "$failed_since" ]; then
    failed_since="$(diag_iso_time "$(diag_prop "$props" StateChangeTimestamp)")"
  fi
  if [ -z "$failed_since" ]; then
    failed_since="$(diag_iso_time "$(diag_prop "$props" ActiveEnterTimestamp)")"
  fi

  config_rev=""
  if [ -n "$DIAG_CONFIG_REV_CMD" ]; then
    # "eval" statt "bash -c", gleiche Begruendung wie in
    # inventory/host-inventory.sh: auf einem per writeShellApplication
    # zusammengestellten PATH gibt es kein "bash".
    config_rev="$(eval "$DIAG_CONFIG_REV_CMD" 2>/dev/null)" || config_rev=""
  fi

  rev="$(unit_rev "$unit")" || rev=""

  # Fuer eine wieder gesunde Unit (state=ok) braucht der Empfaenger nur
  # "Vorfall erledigt" samt Zustand -- Journal/Unit-Datei/Fehlerzeile des
  # letzten (erfolgreichen) Laufs waeren nur Ballast.
  if [ "$state" = "failed" ]; then
    if [ -n "$invocation" ]; then
      journal="$(journalctl _SYSTEMD_INVOCATION_ID="$invocation" --no-pager \
        --output=cat --lines="$DIAG_JOURNAL_LINES" 2>/dev/null)" || journal=""
    fi
    if [ -n "$invocation" ] && [ -n "$journal" ]; then
      # error_norm NUR aus dem letzten Lauf -- siehe Kopfkommentar.
      line="$(printf '%s\n' "$journal" | redact_secrets | diag_pick_error_line)" || line=""
      if [ -n "$line" ]; then
        suffix=""
        if [ -n "$result" ]; then suffix=" | result=$result"; fi
        if [ -n "$exec_main_status" ]; then suffix="$suffix status=$exec_main_status"; fi
        error_norm="$(normalize_error "$line")$suffix"
        error_norm="$(diag_truncate_head "$DIAG_ERROR_NORM_MAX_BYTES" "$error_norm")" || true
      fi
    fi
    if [ -z "$journal" ]; then
      # Kein Journal zum letzten Lauf (keine InvocationID, rotiertes Journal,
      # Unit ohne eigene Ausgabe): Kontext trotzdem mitgeben, aber error_norm
      # bleibt leer -- aus einem lauf-uebergreifenden Journal laesst sich die
      # Ursache DIESES Fehlschlags nicht sauber ableiten.
      journal="$(journalctl -u "$unit" --no-pager --output=cat \
        --lines="$DIAG_JOURNAL_LINES" 2>/dev/null)" || journal=""
    fi
  fi

  # SCHWAERZEN VOR DEM KUERZEN, siehe Kopfkommentar.
  if [ -n "$journal" ]; then
    journal_red="$(printf '%s\n' "$journal" | redact_secrets)" || journal_red="$journal"
  fi
  if [ "$state" = "failed" ]; then
    unit_file_red="$(systemctl cat "$unit" 2>/dev/null | redact_secrets)" || unit_file_red=""
  fi
  status_red="$(printf '%s\n' "$props" | redact_secrets)" || status_red="$props"

  journal_tail="$(diag_truncate_tail "$DIAG_JOURNAL_MAX_BYTES" "$journal_red")" || truncated=true
  unit_file="$(diag_truncate_head "$DIAG_UNIT_FILE_MAX_BYTES" "$unit_file_red")" || truncated=true
  status_text="$(diag_truncate_head "$DIAG_STATUS_MAX_BYTES" "$status_red")" || truncated=true

  jq -n \
    --argjson schema "$DIAG_SCHEMA" \
    --arg state "$state" \
    --arg host "$DIAG_HOST" \
    --arg unit "$unit" \
    --arg unit_type "$unit_type" \
    --arg active_state "$active_state" \
    --arg sub_state "$sub_state" \
    --arg invocation_id "$invocation" \
    --arg failed_since "$failed_since" \
    --arg result "$result" \
    --arg exec_main_status "$exec_main_status" \
    --arg config_rev "$config_rev" \
    --arg unit_rev "$rev" \
    --arg error_norm "$error_norm" \
    --arg status_text "$status_text" \
    --arg journal_tail "$journal_tail" \
    --arg unit_file "$unit_file" \
    --argjson truncated "$truncated" \
    '{
      schema: $schema,
      state: $state,
      host: $host,
      unit: $unit,
      unit_type: $unit_type,
      active_state: $active_state,
      sub_state: $sub_state,
      invocation_id: $invocation_id,
      failed_since: $failed_since,
      result: $result,
      exec_main_status: (($exec_main_status | tonumber?) // null),
      config_rev: $config_rev,
      unit_rev: $unit_rev,
      error_norm: $error_norm,
      status_text: $status_text,
      journal_tail: $journal_tail,
      unit_file: $unit_file,
      truncated: $truncated
    }' || rc=$?
  return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  set -uo pipefail
  collect_diagnostics "$@"
fi
