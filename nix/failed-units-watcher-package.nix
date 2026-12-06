# Paket "failed-units-watcher" -- Wrapper um
# watchers/failed-units-watcher.sh mit allen zur Laufzeit benoetigten
# Werkzeugen auf PATH.
{
  lib,
  writeShellApplication,
  coreutils,
  gawk,
  curl,
  systemd,
}:
writeShellApplication {
  name = "failed-units-watcher";
  runtimeInputs = [
    coreutils
    gawk
    curl
    systemd
  ];
  text = builtins.readFile ../watchers/failed-units-watcher.sh;
  meta = with lib; {
    description = "Hostneutraler Watcher fuer neu fehlgeschlagene systemd-Units (ntfy-Alert, optionaler Alert-Hook)";
    license = licenses.mit;
    platforms = platforms.linux;
  };
}
