#!/usr/bin/env bash
# =============================================================================
# host-inventory.sh -- hostneutrales Inventar-Skript fuer media (Flatcar) und
# G12 (NixOS), gemeinsame Schnittstelle aus zwei unabhaengig entstandenen
# Entwuerfen (vps-nixos modules/services/host-inventory.nix, mediaserver-
# stacks scripts/host-inventory.sh). Schreibt ein maschinenlesbares Inventar
# (host.json, SBOM per syft, Vuln-Scan per grype) nach OUTPUT_DIR/latest/,
# damit automatisierte CVE-Checks einen aktuellen Snapshot lesen koennen statt
# auf Doku zu raten. Details/Schema siehe README.md "Schnittstelle".
#
# ATOMAR: alles wird in einem Temp-Verzeichnis NEBEN latest/ (selbes
# Dateisystem, damit "mv" ein reines rename(2) ist) aufgebaut und erst am
# Ende eingehaengt -- ein Leser sieht nie einen halbfertigen Stand.
#
# TEILFEHLER-TOLERANT: jeder einzelne Scan-Schritt ist einzeln per if/||
# abgesichert und sammelt Probleme in note_error() statt das Skript per
# `set -e` abzubrechen -- status.json wird danach IMMER geschrieben und immer
# mit uebernommen, auch wenn der Exitcode am Ende != 0 ist. Fehlt dagegen ein
# hart benoetigtes Werkzeug komplett (REQUIRED_BINS), bricht das Skript VOR
# dem ersten Schreibzugriff ab -- siehe tests/ fuer beide Faelle.
#
# Funktionsdefinitionen sind bewusst von main() getrennt: tests/run-tests.sh
# sourced diese Datei, um einzelne Funktionen (summarize_vulns, detect_os,
# ...) ohne einen vollen Lauf zu testen -- main() laeuft nur, wenn das Skript
# direkt ausgefuehrt (nicht gesourced) wird, siehe Dateiende.
# =============================================================================
set -euo pipefail

OUTPUT_DIR="${OUTPUT_DIR:-/var/lib/host-inventory}"
GRYPE_CACHE_DIR="${GRYPE_CACHE_DIR:-/var/cache/grype}"
TOOL_MODE="${TOOL_MODE:-native}"
SYFT_IMAGE="${SYFT_IMAGE:-anchore/syft:v1.57.2}"
GRYPE_IMAGE="${GRYPE_IMAGE:-anchore/grype:v0.122.1}"
CONFIG_REV_CMD="${CONFIG_REV_CMD:-}"
CONTAINERS="${CONTAINERS:-auto}"
HOST_NAME="${HOST_NAME:-$(uname -n)}"
CONTAINER_MEMORY="${CONTAINER_MEMORY:-768m}"
OS_RELEASE_FILE="${OS_RELEASE_FILE:-/etc/os-release}"
FLATCAR_RELEASE_FILE="${FLATCAR_RELEASE_FILE:-/usr/share/flatcar/release}"
SCHEMA=1

log() { echo "host-inventory: $*" >&2; }

note_error() {
  printf '%s\n' "$1" >>"$ERRORS_FILE"
  log "FEHLER: $1"
}

# Wie note_error(), aber fuer Probleme, die den Lauf nicht ungueltig machen
# (z.B. config_rev: ein Metadatum, kein Scan-Ergebnis) -- landet in
# status.json unter "warnings" statt "errors" und zieht "ok" NICHT auf
# false, siehe README.md "Schnittstelle".
note_warning() {
  printf '%s\n' "$1" >>"$WARNINGS_FILE"
  log "WARNUNG: $1"
}

# --- OS-Erkennung -----------------------------------------------------------
# Setzt OS_ID (nixos|flatcar|<sonst /etc/os-release ID>), OS_NAME, OS_VERSION,
# OS_BUILD_ID, OS_EXTRA_JSON (Feldname->Wert, hostspezifische Zusatzfelder,
# in host.json unter os.extra -- Teil der Schnittstelle, aber bewusst als
# offenes Objekt statt eigener Top-Level-Keys, damit die Kern-Schnittstelle
# fuer beide Hosts identisch bleibt).
detect_os() {
  OS_ID="unknown"
  OS_NAME="unknown"
  OS_VERSION="unknown"
  OS_BUILD_ID=""
  OS_EXTRA_JSON="{}"
  if [ -f "$OS_RELEASE_FILE" ]; then
    # shellcheck disable=SC1090
    . "$OS_RELEASE_FILE"
    OS_ID="${ID:-unknown}"
    OS_NAME="${NAME:-unknown}"
    OS_VERSION="${VERSION_ID:-unknown}"
    OS_BUILD_ID="${BUILD_ID:-}"
  else
    note_error "os: $OS_RELEASE_FILE nicht lesbar."
  fi
  if [ "$OS_ID" = "flatcar" ] && [ -r "$FLATCAR_RELEASE_FILE" ]; then
    OS_EXTRA_JSON=$(grep -E '^[A-Z_]+=' "$FLATCAR_RELEASE_FILE" | jq -R -s '
      split("\n") | map(select(length>0) | split("=")) | map({(.[0]): (.[1:] | join("="))}) | add // {}
    ')
  fi
}

# --- Host-SBOM-Adapter: NixOS -----------------------------------------------
# Siehe README.md "Host-SBOM" fuer die Begruendung gegen den syft-Nix-
# Cataloger (findet Pakete nur als unmittelbare Scan-Root-Kinder bzw. muesste
# den gesamten, ueberwiegend GC-faehigen /nix/store durchsuchen). Stattdessen:
# nix-store -qR /run/current-system (nur die laufende Closure) + Nix' eigenes
# builtins.parseDrvName auf die Store-Pfad-Basenamen, manuell zu SPDX-JSON.
strip_nix_store_hash() {
  sed -E 's#^(/nix/store/)?[a-z0-9]{32}-##'
}

host_sbom_nixos() {
  local out_abs="$1"
  local names_json="$SCRATCH_DIR/closure-names.json"
  if ! nix-store -qR /run/current-system 2>/dev/null \
      | strip_nix_store_hash \
      | jq -R -s -c 'split("\n") | map(select(length > 0))' >"$names_json"; then
    note_error "nix-store -qR /run/current-system fehlgeschlagen, Host-SBOM uebersprungen."
    return 1
  fi
  local parsed_json
  if ! parsed_json="$(nix eval --impure --json --expr \
      "map builtins.parseDrvName (builtins.fromJSON (builtins.readFile \"$names_json\"))" 2>"$SCRATCH_DIR/nix-eval.err")"; then
    note_error "builtins.parseDrvName ueber die Closure fehlgeschlagen: $(tail -n1 "$SCRATCH_DIR/nix-eval.err" 2>/dev/null)"
    return 1
  fi
  jq -n --argjson pkgs "$parsed_json" --arg created "$GENERATED_AT" '
    {
      spdxVersion: "SPDX-2.3", dataLicense: "CC0-1.0", SPDXID: "SPDXRef-DOCUMENT",
      name: "host-system",
      documentNamespace: ("https://host-inventory.invalid/nixos-closure/" + $created),
      creationInfo: { creators: ["Tool: host-inventory (nix-store -qR + builtins.parseDrvName)"], created: $created },
      packages: [ $pkgs | to_entries[] | .value as $p | {
        name: $p.name, versionInfo: $p.version,
        SPDXID: ("SPDXRef-Package-" + (.key | tostring)),
        downloadLocation: "NOASSERTION", licenseConcluded: "NOASSERTION", copyrightText: "NOASSERTION"
      } ]
    }' >"$out_abs"
}

# --- Host-SBOM-Adapter: generisch (Flatcar + Fallback) ----------------------
# Flatcar hat keine Paketdatenbank (immutable, image-basiert, kein dpkg/rpm/
# apk unter /usr) -- syft gegen /usr liefert trotzdem brauchbare Treffer
# ueber den Kernel-Modul-Cataloger. Gleicher Adapter dient als Fallback fuer
# jede nicht explizit erkannte OS_ID.
host_sbom_generic_dir() {
  local out_rel="$1"
  syft_scan_dir "/usr" "$out_rel" "${OS_ID}-usr" "$OS_VERSION"
}

# --- syft/grype: native Binary oder gepinntes Docker-Image ------------------
syft_scan_image() {
  local image_ref="$1" out_rel="$2"
  if [ "$TOOL_MODE" = "docker" ]; then
    docker run --rm --memory="$CONTAINER_MEMORY" \
      -v /var/run/docker.sock:/var/run/docker.sock \
      -v "$TMP_DIR:/out" \
      -v "$TOOL_TMP_DIR:/scratch-tmp" -e TMPDIR=/scratch-tmp \
      "$SYFT_IMAGE" "docker:$image_ref" -o "spdx-json=/out/$out_rel" \
      >/dev/null 2>"$SCRATCH_DIR/syft.err"
  else
    syft scan "docker:$image_ref" -o "spdx-json=$TMP_DIR/$out_rel" \
      >/dev/null 2>"$SCRATCH_DIR/syft.err"
  fi
}

syft_scan_dir() {
  local host_dir="$1" out_rel="$2" source_name="$3" source_version="$4"
  if [ "$TOOL_MODE" = "docker" ]; then
    docker run --rm --memory="$CONTAINER_MEMORY" \
      -v "$host_dir:/mnt/scan:ro" \
      -v "$TMP_DIR:/out" \
      -v "$TOOL_TMP_DIR:/scratch-tmp" -e TMPDIR=/scratch-tmp \
      "$SYFT_IMAGE" "dir:/mnt/scan" --source-name "$source_name" --source-version "$source_version" \
      -o "spdx-json=/out/$out_rel" >/dev/null 2>"$SCRATCH_DIR/syft.err"
  else
    syft scan "dir:$host_dir" --source-name "$source_name" --source-version "$source_version" \
      -o "spdx-json=$TMP_DIR/$out_rel" >/dev/null 2>"$SCRATCH_DIR/syft.err"
  fi
}

run_grype() {
  local sbom_rel="$1" out_rel="$2"
  if [ "$TOOL_MODE" = "docker" ]; then
    docker run --rm --memory="$CONTAINER_MEMORY" \
      -e GRYPE_DB_CACHE_DIR=/cache \
      -v "$GRYPE_CACHE_DIR:/cache" \
      -v "$TMP_DIR:/out" \
      -v "$TOOL_TMP_DIR:/scratch-tmp" -e TMPDIR=/scratch-tmp \
      "$GRYPE_IMAGE" "sbom:/out/$sbom_rel" --add-cpes-if-none -o json --file "/out/$out_rel" \
      >/dev/null 2>"$SCRATCH_DIR/grype.err"
  else
    GRYPE_DB_CACHE_DIR="$GRYPE_CACHE_DIR" grype "sbom:$TMP_DIR/$sbom_rel" --add-cpes-if-none -o json --file "$TMP_DIR/$out_rel" \
      >/dev/null 2>"$SCRATCH_DIR/grype.err"
  fi
}

# Wandelt eine grype-JSON-Rohausgabe in die gemeinsame vulns.json-Teilmenge
# ({id, severity, cvss, package, installed_version, fixed_versions, source}).
summarize_vulns() {
  local raw_file="$1" source_label="$2" out_file="$3"
  jq --arg source "$source_label" '
    [.matches[]? | {
      id: .vulnerability.id,
      severity: (.vulnerability.severity // "Unknown"),
      cvss: ([.vulnerability.cvss[]?.metrics.baseScore] | sort | last // null),
      package: .artifact.name,
      installed_version: .artifact.version,
      fixed_versions: (.vulnerability.fix.versions // []),
      source: $source
    }]
  ' "$raw_file" >"$out_file"
}

# Lauschende Ports per ss -- Args: proto(tcp|udp) ss-Flag(tlnp|ulnp).
listening_entries() {
  local proto="$1" flag="$2"
  ss -H -"$flag" 2>/dev/null | while read -r _state _recvq _sendq local_addr _peer rest; do
    [ -z "$local_addr" ] && continue
    addr="${local_addr%:*}"
    port="${local_addr##*:}"
    proc=$(grep -oE '"[^"]+"' <<<"$rest" | head -n1 | tr -d '"')
    jq -cn --arg proto "$proto" --arg addr "$addr" --arg port "$port" --arg proc "${proc:-}" '
      {proto: $proto, addr: $addr, port: ($port | tonumber? // $port), process: (($proc | select(length>0)) // null)}
    '
  done
}

main() {
  case "$TOOL_MODE" in
    native|docker) ;;
    *) echo "host-inventory: TOOL_MODE muss 'native' oder 'docker' sein, nicht '$TOOL_MODE'." >&2; exit 1 ;;
  esac
  case "$CONTAINERS" in
    auto|docker|none) ;;
    *) echo "host-inventory: CONTAINERS muss 'auto', 'docker' oder 'none' sein, nicht '$CONTAINERS'." >&2; exit 1 ;;
  esac

  local required_bins="jq date awk git ss systemctl mktemp uname"
  if [ "$TOOL_MODE" = "native" ]; then
    required_bins="$required_bins syft grype"
  else
    required_bins="$required_bins docker"
  fi
  local bin
  for bin in $required_bins; do
    command -v "$bin" >/dev/null 2>&1 || { echo "host-inventory: '$bin' fehlt, Abbruch." >&2; exit 1; }
  done

  START_EPOCH=$(date -u +%s)
  GENERATED_AT=$(date -u +%Y-%m-%dT%H:%M:%SZ)

  mkdir -p "$OUTPUT_DIR" "$GRYPE_CACHE_DIR"
  WORK_DIR="$(mktemp -d "$OUTPUT_DIR/.work-XXXXXX")"
  ERRORS_FILE="$WORK_DIR/errors"
  WARNINGS_FILE="$WORK_DIR/warnings"
  : >"$ERRORS_FILE"
  : >"$WARNINGS_FILE"
  SCRATCH_DIR="$WORK_DIR/scratch"
  TOOL_TMP_DIR="$WORK_DIR/tool-tmp"
  mkdir -p "$SCRATCH_DIR" "$TOOL_TMP_DIR"
  trap 'rm -rf "$WORK_DIR"' EXIT
  # syft/grype (nativ wie im Docker-Modus) sollen niemals das geerbte/System-
  # TMPDIR (typischerweise /tmp-tmpfs) fuer eigene Temp-Dateien nutzen --
  # siehe Vorfall 05.12.2026 (volles Host-/tmp liess Autoheal eine halbe
  # Container-Flotte neu starten). Alles Temporaere liegt plattenbasiert
  # unter OUTPUT_DIR.
  export TMPDIR="$TOOL_TMP_DIR"

  TMP_DIR="$(mktemp -d "$OUTPUT_DIR/.tmp-XXXXXX")"
  mkdir -p "$TMP_DIR/sbom" "$TMP_DIR/grype"

  # --- 1. OS -----------------------------------------------------------------
  detect_os
  KERNEL=$(uname -r)
  UPTIME_S=$(awk '{print int($1)}' /proc/uptime 2>/dev/null || echo 0)

  # "eval" statt "bash -c": CONFIG_REV_CMD laeuft damit im aktuellen
  # Interpreter statt ein externes "bash" ueber PATH aufzuloesen -- auf G12
  # fehlte "bash" im von writeShellApplication zusammengestellten PATH
  # (nur die runtimeInputs-Pakete, "bash" ist dort nur die Shebang, kein
  # runtimeInput), wodurch CONFIG_REV_CMD mit "bash: command not found"
  # fehlschlug, aber wegen "2>/dev/null" unsichtbar blieb.
  CONFIG_REV=""
  if [ -n "$CONFIG_REV_CMD" ]; then
    CONFIG_REV=$(eval "$CONFIG_REV_CMD" 2>"$SCRATCH_DIR/config_rev.err") || true
  fi
  if [ -z "$CONFIG_REV" ] && [ -n "$CONFIG_REV_CMD" ]; then
    config_rev_reason=$(tail -n1 "$SCRATCH_DIR/config_rev.err" 2>/dev/null || true)
    note_warning "config_rev: CONFIG_REV_CMD ('$CONFIG_REV_CMD') lieferte keinen Wert${config_rev_reason:+: $config_rev_reason}."
  fi

  # --- 2. Laufende Container --------------------------------------------------
  # CONTAINERS steuert, wie hart ein fehlendes bzw. nicht erreichbares docker
  # gewertet wird -- auf einem Host ganz ohne Container-Runtime (z.B. ein
  # reiner Rechen-Host) ist "kein docker-Binary" der Normalzustand, kein
  # Teilausfall. CONTAINERS=docker erzwingt weiterhin das bisherige Verhalten
  # (fehlendes docker = Fehler) fuer Hosts, auf denen docker vorausgesetzt wird
  # (z.B. media) -- dort darf ein ploetzlich verschwundenes docker nicht
  # unbemerkt bleiben. Ein per CONTAINERS
  # erreichbarer, aber fehlschlagender Daemon ("docker info") bleibt in jedem
  # Modus (ausser "none") ein Fehler -- nur das Fehlen des Binaries wird unter
  # "auto" zur Warnung herabgestuft. CONTAINERS_COLLECTED landet additiv als
  # host.json.containers_collected, damit Konsumenten "erfasst" von
  # "uebersprungen" unterscheiden koennen, ohne den Typ des bestehenden
  # "containers"-Arrays zu aendern (siehe README.md "Schnittstelle").
  local containers_tsv="$SCRATCH_DIR/containers.tsv"
  : >"$SCRATCH_DIR/containers.ndjson"
  CONTAINERS_COLLECTED=0
  if [ "$CONTAINERS" = "none" ]; then
    :
  elif ! command -v docker >/dev/null 2>&1; then
    if [ "$CONTAINERS" = "auto" ]; then
      note_warning "containers: kein docker-Binary gefunden, Container-/Image-Inventar uebersprungen (CONTAINERS=auto)."
    else
      note_error "docker fehlt (CONTAINERS=docker), Container-/Image-Inventar uebersprungen."
    fi
  elif ! docker info >/dev/null 2>&1; then
    note_error "docker info fehlgeschlagen, Container-/Image-Inventar uebersprungen."
  else
    CONTAINERS_COLLECTED=1
    docker ps --format '{{.Names}}	{{.Image}}	{{.CreatedAt}}	{{.Status}}	{{.Ports}}' >"$containers_tsv" \
      || note_error "docker ps fehlgeschlagen."
    local c_name c_image c_created c_status c_ports
    while IFS=$'\t' read -r c_name c_image c_created c_status c_ports; do
      [ -z "$c_name" ] && continue
      jq -cn --arg name "$c_name" --arg image "$c_image" --arg created "$c_created" \
        --arg status "$c_status" --arg ports "$c_ports" '
        { name: $name, image: $image, created: $created, status: $status,
          ports: ($ports | select(length>0) // "" | split(", ") | map(select(length>0))) }
      ' >>"$SCRATCH_DIR/containers.ndjson"
    done <"$containers_tsv"
  fi
  jq -s '.' "$SCRATCH_DIR/containers.ndjson" >"$SCRATCH_DIR/containers.json"

  # --- 3. Eindeutige Images -> SBOM + grype -----------------------------------
  local -a images
  mapfile -t images < <(jq -r '.[].image' "$SCRATCH_DIR/containers.json" | sort -u)

  : >"$SCRATCH_DIR/images.ndjson"
  local -a vulns_parts=()

  local image safe_name sbom_rel grype_rel digest vulns_part
  for image in "${images[@]}"; do
    [ -z "$image" ] && continue
    safe_name=$(printf '%s' "$image" | tr '/:@' '_')
    sbom_rel="sbom/${safe_name}.spdx.json"
    grype_rel="grype/${safe_name}.json"
    digest=$(docker image inspect "$image" --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{end}}' 2>/dev/null || true)

    if syft_scan_image "$image" "$sbom_rel"; then
      jq -cn --arg ref "$image" --arg digest "$digest" --arg sbom "$sbom_rel" '
        {ref: $ref, digest: (($digest | select(length>0)) // null), sbom: $sbom}
      ' >>"$SCRATCH_DIR/images.ndjson"
      if run_grype "$sbom_rel" "$grype_rel"; then
        vulns_part="$SCRATCH_DIR/vulns-image-${safe_name}.json"
        summarize_vulns "$TMP_DIR/$grype_rel" "image:$image" "$vulns_part"
        vulns_parts+=("$vulns_part")
      else
        note_error "grype gegen Image $image fehlgeschlagen: $(tail -n1 "$SCRATCH_DIR/grype.err" 2>/dev/null)"
      fi
    else
      note_error "syft gegen Image $image fehlgeschlagen: $(tail -n1 "$SCRATCH_DIR/syft.err" 2>/dev/null)"
      jq -cn --arg ref "$image" --arg digest "$digest" '
        {ref: $ref, digest: (($digest | select(length>0)) // null), sbom: null}
      ' >>"$SCRATCH_DIR/images.ndjson"
    fi
  done
  jq -s '.' "$SCRATCH_DIR/images.ndjson" >"$SCRATCH_DIR/images.json"

  # --- 4. Host-SBOM (OS-abhaengiger Adapter) + grype --------------------------
  local host_sbom_rel="sbom/host.spdx.json"
  local host_grype_rel="grype/host.json"
  local host_sbom_ok=0
  case "$OS_ID" in
    nixos)
      if host_sbom_nixos "$TMP_DIR/$host_sbom_rel"; then host_sbom_ok=1; fi
      ;;
    *)
      if host_sbom_generic_dir "$host_sbom_rel"; then
        host_sbom_ok=1
      else
        note_error "syft gegen Host-Verzeichnis fehlgeschlagen: $(tail -n1 "$SCRATCH_DIR/syft.err" 2>/dev/null)"
      fi
      ;;
  esac
  if [ "$host_sbom_ok" -eq 1 ]; then
    if run_grype "$host_sbom_rel" "$host_grype_rel"; then
      vulns_part="$SCRATCH_DIR/vulns-host.json"
      summarize_vulns "$TMP_DIR/$host_grype_rel" "host" "$vulns_part"
      vulns_parts+=("$vulns_part")
    else
      note_error "grype gegen Host-SBOM fehlgeschlagen: $(tail -n1 "$SCRATCH_DIR/grype.err" 2>/dev/null)"
    fi
  fi

  # --- 5. vulnix (optionale zweite Quelle, nur NixOS + native, falls installiert) --
  # vulnix beendet sich laut eigener Konvention mit Exitcode 2, wenn es
  # (bekannte) Schwachstellen findet -- das ist ein regulaeres Ergebnis, kein
  # Fehler. NVD-Feed-Timeouts/-Fehler werden toleriert (note_error, kein
  # Abbruch) -- vulnix ist eine optionale Zusatzquelle, kein Teil der
  # Kern-Schnittstelle (siehe README.md "Schnittstelle").
  if [ "$OS_ID" = "nixos" ] && [ "$TOOL_MODE" = "native" ] && command -v vulnix >/dev/null 2>&1; then
    local vulnix_rc=0
    vulnix --system --json --cache-dir "$GRYPE_CACHE_DIR/../vulnix" >"$TMP_DIR/vulnix.json" 2>"$SCRATCH_DIR/vulnix.err" || vulnix_rc=$?
    if [ "$vulnix_rc" -ne 0 ] && [ "$vulnix_rc" -ne 2 ]; then
      note_error "vulnix fehlgeschlagen (Exitcode $vulnix_rc): $(tail -c 500 "$SCRATCH_DIR/vulnix.err" | tr '\n' ' ')"
      rm -f "$TMP_DIR/vulnix.json"
    fi
  fi

  # --- 6. vulns.json zusammenfassen -------------------------------------------
  if [ "${#vulns_parts[@]}" -gt 0 ]; then
    jq -s 'add' "${vulns_parts[@]}" >"$TMP_DIR/vulns.json"
  else
    echo "[]" >"$TMP_DIR/vulns.json"
  fi

  # --- 7. Lauschende Ports (ss) ------------------------------------------------
  { listening_entries "tcp" "tlnp"; listening_entries "udp" "ulnp"; } >"$SCRATCH_DIR/listening.ndjson" \
    || note_error "ss (lauschende Ports) fehlgeschlagen."
  jq -s '.' "$SCRATCH_DIR/listening.ndjson" >"$SCRATCH_DIR/listening.json"

  # --- 8. systemd-Units --------------------------------------------------------
  systemctl list-units --type=service --state=running --output=json 2>/dev/null | jq -c '[.[].unit]' \
    >"$SCRATCH_DIR/units-running.json" \
    || { echo "[]" >"$SCRATCH_DIR/units-running.json"; note_error "systemctl list-units (running) fehlgeschlagen."; }
  systemctl list-units --failed --output=json 2>/dev/null | jq -c '[.[].unit]' \
    >"$SCRATCH_DIR/units-failed.json" \
    || { echo "[]" >"$SCRATCH_DIR/units-failed.json"; note_error "systemctl list-units --failed fehlgeschlagen."; }
  systemctl list-timers --all --output=json 2>/dev/null | jq -c '
      [.[] | { unit, next: (if .next > 0 then (.next / 1000000 | floor | todate) else null end),
               last: (if .last > 0 then (.last / 1000000 | floor | todate) else null end) }]' \
    >"$SCRATCH_DIR/units-timers.json" \
    || { echo "[]" >"$SCRATCH_DIR/units-timers.json"; note_error "systemctl list-timers fehlgeschlagen."; }

  # --- 9. host.json zusammensetzen --------------------------------------------
  local containers_collected_json="false"
  [ "$CONTAINERS_COLLECTED" -eq 1 ] && containers_collected_json="true"
  jq -n \
    --argjson schema "$SCHEMA" \
    --arg host "$HOST_NAME" \
    --arg generated_at "$GENERATED_AT" \
    --arg os_name "$OS_NAME" \
    --arg os_version "$OS_VERSION" \
    --arg os_build_id "$OS_BUILD_ID" \
    --argjson os_extra "$OS_EXTRA_JSON" \
    --arg kernel "$KERNEL" \
    --argjson uptime_s "$UPTIME_S" \
    --arg config_rev "$CONFIG_REV" \
    --argjson containers_collected "$containers_collected_json" \
    --slurpfile units_running "$SCRATCH_DIR/units-running.json" \
    --slurpfile units_failed "$SCRATCH_DIR/units-failed.json" \
    --slurpfile units_timers "$SCRATCH_DIR/units-timers.json" \
    --slurpfile listening "$SCRATCH_DIR/listening.json" \
    --slurpfile containers "$SCRATCH_DIR/containers.json" \
    --slurpfile images "$SCRATCH_DIR/images.json" \
    '{
      schema: $schema,
      host: $host,
      generated_at: $generated_at,
      os: { name: $os_name, version: $os_version, build_id: $os_build_id, extra: $os_extra },
      kernel: $kernel,
      uptime_s: $uptime_s,
      config_rev: ($config_rev | select(length>0)) // null,
      units: { running: $units_running[0], failed: $units_failed[0], timers: $units_timers[0] },
      listening: $listening[0],
      containers: $containers[0],
      containers_collected: $containers_collected,
      images: $images[0]
    }' >"$TMP_DIR/host.json"

  # --- 10. status.json (immer schreiben, auch bei Teilfehlern) ----------------
  local end_epoch duration_s
  end_epoch=$(date -u +%s)
  duration_s=$((end_epoch - START_EPOCH))
  jq -n \
    --arg generated_at "$GENERATED_AT" \
    --argjson duration_s "$duration_s" \
    --rawfile errors_raw "$ERRORS_FILE" \
    --rawfile warnings_raw "$WARNINGS_FILE" \
    '($errors_raw | split("\n") | map(select(length>0))) as $errors
     | ($warnings_raw | split("\n") | map(select(length>0))) as $warnings
     | { ok: ($errors | length == 0), generated_at: $generated_at, duration_s: $duration_s, errors: $errors, warnings: $warnings }' \
    >"$TMP_DIR/status.json"

  # --- 11. Atomar einhaengen: previous <- latest, latest <- TMP_DIR ----------
  if [ -d "$OUTPUT_DIR/latest" ]; then
    rm -rf "$OUTPUT_DIR/previous"
    mv -T "$OUTPUT_DIR/latest" "$OUTPUT_DIR/previous"
  fi
  mv -T "$TMP_DIR" "$OUTPUT_DIR/latest"

  local ok
  ok=$(jq -r '.ok' "$OUTPUT_DIR/latest/status.json")
  log "fertig in ${duration_s}s, ok=$ok, $(wc -l <"$ERRORS_FILE") Fehler, $(wc -l <"$WARNINGS_FILE") Warnung(en), ${#images[@]} Image(s)."
  [ "$ok" = "true" ]
}

if [ "${BASH_SOURCE[0]}" = "${0}" ]; then
  main "$@"
fi
