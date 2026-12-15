# nixosModules.host-inventory -- Service+Timer fuer das hostneutrale
# inventory/host-inventory.sh-Skript. Basis: der urspruengliche G12-Entwurf
# (vps-nixos modules/services/host-inventory.nix), auf ein Optionen-
# Interface umgestellt und auf das in diesem Repo gepflegte Skript
# umgestellt (kein inline-Bash mehr im Modul selbst).
#
# AUSNAHME VOM "EIN DIENST = EIN MODUL"-PRINZIP (vps-nixos CLAUDE.md): dies
# ist wie failed-units-watcher.nix dort ein reines Wartungs-Timer-Modul --
# kein eigener Dienst mit Traefik-Route/Backup-Job.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.host-inventory;
in
{
  options.services.host-inventory = {
    enable = lib.mkEnableOption "maschinenlesbares Host-Inventar (SBOM + grype Vuln-Scan)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./host-inventory-package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./host-inventory-package.nix { }";
      description = "Zu verwendendes host-inventory-Paket.";
    };

    schedule = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [
        "*-*-* 07:30:00 Europe/Berlin"
        "*-*-* 19:30:00 Europe/Berlin"
      ];
      description = "OnCalendar-Ausdruecke fuer systemd.timers.host-inventory.";
    };

    outputDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/host-inventory";
      description = "OUTPUT_DIR -- Ziel fuer latest/previous (siehe README.md Schnittstelle).";
    };

    grypeCacheDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/cache/grype";
      description = "GRYPE_CACHE_DIR -- persistenter grype-DB-Cache (nie /tmp).";
    };

    configRevCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "git -C /opt/vps-nixos rev-parse HEAD";
      description = "CONFIG_REV_CMD -- Befehl, dessen Ausgabe als config_rev in host.json landet.";
    };

    containers = lib.mkOption {
      type = lib.types.enum [
        "auto"
        "docker"
        "none"
      ];
      default = "auto";
      description = ''
        CONTAINERS -- wie hart ein fehlendes/nicht erreichbares docker
        gewertet wird. "auto": fehlendes docker-Binary ist auf einem Host
        ganz ohne Container-Runtime der Normalzustand (Warnung statt
        Fehler), ein erreichbares, aber kaputtes docker bleibt ein Fehler.
        "docker": fehlendes/kaputtes docker ist immer ein Fehler (fuer
        Hosts, auf denen docker vorausgesetzt wird). "none": Container-/
        Image-Inventar wird ganz uebersprungen, ohne Warnung.
      '';
    };

    extraEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        HOST_NAME = "g12";
      };
      description = "Zusaetzliche/ueberschreibende Umgebungsvariablen fuer host-inventory.sh.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.host-inventory = {
      description = "Maschinenlesbares Host-Inventar (SBOM + grype Vuln-Scan)";
      after = [
        "network-online.target"
        "docker.service"
      ];
      wants = [ "network-online.target" ];
      # "environment" statt handgebauter "Environment"-Zeilen in serviceConfig:
      # NixOS quotet jeden Wert hier selbst korrekt (ueber toJSON, siehe
      # nixos/lib/systemd-lib.nix) -- ein CONFIG_REV_CMD mit Leerzeichen (z.B.
      # "git -C /opt/vps-nixos rev-parse HEAD") wuerde als per String-
      # Interpolation zusammengebaute "Environment"-Listenzeile von systemd
      # am Leerzeichen in mehrere Variablen zerschnitten statt als ein Wert
      # uebernommen.
      environment =
        {
          OUTPUT_DIR = cfg.outputDir;
          GRYPE_CACHE_DIR = cfg.grypeCacheDir;
          TOOL_MODE = "native";
          CONTAINERS = cfg.containers;
        }
        // lib.optionalAttrs (cfg.configRevCommand != null) {
          CONFIG_REV_CMD = cfg.configRevCommand;
        }
        // cfg.extraEnv;
      serviceConfig = {
        Type = "oneshot";
        StateDirectory = "host-inventory";
        CacheDirectory = "grype";
        # kein User= -- braucht root-Sicht auf alle systemd-Units, alle
        # Docker-Container und /nix/store (analog failed-units-watcher.nix).
        Nice = 19;
        IOSchedulingClass = "idle";
        MemoryMax = "2G";
        TimeoutStartSec = "30min";
        ExecStart = "${lib.getExe cfg.package}";
      };
    };

    systemd.timers.host-inventory = {
      description = "Timer fuer host-inventory.service";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
        RandomizedDelaySec = "5min";
      };
    };
  };
}
