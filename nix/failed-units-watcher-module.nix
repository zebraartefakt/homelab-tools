# nixosModules.failed-units-watcher -- Service+Timer um
# watchers/failed-units-watcher.sh, portiert aus der urspruenglich
# G12-eigenen Kopie (vps-nixos modules/services/failed-units-watcher.nix)
# auf ein Optionen-Interface, analog zu nix/host-inventory-module.nix.
# Verhalten (InvocationID-Tracking, Zwei-Laeufe-Bestaetigung, 24h-Reminder,
# Selbstbezueglichkeit) 1:1 erhalten -- siehe Kommentare in
# watchers/failed-units-watcher.sh fuer die Herleitung.
#
# AUSNAHME VOM "EIN DIENST = EIN MODUL"-PRINZIP (vps-nixos CLAUDE.md): dies
# ist wie host-inventory.nix dort ein reines Wartungs-Timer-Modul -- kein
# eigener Dienst mit Traefik-Route/Backup-Job.
#
# Der G12-spezifische claude-runner-Alert-Job (Triage-Skill, Token/Health-
# Check gegen den Runner) ist NICHT Teil dieses Moduls -- er haengt an
# G12-eigener Infrastruktur (sops-Secret, Runner-URL, unit-triage-Skill) und
# wird stattdessen ueber die optionale Option "alertHookCommand" eingehaengt
# (siehe dort), die der jeweilige Host selbst bereitstellt.
{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.failed-units-watcher;
in
{
  options.services.failed-units-watcher = {
    enable = lib.mkEnableOption "Alarmierung bei neu fehlgeschlagenen systemd-Units (ntfy)";

    package = lib.mkOption {
      type = lib.types.package;
      default = pkgs.callPackage ./failed-units-watcher-package.nix { };
      defaultText = lib.literalExpression "pkgs.callPackage ./failed-units-watcher-package.nix { }";
      description = "Zu verwendendes failed-units-watcher-Paket.";
    };

    schedule = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "*-*-* *:0/5:00" ];
      description = "OnCalendar-Ausdruecke fuer systemd.timers.failed-units-watcher (Pruefintervall -- G12-Default: alle 5 Minuten).";
    };

    stateDir = lib.mkOption {
      type = lib.types.str;
      default = "/var/lib/failed-units-watcher";
      description = ''
        STATE_DIR -- State-Dateien fuer InvocationID-/Reminder-Tracking
        (last-known-failed.txt, pending-failed.txt). Bei Default wird das
        Verzeichnis automatisch per StateDirectory angelegt; bei einem
        abweichenden Pfad muss der Aufrufer selbst fuer Anlegen/Rechte sorgen.
      '';
    };

    reminderAfterSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 24 * 3600;
      description = ''
        REMIND_AFTER_SECONDS -- nach dieser Zeit wird eine durchgehend (mit
        unveraenderter InvocationID) fehlgeschlagene, bereits bestaetigte
        Unit erneut gemeldet. G12-Default: 24 Stunden.
      '';
    };

    hostLabel = lib.mkOption {
      type = lib.types.str;
      default = config.networking.hostName;
      defaultText = lib.literalExpression "config.networking.hostName";
      description = "HOST_LABEL -- Bezeichner dieses Hosts in ntfy-Titel/-Nachricht.";
    };

    ntfy = {
      url = lib.mkOption {
        type = lib.types.str;
        example = "http://media.allosaurus-bonito.ts.net:8880";
        description = "NTFY_URL -- Basis-URL des ntfy-Servers (ohne Topic-Pfad).";
      };
      user = lib.mkOption {
        type = lib.types.str;
        default = "homelab-alerts";
        description = "NTFY_USER.";
      };
      topic = lib.mkOption {
        type = lib.types.str;
        default = "homelab-alerts";
        description = "NTFY_TOPIC.";
      };
      passwordFile = lib.mkOption {
        type = lib.types.str;
        example = lib.literalExpression ''config.sops.secrets."ntfy/password".path'';
        description = ''
          NTFY_PASSWORD_FILE -- Pfad zu einer zur Laufzeit lesbaren Datei mit
          dem ntfy-Passwort (z.B. ein sops-Secret-Pfad). Bewusst ein
          Laufzeit-Dateipfad (Typ str, nicht path) -- die Datei muss beim
          Nix-Evaluieren nicht existieren. Das Passwort selbst gehoert NICHT
          in dieses Repo/diese Option, siehe CLAUDE.md "Keine Secrets".
        '';
      };
    };

    alertHookCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "/run/current-system/sw/bin/g12-unit-triage-hook";
      description = ''
        ALERT_HOOK_CMD -- optionales, ausfuehrbares Skript (kein Shell-
        Snippet mit Leerzeichen-getrennten Argumenten), das fuer jede neu
        bestaetigte fehlgeschlagene Unit als "<cmd> <unit>" aufgerufen wird
        (z.B. um wie auf G12 einen claude-runner-Triage-Job anzustossen).
        stdout+stderr landen als Notiz in der ntfy-Nachricht; ein
        Fehlschlag/Exit!=0 verhindert die ntfy-Meldung selbst NIE. Ohne Hook
        (Default, z.B. auf llm) entfaellt der entsprechende Abschnitt in der
        Nachricht komplett.

        Zusaetzlich bekommt der Hook das Diagnosepaket der Unit auf STDIN
        (JSON, siehe README.md "Diagnosepaket"). stdin ist dabei eine DATEI,
        keine Pipe -- ein Hook, der stdin gar nicht liest, kann dadurch
        weder blockieren noch an SIGPIPE scheitern und braucht keine
        Aenderung.
      '';
    };

    alertHookTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 20;
      description = ''
        ALERT_HOOK_TIMEOUT_SECONDS -- Zeitlimit je Hook-Aufruf. Die erste
        ntfy-Meldung darf nie davon abhaengen, dass ein Hook zurueckkommt
        (z.B. ein nicht erreichbarer Runner, der in einen TCP-Timeout
        laeuft): nach Ablauf wird der Hook abgebrochen und sein Zeitlimit
        als Notizzeile in die Nachricht geschrieben.
      '';
    };

    alertHookNoteMaxBytes = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 2000;
      description = ''
        ALERT_HOOK_NOTE_MAX_BYTES -- Obergrenze fuer die Notizzeile EINES
        Hooks in der ntfy-Nachricht. Daruber hinaus wird die Hook-Ausgabe
        gekuerzt (Anfang behalten, Hinweis angehaengt): ein gespraechiger
        oder Amok laufender Hook soll die Nachricht nicht so aufblaehen,
        dass ntfy sie ablehnt und damit genau die Meldung verloren geht, um
        die es geht. Das Zeitlimit allein genuegt dafuer nicht -- in 20
        Sekunden passen Megabytes Text. 0 schaltet das Kuerzen ab.
      '';
    };

    alertHookRecovery = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        ALERT_HOOK_RECOVERY -- ruft den Alert-Hook auch fuer wieder erholte
        Units auf (Diagnosepaket mit "state": "ok" auf stdin, siehe
        README.md "Diagnosepaket"), damit der Empfaenger einen Vorfall als
        erledigt verbuchen kann.

        Default bewusst AUS: ein Hook, der stdin nicht liest, sieht in
        beiden Faellen nur "<cmd> <unit>" und wuerde fuer eine wieder
        gesunde Unit einen Triage-Job starten. Erst einschalten, wenn der
        Hook des Hosts den "state" auswertet. Die ok-Aufrufe landen nur im
        Journal, nie in einer ntfy-Nachricht, und koennen sich bei einem
        fehlgeschlagenen ntfy-Push wiederholen ("mindestens einmal") --
        der Empfaenger muss sie idempotent behandeln.
      '';
    };

    diagnosticsTimeoutSeconds = lib.mkOption {
      type = lib.types.ints.positive;
      default = 15;
      description = ''
        DIAG_TIMEOUT_SECONDS -- Zeitlimit fuers Einsammeln des
        Diagnosepakets (watchers/lib/diagnose.sh, laeuft als eigener
        Prozess). Danach gilt das Paket als nicht ermittelbar: der Hook
        wird mit leerem stdin aufgerufen und der Grund landet als
        Notizzeile in der Nachricht.
      '';
    };

    configRevCommand = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "git -C /etc/nixos rev-parse --short HEAD";
      description = ''
        CONFIG_REV_CMD -- Shell-Befehl, dessen stdout als "config_rev" ins
        Diagnosepaket geht (gleiche Konvention wie bei
        services.host-inventory). Liefert er nichts, bleibt das Feld leer --
        das ist kein Fehler. Hinweis: config_rev ist die Revision des ganzen
        Repos und aendert sich auch bei reinen Doku-Commits; ob sich am
        Dienst selbst etwas geaendert hat, beantwortet "unit_rev" im Paket.
      '';
    };

    networkDependencies = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ "network-online.target" ];
      example = [
        "tailscaled.service"
        "network-online.target"
      ];
      description = ''
        Zusaetzliche systemd-Units in "after"/"wants" -- z.B.
        "tailscaled.service", wenn der ntfy-Server (wie bei G12) nur ueber
        das Tailnet erreichbar ist.
      '';
    };

    extraEnv = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      description = "Zusaetzliche/ueberschreibende Umgebungsvariablen fuer failed-units-watcher.sh.";
    };
  };

  config = lib.mkIf cfg.enable {
    systemd.services.failed-units-watcher = {
      description = "Neue fehlgeschlagene systemd-Units erkennen und per ntfy melden";
      after = cfg.networkDependencies;
      wants = cfg.networkDependencies;
      # "environment"-Attrset statt handgebauter "Environment"-Zeilen:
      # NixOS quotet jeden Wert hier selbst korrekt -- siehe Begruendung in
      # nix/host-inventory-module.nix (CONFIG_REV_CMD-Kommentar).
      environment =
        {
          NTFY_URL = cfg.ntfy.url;
          NTFY_USER = cfg.ntfy.user;
          NTFY_TOPIC = cfg.ntfy.topic;
          NTFY_PASSWORD_FILE = cfg.ntfy.passwordFile;
          STATE_DIR = cfg.stateDir;
          REMIND_AFTER_SECONDS = toString cfg.reminderAfterSeconds;
          HOST_LABEL = cfg.hostLabel;
          ALERT_HOOK_TIMEOUT_SECONDS = toString cfg.alertHookTimeoutSeconds;
          ALERT_HOOK_NOTE_MAX_BYTES = toString cfg.alertHookNoteMaxBytes;
          ALERT_HOOK_RECOVERY = if cfg.alertHookRecovery then "1" else "0";
          DIAG_TIMEOUT_SECONDS = toString cfg.diagnosticsTimeoutSeconds;
        }
        // lib.optionalAttrs (cfg.alertHookCommand != null) {
          ALERT_HOOK_CMD = cfg.alertHookCommand;
        }
        // lib.optionalAttrs (cfg.configRevCommand != null) {
          CONFIG_REV_CMD = cfg.configRevCommand;
        }
        // cfg.extraEnv;
      serviceConfig = {
        # Type=oneshot: KEIN Restart=/RestartSec= (systemd verweigert das
        # auf oneshot-Units) -- der naechste Timer-Tick ist Retry genug,
        # siehe Skript-Kommentar "SELBSTBEZUEGLICHKEIT".
        Type = "oneshot";
        StateDirectory = "failed-units-watcher";
        ExecStart = "${lib.getExe cfg.package}";
      };
    };

    systemd.timers.failed-units-watcher = {
      description = "Timer fuer failed-units-watcher.service";
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = cfg.schedule;
        Persistent = true;
      };
    };
  };
}
