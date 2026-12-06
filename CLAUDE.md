# homelab-tools

Kanonischer Ort für hostneutrale Bausteine, die `media` (Flatcar,
mediaserver-stacks) und `G12` (NixOS, vps-nixos) beide brauchen. Konsumiert
als Flake-Input (NixOS) bzw. Vendor-Checkout/Submodul (Flatcar) -- siehe
README.md.

Aktuelle Bausteine (siehe README.md "Gemeinsame Bausteine" für die volle
Tabelle): Host-Inventar (`inventory/host-inventory.sh`) und
failed-units-watcher (`watchers/failed-units-watcher.sh`,
`nixosModules.failed-units-watcher`). Host-/Runner-spezifische Logik (z.B.
G12s claude-runner-Triage-Job) gehört NICHT in diese Bausteine selbst,
sondern wird -- wo nötig -- über eine optionale Hook-Option angebunden
(siehe `alertHookCommand` bei failed-units-watcher).

## Regeln

- **Hostneutral bleiben.** Alles Host-/OS-Spezifische gehört in klar
  benannte, einzeln austauschbare Funktionen (siehe `detect_os`,
  `host_sbom_nixos`, `host_sbom_generic_dir` in `inventory/host-inventory.sh`)
  -- nie in Verzweigungen, die quer durch den sonst gemeinsamen Code
  gestreut sind. Ein neuer dritter Host darf nur neue Funktionen brauchen,
  keine Aenderung an bestehenden, hostneutralen Stellen.
- **Keine Secrets in diesem Repo.** Es ist oeffentlich/geteilt zwischen
  beiden Host-Repos -- keine Tokens, Keys, Passwoerter, auch nicht in
  Test-Fixtures oder Kommentaren.
- **Nie nach `/tmp` oder `/dev/shm` schreiben**, weder im Skript selbst noch
  in Tests/Tooling hier. Caches/Scratch gehoeren auf einen konfigurierbaren,
  plattenbasierten Pfad (`OUTPUT_DIR`, `GRYPE_CACHE_DIR`, o.ae.) -- siehe
  Vorfall 05.12.2026 in den Host-Repos (volles Host-`/tmp`-tmpfs liess
  Autoheal halbe Container-Flotten neu starten).
- **Schnittstellen stabil halten.** Das `host.json`/`vulns.json`/
  `status.json`-Schema in README.md "Schnittstelle" wird von BEIDEN
  Host-Repos konsumiert (claude-runner-Jobs, Alert-Skripte) -- eine
  Breaking Change hier bricht zwei Repos gleichzeitig, die dieses Repo
  typischerweise nicht im selben Zug aktualisieren. Neue Felder sind okay
  (additiv), bestehende Felder umbenennen/entfernen/Typ aendern nicht ohne
  Ruecksprache mit Martin und einen abgestimmten Rollout in beiden
  Host-Repos.
- **Aenderungen am Inventar-Skript gehoeren HIER, nicht in den Host-Repos.**
  `vps-nixos` und `mediaserver-stacks` referenzieren dieses Repo (Flake-Input
  bzw. Vendor-Checkout) -- ein host-spezifischer Fix sollte fast immer eine
  neue, klar benannte Funktion/Option hier werden, kein host-lokaler Patch
  um dieses Repo herum.
- **Tests ohne Netz/Docker lauffaehig halten.** `./run-tests.sh` ersetzt
  syft/grype/ss/systemctl durch Fixtures/Stubs in `tests/fixtures/` -- neue
  Funktionen/Codepfade im Skript brauchen dieselbe Mock-Faehigkeit, keine
  Tests, die einen echten Host/Docker-Daemon voraussetzen. (Ein Ausnahme:
  `nix flake check` fuer das Nix-Paket/-Modul braucht echtes Nix, siehe
  README.md "Tests".)
