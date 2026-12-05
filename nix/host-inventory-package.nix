# Paket "host-inventory" -- Wrapper um inventory/host-inventory.sh mit allen
# zur Laufzeit benoetigten Werkzeugen auf PATH (siehe REQUIRED_BINS im
# Skript). "syft"/"grype" werden hier als native Binaries bereitgestellt
# (TOOL_MODE=native, der NixOS-Pfad) -- fuer TOOL_MODE=docker (Flatcar)
# werden sie stattdessen als gepinnte Docker-Images zur Laufzeit geladen,
# siehe flatcar/README.md.
{
  lib,
  writeShellApplication,
  syft,
  grype,
  jq,
  coreutils,
  gnugrep,
  gnused,
  gawk,
  iproute2,
  systemd,
  docker,
  git,
  nix,
}:
writeShellApplication {
  name = "host-inventory";
  runtimeInputs = [
    syft
    grype
    jq
    coreutils
    gnugrep
    gnused
    gawk
    iproute2
    systemd
    docker
    git
    nix
  ];
  text = builtins.readFile ../inventory/host-inventory.sh;
  meta = with lib; {
    description = "Hostneutrales Inventar-Skript (SBOM + grype Vuln-Scan) fuer media und G12";
    license = licenses.mit;
    platforms = platforms.linux;
  };
}
