# Paket "failed-units-watcher" -- Wrapper um
# watchers/failed-units-watcher.sh mit allen zur Laufzeit benoetigten
# Werkzeugen auf PATH.
{
  lib,
  writeShellApplication,
  writeTextFile,
  bash,
  coreutils,
  gawk,
  gnugrep,
  gnused,
  curl,
  jq,
  systemd,
}:
let
  # watchers/lib/diagnose.sh wird vom Watcher als EIGENER Prozess gestartet
  # (eigenes Zeitlimit, siehe "HOOK-VERTRAG" im Watcher-Skript) und liegt
  # deshalb als eigene Datei im Store. Der Default des Skripts ("lib/
  # diagnose.sh neben mir") traegt hier nicht: writeShellApplication legt den
  # Watcher als EINZELNE Datei im Store ab, neben der es kein lib/ gibt --
  # darum wird DIAGNOSE_LIB unten fest auf diesen Store-Pfad gesetzt (eine
  # von aussen gesetzte Variable gewinnt weiterhin, fuer Tests/Sonderfaelle).
  #
  # Bewusst writeTextFile statt writeShellApplication: diagnose.sh erbt den
  # PATH des Watchers (runtimeInputs unten decken jq/sed/grep/systemd/
  # coreutils mit ab) und soll NICHT unter "set -e" laufen -- es sammelt
  # bewusst teilfehler-tolerant ein (fehlendes Journal, unlesbare
  # Unit-Definition: Feld bleibt leer, Paket wird trotzdem fertig).
  diagnoseLib = writeTextFile {
    name = "failed-units-watcher-diagnose.sh";
    text = builtins.readFile ../watchers/lib/diagnose.sh;
    executable = true;
  };
in
writeShellApplication {
  name = "failed-units-watcher";
  runtimeInputs = [
    bash
    coreutils
    gawk
    gnugrep
    gnused
    curl
    jq
    systemd
  ];
  text = ''
    DIAGNOSE_LIB="''${DIAGNOSE_LIB:-${diagnoseLib}}"
    export DIAGNOSE_LIB
  ''
  + builtins.readFile ../watchers/failed-units-watcher.sh;
  meta = with lib; {
    description = "Hostneutraler Watcher fuer neu fehlgeschlagene systemd-Units (ntfy-Alert, optionaler Alert-Hook mit Diagnosepaket)";
    license = licenses.mit;
    platforms = platforms.linux;
  };
}
