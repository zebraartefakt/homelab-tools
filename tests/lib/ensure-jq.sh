#!/usr/bin/env bash
# =============================================================================
# tests/lib/ensure-jq.sh -- stellt ein natives jq auf PATH sicher, fuer alle
# Test-Runner hier (tests/run-tests.sh fuer das Inventar-Skript,
# tests/run-diagnose-tests.sh und tests/run-failed-units-watcher-tests.sh fuer
# den Watcher). Bewusst NICHT Teil der Skripte selbst -- die verlangen ein
# echtes jq auf PATH (host-inventory.sh sogar per REQUIRED_BINS).
#
# Fehlt jq in der Sandbox, wird einmalig ein statisches jq aus dem gepinnten
# jq-Docker-Image nach tests/.bin/ extrahiert (gitignored, bleibt lokal) --
# Docker wird dafuer nur beim allerersten Lauf in dieser Umgebung gebraucht,
# nicht fuer die Tests selbst.
#
# Erwartet TESTS_DIR (Verzeichnis tests/) als gesetzte Variable.
# =============================================================================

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
