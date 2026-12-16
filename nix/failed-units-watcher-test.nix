# nixosTest fuer nixosModules.failed-units-watcher -- prueft die
# Nix-Modul-Verdrahtung selbst (Optionen -> systemd-Service/-Timer/
# StateDirectory/Environment) und, als einziger Ort, das Zusammenspiel von
# Paket und Diagnosepaket im Store (DIAGNOSE_LIB + jq/sed/grep auf dem per
# runtimeInputs gebauten PATH, echtes journalctl/systemctl) -- NICHT die
# Erkennungs-/Normalisierungslogik im Detail (dafuer gibt es
# tests/run-failed-units-watcher-tests.sh und tests/run-diagnose-tests.sh
# ohne VM-Overhead). Der ntfy-Endpunkt ist absichtlich unerreichbar
# (127.0.0.1:9999, "connection refused" statt Timeout) -- der Service darf
# dabei trotzdem fehlerfrei bis zum erwarteten Exitcode 1 (ntfy-Push
# fehlgeschlagen) durchlaufen, siehe Skript-Kommentar
# "SELBSTBEZUEGLICHKEIT".
{ pkgs, failedUnitsWatcherModule }:
let
  # Testfixture-Hook: legt das Diagnosepaket, das er auf stdin bekommt, zum
  # Nachsehen ab. Absolute Pfade statt PATH-Annahmen -- ein Hook ist ein
  # fremdes Skript, das nichts vom PATH des Watchers wissen muss.
  alertHook = pkgs.writeShellScript "failed-units-watcher-test-hook" ''
    ${pkgs.coreutils}/bin/mkdir -p /var/lib/fuw-test
    ${pkgs.coreutils}/bin/cat > "/var/lib/fuw-test/pkg-$1.json"
    echo "Testfixture-Hook lief fuer $1"
  '';

  # Dienst, der wie ein echter Fehlschlag aussieht: eigene Fehlermeldung ins
  # Journal (daraus muss error_norm entstehen) und Exit 1.
  alwaysFailsRun = pkgs.writeShellScript "always-fails-run" ''
    echo "always-fails: error: cannot open config: no such file or directory" >&2
    exit 1
  '';
in
pkgs.testers.runNixOSTest {
  name = "failed-units-watcher";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ failedUnitsWatcherModule ];

      environment.systemPackages = [ pkgs.jq ];

      systemd.services.always-fails = {
        description = "Testfixture: eine Unit, die immer fehlschlaegt";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${alwaysFailsRun}";
        };
      };

      services.failed-units-watcher = {
        enable = true;
        # Default-"schedule" bleibt gesetzt (Timer wird nie abgewartet, der
        # Test triggert den Service direkt) -- eine leere Liste fuehrt zu
        # einer ungueltigen "OnCalendar="-Zeile ("bad unit file setting").
        ntfy = {
          url = "http://127.0.0.1:9999";
          passwordFile = toString (pkgs.writeText "ntfy-password-test-fixture" "test-ntfy-password");
        };
        alertHookCommand = toString alertHook;
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # Erster Lauf: "always-fails" ist neu -> landet nur in pending-failed.txt,
    # kein ntfy-Versuch, kein Hook-Aufruf, Service-Exitcode 0
    # (Zwei-Laeufe-Bestaetigung).
    machine.systemctl("start always-fails.service || true")
    # "systemctl is-failed" gibt Exitcode 0 zurueck, WENN die Unit failed
    # ist (invertierte Logik) -- hier also succeed(), nicht fail().
    machine.succeed("systemctl is-failed always-fails.service")
    # Journal des Laufs festschreiben, damit journalctl
    # _SYSTEMD_INVOCATION_ID= die Fehlerzeile sicher sieht.
    machine.succeed("journalctl --sync || true")
    machine.succeed("systemctl start failed-units-watcher.service")
    pending = machine.succeed(
        "cat /var/lib/failed-units-watcher/pending-failed.txt"
    )
    assert "always-fails.service" in pending, f"pending-failed.txt: {pending}"
    state = machine.succeed(
        "cat /var/lib/failed-units-watcher/last-known-failed.txt"
    )
    assert state.strip() == "", f"last-known-failed.txt sollte noch leer sein: {state}"
    machine.fail("test -e /var/lib/fuw-test/pkg-always-fails.service.json")

    # Zweiter Lauf: weiterhin dieselbe InvocationID failed -> jetzt
    # bestaetigt, Hook laeuft (und bekommt das Diagnosepaket auf stdin),
    # ntfy-Push schlaegt gegen den unerreichbaren Endpunkt fehl (erwarteter
    # Exitcode 1), State bleibt dabei bewusst unveraendert.
    machine.fail("systemctl start failed-units-watcher.service")
    pending_after = machine.succeed(
        "cat /var/lib/failed-units-watcher/pending-failed.txt"
    )
    assert "always-fails.service" in pending_after, f"pending-failed.txt nach fehlgeschlagenem ntfy-Push sollte unveraendert bleiben: {pending_after}"

    # Diagnosepaket: entsteht nur, wenn DIAGNOSE_LIB im Paket korrekt
    # verdrahtet ist und jq/sed/grep/journalctl auf dem PATH des Service
    # liegen (runtimeInputs).
    pkg = "/var/lib/fuw-test/pkg-always-fails.service.json"
    machine.succeed(f"test -s {pkg}")
    assert machine.succeed(f"jq -r .unit {pkg}").strip() == "always-fails.service"
    assert machine.succeed(f"jq -r .state {pkg}").strip() == "failed"
    assert machine.succeed(f"jq -r .result {pkg}").strip() == "exit-code"
    assert machine.succeed(f"jq -r '.exec_main_status|tostring' {pkg}").strip() == "1"
    unit_rev = machine.succeed(f"jq -r .unit_rev {pkg}").strip()
    assert len(unit_rev) == 12, f"unit_rev sollte 12 Hexzeichen sein: {unit_rev}"
    error_norm = machine.succeed(f"jq -r .error_norm {pkg}").strip()
    assert "cannot open config" in error_norm, f"error_norm sollte die Fehlerzeile des Dienstes enthalten: {error_norm}"
    assert "result=exit-code status=1" in error_norm, f"error_norm sollte Result+Exit-Code nennen: {error_norm}"

    # Das Scratch-Verzeichnis des Diagnosepakets liegt unter STATE_DIR (nicht
    # /tmp) und ist nach dem Lauf wieder weg (EXIT-Trap).
    leftovers = machine.succeed(
        "find /var/lib/failed-units-watcher -maxdepth 1 -name '.diag-*' | wc -l"
    )
    assert leftovers.strip() == "0", f"Scratch-Verzeichnisse blieben liegen: {leftovers}"
  '';
}
