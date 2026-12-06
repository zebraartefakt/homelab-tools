# nixosTest fuer nixosModules.failed-units-watcher -- prueft die
# Nix-Modul-Verdrahtung selbst (Optionen -> systemd-Service/-Timer/
# StateDirectory/Environment), NICHT die Erkennungslogik im Detail (dafuer
# gibt es tests/run-failed-units-watcher-tests.sh ohne VM-Overhead). Der
# ntfy-Endpunkt ist absichtlich unerreichbar (127.0.0.1:9999, "connection
# refused" statt Timeout) -- der Service darf dabei trotzdem fehlerfrei bis
# zum erwarteten Exitcode 1 (ntfy-Push fehlgeschlagen) durchlaufen, siehe
# Skript-Kommentar "SELBSTBEZUEGLICHKEIT".
{ pkgs, failedUnitsWatcherModule }:
pkgs.testers.runNixOSTest {
  name = "failed-units-watcher";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ failedUnitsWatcherModule ];

      systemd.services.always-fails = {
        description = "Testfixture: eine Unit, die immer fehlschlaegt";
        serviceConfig = {
          Type = "oneshot";
          ExecStart = "${pkgs.coreutils}/bin/false";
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
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    # Erster Lauf: "always-fails" ist neu -> landet nur in pending-failed.txt,
    # kein ntfy-Versuch, Service-Exitcode 0 (Zwei-Laeufe-Bestaetigung).
    machine.systemctl("start always-fails.service || true")
    # "systemctl is-failed" gibt Exitcode 0 zurueck, WENN die Unit failed
    # ist (invertierte Logik) -- hier also succeed(), nicht fail().
    machine.succeed("systemctl is-failed always-fails.service")
    machine.succeed("systemctl start failed-units-watcher.service")
    pending = machine.succeed(
        "cat /var/lib/failed-units-watcher/pending-failed.txt"
    )
    assert "always-fails.service" in pending, f"pending-failed.txt: {pending}"
    state = machine.succeed(
        "cat /var/lib/failed-units-watcher/last-known-failed.txt"
    )
    assert state.strip() == "", f"last-known-failed.txt sollte noch leer sein: {state}"

    # Zweiter Lauf: weiterhin dieselbe InvocationID failed -> jetzt
    # bestaetigt, ntfy-Push schlaegt gegen den unerreichbaren Endpunkt fehl
    # (erwarteter Exitcode 1), State bleibt dabei bewusst unveraendert.
    machine.fail("systemctl start failed-units-watcher.service")
    pending_after = machine.succeed(
        "cat /var/lib/failed-units-watcher/pending-failed.txt"
    )
    assert "always-fails.service" in pending_after, f"pending-failed.txt nach fehlgeschlagenem ntfy-Push sollte unveraendert bleiben: {pending_after}"
  '';
}
