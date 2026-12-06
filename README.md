# homelab-tools

Hostneutrale Bausteine für `media` (Flatcar, [mediaserver-stacks](https://github.com/zebraartefakt/mediaserver-stacks))
und `G12` (NixOS, [vps-nixos](https://github.com/zebraartefakt/vps-nixos)) -- Dinge, die beide Hosts
brauchen, gehören hierher statt doppelt (und driftend) in beiden Host-Repos
gepflegt zu werden.

## Erster Baustein: Host-Inventar

`inventory/host-inventory.sh` erzeugt zweimal täglich ein maschinenlesbares
Inventar des Hosts -- ein SBOM (per [syft](https://github.com/anchore/syft))
des Host-Systems selbst und aller laufenden Container-Images, dagegen
gescannte Schwachstellen (per [grype](https://github.com/anchore/grype)),
plus ein paar grundlegende Host-Facts (Kernel, Uptime, laufende/fehlgeschlagene
systemd-Units, lauschende Ports). Automatisierte CVE-Checks (z.B. ein
claude-runner-Job) lesen daraus einen aktuellen Snapshot statt bei jeder Frage
auf Doku zu raten oder selbst einen Scan anzustoßen.

Das Skript ist bewusst hostneutral: alles Host-/OS-Spezifische steckt in
klar benannten, einzeln austauschbaren Funktionen (`detect_os`,
`host_sbom_nixos`, `host_sbom_generic_dir`, `syft_scan_image`/`syft_scan_dir`,
`run_grype`), der Rest ist identischer Code für beide Hosts.

### Schnittstelle

Gemeinsames, stabiles Verzeichnis-/Dateiformat für beide Hosts -- wird von
nichts hier im Repo, sondern von den Host-Repos (claude-runner-Jobs,
Alert-Skripte) konsumiert. **Änderungen hier sind Breaking Changes für beide
Host-Repos** -- siehe `CLAUDE.md`.

```
$OUTPUT_DIR/
  latest/
    host.json       -- Inventar, Schema siehe unten
    status.json      -- {ok, generated_at, duration_s, errors: [...], warnings: [...]}
    sbom/*.spdx.json  -- SPDX-2.3-JSON, ein Dokument je Image + "host.spdx.json"
    grype/*.json      -- grype-Rohausgaben (-o json), eine Datei je SBOM
    vulns.json        -- alle grype-Ergebnisse vereinheitlicht (s.u.)
  previous/           -- Stand des vorherigen Laufs, identisches Layout
```

`OUTPUT_DIR` default `/var/lib/host-inventory`. Jeder Lauf baut `latest/` in
einem Temp-Verzeichnis im selben Dateisystem auf und hängt es per `mv -T`
(reines `rename(2)`) ein -- ein gleichzeitiger Leser sieht nie einen
halbfertigen Stand; das alte `latest/` wandert vorher nach `previous/`.

#### `host.json`

```jsonc
{
  "schema": 1,
  "host": "media",
  "generated_at": "2026-12-05T07:30:00Z",
  "os": { "name": "Flatcar Container Linux by Kinvolk", "version": "4230.2.0", "build_id": "...", "extra": {} },
  "kernel": "6.12.118-flatcar",
  "uptime_s": 899407,
  "config_rev": "abc123" ,  // oder null, siehe CONFIG_REV_CMD
  "units": { "running": ["docker.service", "..."], "failed": [], "timers": [{"unit": "...", "next": "...", "last": "..."}] },
  "listening": [{"proto": "tcp", "addr": "0.0.0.0", "port": 443, "process": "traefik"}],
  "containers": [{"name": "traefik", "image": "traefik:v3.0", "created": "...", "status": "Up 4 days", "ports": ["0.0.0.0:443->443/tcp"]}],
  "images": [{"ref": "traefik:v3.0", "digest": "traefik@sha256:...", "sbom": "sbom/traefik_v3.0.spdx.json"}]
}
```

`os.extra` ist ein offenes, hostspezifisches Zusatzobjekt (z.B. Flatcars
`FLATCAR_BOARD`/`FLATCAR_VERSION_ID` aus `/usr/share/flatcar/release`) --
Konsumenten sollten nur die oben gezeigten Kernfelder voraussetzen.

#### `vulns.json`

Flaches Array, eine Zeile je grype-Treffer, über alle SBOMs (Host + jedes
Image) hinweg vereinheitlicht:

```jsonc
[
  {
    "id": "CVE-2024-0001",
    "severity": "Critical",       // oder "Unknown", wenn grype keine liefert
    "cvss": 9.8,                   // höchster bekannter baseScore, oder null
    "package": "openssl",
    "installed_version": "1.2.3",
    "fixed_versions": ["1.2.4"],   // [] wenn unbekannt
    "source": "image:traefik:v3.0" // oder "host"
  }
]
```

#### `status.json`

```jsonc
{ "ok": true, "generated_at": "2026-12-05T07:30:00Z", "duration_s": 42, "errors": [], "warnings": [] }
```

`ok: false` heißt: mindestens ein Scan-Schritt ist fehlgeschlagen (Image weg,
Tool-Fehler, ...) -- `errors` listet sie. **`latest/` wird trotzdem
geschrieben**, nur eben mit Lücken (fehlende `sbom`/kein passender
`vulns.json`-Eintrag) -- ein Teilausfall verwirft nie den ganzen Lauf.

`warnings` (additiv, optional -- ältere Konsumenten, die das Feld nicht
kennen, bleiben kompatibel) listet Probleme, die `ok` NICHT beeinflussen,
weil sie kein Scan-Ergebnis betreffen, z.B. ein nicht auflösbares
`config_rev` (`CONFIG_REV_CMD` fehlgeschlagen/leer) -- das ist ein
Metadatum, die SBOM-/Vuln-Scans bleiben davon unberührt gültig.

Fehlt dagegen ein hart benötigtes Werkzeug komplett (siehe
`REQUIRED_BINS` im Skript -- `jq`, `date`, `awk`, `git`, `ss`, `systemctl`,
`mktemp`, `uname`, plus `syft`+`grype` bei `TOOL_MODE=native` bzw. `docker` bei
`TOOL_MODE=docker`), bricht das Skript VOR jedem Schreibzugriff ab (kein
`latest/`, kein `OUTPUT_DIR` wird überhaupt angelegt) -- das ist ein
Konfigurationsfehler, kein tolerierbarer Scan-Teilausfall.

### Host-SBOM: warum nicht einfach `syft scan dir:/`?

- **NixOS**: der syft-Nix-Cataloger erkennt Store-Pfad-Namen nur als
  *unmittelbare* Kinder des Scan-Roots -- `syft scan dir:/nix/store/<pfad>`
  (einzelnes Paket) liefert deshalb 0 Treffer. `syft scan dir:/nix/store`
  (ganzer Store als Root) findet zwar etwas, muss dafür aber den *gesamten*
  Store durchsuchen (auf G12 verifiziert: 33682 Pfade/12G, überwiegend alte,
  GC-fähige Generationen) statt nur die ~1000 Pfade der laufenden Closure --
  bei zwei Läufen/Tag unnötig teuer. Stattdessen: `nix-store -qR
  /run/current-system` (nur die laufende Closure, Millisekunden) + Nix'
  eigenes `builtins.parseDrvName` auf die Store-Pfad-Basenamen, manuell zu
  minimalem SPDX-JSON zusammengesetzt (`host_sbom_nixos` im Skript). Gegen
  grype verifiziert: matched auch ohne purl/cpe über den generischen
  "stock"-Matcher nach Name+Version (`--add-cpes-if-none`).
- **Flatcar**: keine Paketdatenbank (immutable, image-basiert, kein
  dpkg/rpm/apk unter `/usr`) -- `syft scan dir:/usr` liefert trotzdem
  brauchbare Treffer über den Kernel-Modul-Cataloger. Das ist der generische
  Fallback-Adapter (`host_sbom_generic_dir`), der für jede nicht explizit
  erkannte `OS_ID` greift.

**vulnix** (eine zweite, Nix-eigene CVE-Quelle mit eigener NVD-Kopie) wird
auf NixOS zusätzlich genutzt, *falls installiert* (`command -v vulnix`) --
rein optional, nicht Teil der obigen Kern-Schnittstelle (eigenes Format,
landet als `latest/vulnix.json`, falls vorhanden). NVD-Feed-Timeouts/-Fehler
werden toleriert (vermerkt, kein Abbruch) -- bekannt unzuverlässig je nach
Netzanbindung.

### Konfiguration (Umgebungsvariablen)

| Variable | Default | Bedeutung |
|---|---|---|
| `OUTPUT_DIR` | `/var/lib/host-inventory` | Ziel für `latest`/`previous` |
| `GRYPE_CACHE_DIR` | `/var/cache/grype` | Persistenter grype-DB-Cache -- **nie `/tmp`** |
| `TOOL_MODE` | `native` | `native` (syft/grype im `PATH`, NixOS) oder `docker` (gepinnte Images, Flatcar) |
| `SYFT_IMAGE` / `GRYPE_IMAGE` | `anchore/syft:v1.57.2` / `anchore/grype:v0.122.1` | Nur bei `TOOL_MODE=docker` relevant |
| `CONFIG_REV_CMD` | _(leer)_ | Befehl, dessen Ausgabe als `config_rev` übernommen wird (z.B. `git -C /opt/docker rev-parse HEAD`) |
| `HOST_NAME` | `$(uname -n)` | Übersteuert `host.json`.`host` |
| `CONTAINER_MEMORY` | `768m` | `--memory`-Limit für die `docker run`-Aufrufe in `TOOL_MODE=docker` (syft/grype hängen dabei in eigenen Cgroups, ein systemd-`MemoryMax` auf der orchestrierenden Unit erfasst sie nicht) |

## Nutzung

### NixOS (Flake-Input)

```nix
{
  inputs.homelab-tools.url = "github:zebraartefakt/homelab-tools";
  # ...
  outputs = { self, nixpkgs, homelab-tools, ... }: {
    nixosConfigurations.g12 = nixpkgs.lib.nixosSystem {
      modules = [
        homelab-tools.nixosModules.host-inventory
        {
          services.host-inventory = {
            enable = true;
            configRevCommand = "git -C /opt/vps-nixos rev-parse HEAD";
          };
        }
      ];
    };
  };
}
```

Optionen: `enable`, `package`, `schedule` (OnCalendar-Liste, Default
07:30/19:30 Europe/Berlin), `outputDir`, `grypeCacheDir`, `configRevCommand`,
`extraEnv`. Das Modul setzt `TOOL_MODE=native` und bringt `syft`/`grype` über
`runtimeInputs` mit (siehe `nix/host-inventory-package.nix`).

### Flatcar (Vendor-Checkout/Submodul)

Flatcar hat keinen Paketmanager für ein Flake -- `mediaserver-stacks`
checkt dieses Repo stattdessen z.B. unter `vendor/homelab-tools/` aus und
installiert die Vorlagen aus `flatcar/` (`host-inventory.service`,
`host-inventory.timer`) nach `/etc/systemd/system/`, mit `TOOL_MODE=docker`
und digest-gepinnten `SYFT_IMAGE`/`GRYPE_IMAGE` (von `renovate.json` aktuell
gehalten). Details/Pfadanpassung siehe Kommentare in den Unit-Dateien.

### Tests

```
./run-tests.sh      # oder: make test
```

Laufen komplett ohne Netz/Docker (syft/grype/ss/systemctl werden durch
Fixtures/Stubs in `tests/fixtures/` ersetzt) -- Ausnahme: fehlt lokal ein
natives `jq`, wird einmalig ein statisches `jq` aus dem offiziellen
`jq`-Docker-Image nach `tests/.bin/` extrahiert (gitignored). Siehe
`tests/run-tests.sh` für Deckung (Schema-Validierung, Nix-Store-Pfad-Parsing,
grype→vulns.json-Zusammenfassung, Erfolgs-/Fehlerpfade).

`nix flake check` (auf einem Host mit Nix, z.B. G12) baut das Paket, prüft
das NixOS-Modul und lässt `writeShellApplication` automatisch `shellcheck`
über das Skript laufen.

## Lizenz

MIT, siehe `LICENSE`.
