# homelab-tools

Hostneutrale Bausteine für `media` (Flatcar, [mediaserver-stacks](https://github.com/zebraartefakt/mediaserver-stacks))
und `G12` (NixOS, [vps-nixos](https://github.com/zebraartefakt/vps-nixos)) -- Dinge, die beide Hosts
brauchen, gehören hierher statt doppelt (und driftend) in beiden Host-Repos
gepflegt zu werden.

## Gemeinsame Bausteine

| Baustein | Skript | NixOS | Flatcar |
|---|---|---|---|
| Host-Inventar | `inventory/host-inventory.sh` | `nixosModules.host-inventory` | `flatcar/host-inventory.{service,timer}` (Vendor-Checkout) |
| failed-units-watcher | `watchers/failed-units-watcher.sh` (+ `watchers/lib/diagnose.sh`) | `nixosModules.failed-units-watcher` | noch nicht angebunden -- siehe "Media (Flatcar): spaetere Anbindung" unten |

## Baustein: Host-Inventar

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
  "containers_collected": true,  // false: CONTAINERS=none oder docker fehlt/nicht erreichbar, siehe status.warnings/errors
  "images": [{"ref": "traefik:v3.0", "digest": "traefik@sha256:...", "sbom": "sbom/traefik_v3.0.spdx.json"}]
}
```

`os.extra` ist ein offenes, hostspezifisches Zusatzobjekt (z.B. Flatcars
`FLATCAR_BOARD`/`FLATCAR_VERSION_ID` aus `/usr/share/flatcar/release`) --
Konsumenten sollten nur die oben gezeigten Kernfelder voraussetzen.

`containers_collected` (additiv, optional -- ältere Konsumenten, die das
Feld nicht kennen, bleiben kompatibel, siehe `CLAUDE.md` "Schnittstellen
stabil halten") zeigt an, ob `containers`/`images` tatsächlich gegen einen
Docker-Daemon erfasst wurden (`true`) oder der Container-Teil übersprungen
wurde (`false`, z.B. `CONTAINERS=none` oder auf einem Host ganz ohne
Docker). `containers`/`images` bleiben in beiden Fällen Arrays (leer statt
fehlend) -- das Array selbst sagt nicht, ob "leer, weil erfasst und keine
Treffer" oder "leer, weil übersprungen" zutrifft, dafür ist
`containers_collected` da.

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
Metadatum, die SBOM-/Vuln-Scans bleiben davon unberührt gültig. Ebenso ein
unter `CONTAINERS=auto` fehlendes docker-Binary (Normalzustand auf einem
Host ganz ohne Container-Runtime, siehe `containers_collected` oben) --
ein per `CONTAINERS` erreichbares, aber kaputtes docker (`docker info`
schlägt fehl) bleibt dagegen in jedem Modus außer `none` ein Fehler in
`errors`, ok wird dadurch `false`.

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
| `CONTAINERS` | `auto` | `auto` (fehlendes docker-Binary = Warnung, ein erreichbares, aber kaputtes docker bleibt Fehler), `docker` (fehlendes/kaputtes docker ist immer ein Fehler -- **empfohlen für jeden Host, der dauerhaft Docker betreibt**, z.B. media, damit ein ploetzlich verschwundenes/kaputtes docker nicht unter `auto` nur als Warnung durchrutscht), `none` (Container-/Image-Inventar ganz uebersprungen, ohne Warnung) |
| `SYFT_IMAGE` / `GRYPE_IMAGE` | `anchore/syft:v1.57.2` / `anchore/grype:v0.122.1` | Nur bei `TOOL_MODE=docker` relevant |
| `CONFIG_REV_CMD` | _(leer)_ | Befehl, dessen Ausgabe als `config_rev` übernommen wird (z.B. `git -C /opt/docker rev-parse HEAD`) |
| `HOST_NAME` | `$(uname -n)` | Übersteuert `host.json`.`host` |
| `CONTAINER_MEMORY` | `768m` | `--memory`-Limit für die `docker run`-Aufrufe in `TOOL_MODE=docker` (syft/grype hängen dabei in eigenen Cgroups, ein systemd-`MemoryMax` auf der orchestrierenden Unit erfasst sie nicht) |

## Nutzung: Host-Inventar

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
`containers` (`auto`/`docker`/`none`, Default `auto` -- siehe
`CONTAINERS` oben), `extraEnv`. Das Modul setzt `TOOL_MODE=native` und bringt
`syft`/`grype` über `runtimeInputs` mit (siehe `nix/host-inventory-package.nix`).

### Flatcar (Vendor-Checkout/Submodul)

Flatcar hat keinen Paketmanager für ein Flake -- `mediaserver-stacks`
checkt dieses Repo stattdessen z.B. unter `vendor/homelab-tools/` aus und
installiert die Vorlagen aus `flatcar/` (`host-inventory.service`,
`host-inventory.timer`) nach `/etc/systemd/system/`, mit `TOOL_MODE=docker`,
`CONTAINERS=docker` (media betreibt dauerhaft Container, siehe `CONTAINERS`
oben) und digest-gepinnten `SYFT_IMAGE`/`GRYPE_IMAGE` (von `renovate.json`
aktuell gehalten). Details/Pfadanpassung siehe Kommentare in den Unit-Dateien.

### Tests

```
./run-tests.sh      # oder: make test
```

Das Top-Level-`run-tests.sh` ist ein dünner Wrapper, der jeden
`tests/run-*tests.sh`-Runner ausführt (aktuell `tests/run-tests.sh` für
Host-Inventar, `tests/run-failed-units-watcher-tests.sh` und
`tests/run-diagnose-tests.sh` für failed-units-watcher bzw. dessen
Diagnosepaket, siehe dortiger Abschnitt "Tests") und nur grün ist, wenn
JEDER einzelne Runner grün war.

Alle Tests laufen komplett ohne Netz/Docker (syft/grype/ss/systemctl/
journalctl/curl werden durch Fixtures/Stubs in `tests/fixtures/` bzw. je
Testfall erzeugte Stub-Skripte ersetzt) -- Ausnahme: fehlt lokal ein natives
`jq`, wird einmalig ein statisches `jq` aus dem offiziellen `jq`-Docker-Image
nach `tests/.bin/` extrahiert (gitignored, gemeinsame Hilfsfunktion in
`tests/lib/ensure-jq.sh`). Siehe `tests/run-tests.sh` für die Deckung des
Inventar-Skripts (Schema-Validierung, Nix-Store-Pfad-Parsing,
grype→vulns.json-Zusammenfassung, Erfolgs-/Fehlerpfade).

`nix flake check` (auf einem Host mit Nix, z.B. G12) baut beide Pakete,
prüft beide NixOS-Module (inkl. nixosTest für failed-units-watcher, siehe
dortiger Abschnitt "Tests") und lässt `writeShellApplication` automatisch
`shellcheck` über beide Skripte laufen (`watchers/lib/diagnose.sh` liegt als
reine Datei im Store, siehe Kommentar in
`nix/failed-units-watcher-package.nix` -- für sie ist `shellcheck` manuell
aufzurufen).

## Baustein: failed-units-watcher

`watchers/failed-units-watcher.sh` prüft periodisch `systemctl --failed` und
meldet neu (bzw. erneut) fehlgeschlagene systemd-Units per
[ntfy](https://ntfy.sh)-Push. Ursprünglich eine reine Bash-Lösung auf
`media` (Flatcar, `scripts/failed-units-watcher.sh` in mediaserver-stacks),
dann auf G12 (NixOS) um InvocationID-Tracking erweitert und 1:1 hierher
portiert.

**Zwei-Läufe-Bestätigung:** eine Unit wird nicht schon beim ersten Antreffen
gemeldet, sondern erst, wenn sie auch im nächsten Lauf noch mit derselben
`InvocationID` failed ist -- vermeidet Meldungen für Units, die sich
innerhalb eines Prüfintervalls selbst erholen. **Reminder:** eine bereits
gemeldete, durchgehend (mit unveränderter `InvocationID`) weiter
fehlschlagende Unit wird nach `reminderAfterSeconds` (Default 24h) erneut
gemeldet -- deckt Units ab, die systemd ohne erneuten Start dauerhaft im
`failed`-Zustand belässt. Schlägt der ntfy-Push selbst fehl, bleibt der
State unverändert (Retry beim nächsten Lauf), statt eine verpasste Meldung
stillschweigend zu verschlucken. Details/Begründung jedes Verhaltens siehe
Kommentare im Skript.

**Alert-Hook (optional):** `alertHookCommand` ruft für jede neu bestätigte
Unit ein host-eigenes Skript als `<cmd> <unit>` auf (z.B. um wie auf G12
einen claude-runner-Triage-Job anzustoßen) -- dessen Ausgabe landet als
Notiz in der ntfy-Nachricht, ein Fehlschlag verhindert die Meldung selbst
nie. Ohne Hook (z.B. auf `llm`) entfällt dieser Abschnitt komplett. Der
eigentliche Hook (Runner-URL/Token/Health-Check) ist bewusst NICHT Teil
dieses Repos, siehe CLAUDE.md "Hostneutral bleiben". Zusätzlich bekommt der
Hook das **Diagnosepaket** der Unit auf stdin, siehe nächster Abschnitt.

### Diagnosepaket (Hook-Vertrag)

`watchers/lib/diagnose.sh` sammelt für eine bestätigte Unit ein
maschinenlesbares Paket ein -- Zustand, Fehlerzeile, Journal-Ausschnitt,
Unit-Datei -- und übergibt es dem Alert-Hook auf **stdin**; `$1` bleibt
unverändert die Unit. Damit kann der Empfänger (bei uns: der claude-runner)
einen *Vorfall* wiedererkennen, statt pro Fehlschlag blind einen neuen Job zu
starten. Das Skript setzt ausschließlich **lesende** Befehle ab (`systemctl
show`, `systemctl cat`, `journalctl`, optional `CONFIG_REV_CMD`).

```jsonc
{
  "schema": 1,
  "state": "failed",                       // "failed" | "ok" (erholte Unit)
  "host": "g12",                           // HOST_LABEL
  "unit": "wordpress-core-autoupdate.service",
  "unit_type": "oneshot",                  // systemd Type=
  "active_state": "failed",
  "sub_state": "failed",
  "invocation_id": "3f2a…",
  "failed_since": "2026-12-09T05:00:15Z",  // InactiveEnterTimestamp, ISO-8601-Z
  "result": "exit-code",
  "exec_main_status": 1,                   // Zahl oder null
  "config_rev": "ee9108f",                 // aus CONFIG_REV_CMD, ggf. ""
  "unit_rev": "a91c3d7e4b20",              // s.u., ggf. ""
  "error_norm": "wp core update: major.minor sprung 7.1 -> 7.2, abbruch per design | result=exit-code status=1",
  "status_text": "Id=…\nActiveState=failed\n…",  // systemctl-show-Auszug, max. 4 KiB
  "journal_tail": "…",                     // letzte 60 Zeilen, max. 8 KiB (Ende behalten)
  "unit_file": "…",                        // systemctl cat, max. 4 KiB (Anfang behalten)
  "truncated": false                       // true, wenn eines der Felder gekürzt wurde
}
```

Alle Felder sind **immer** vorhanden (leerer String bzw. `null`, wenn ein
Schritt nichts liefert) -- Empfänger dürfen sich auf die Feldnamen verlassen.
Bei `"state": "ok"` entfallen inhaltlich `journal_tail`, `unit_file` und
`error_norm` (leer): für eine wieder gesunde Unit braucht der Empfänger nur
den Zustand.

**`error_norm` -- der Fingerabdruck-Teil.** Bewusst *nicht* einfach die letzte
Journalzeile: die stammt fast immer von systemd selbst (`Failed with result
'exit-code'`, `Main process exited, …`) und ist für jeden Fehlschlag jeder
Unit identisch -- ein Fingerabdruck darüber würde verschiedene Probleme
derselben Unit als denselben Vorfall ausweisen und genau den Job
unterdrücken, der die neue Ursache finden sollte. Stattdessen: nur Zeilen aus
dem **letzten Lauf** (`journalctl _SYSTEMD_INVOCATION_ID=…`), systemd-Standard-
zeilen raus, von den verbleibenden Zeilen des Dienstes die letzte mit
Fehlercharakter, plus `result` und Exit-Code. Findet sich keine solche Zeile
(oder ist die `InvocationID` unbekannt), bleibt `error_norm` **leer** -- das
ist kein Fehler, sondern das vereinbarte Zeichen für "unklar, im Zweifel
einen Job starten".

Normalisiert wird alles, was sich bei *gleicher* Ursache von Lauf zu Lauf
ändert: Kleinschreibung, Zeitstempel (entfernt), PIDs → `<pid>`, Hex/Hashes ab
8 Zeichen → `<hash>`, Laufzeiten → `<dur>`, Größen → `<size>`, Prozentwerte →
`<pct>`, `/nix/store/…` → `<store>`, Mehrfach-Leerraum zusammengezogen, auf
400 Bytes begrenzt. **Versionsnummern bleiben bewusst stehen** (Abweichung
vom ersten Entwurf, der `<VER>` vorsah): „major.minor sprung 7.1 -> 7.2" und
„… 7.2 -> 7.3" sind verschiedene Vorfälle -- als `<VER> -> <VER>` wären sie
ununterscheidbar und der zweite Sprung bliebe als „schon bekannt" unbemerkt.

**`unit_rev` -- „wurde an diesem Dienst etwas geändert?"** 12 Hexzeichen
(sha256) über die *wirksame* Unit-Definition (`systemctl cat`, inkl.
Drop-ins) samt der `ExecStart*`-Pfade und -- für Hosts wie `media` (Flatcar),
wo das Skript am selben Pfad liegen bleibt und sich nur sein Inhalt ändert --
samt des **Inhalts** dieser Skripte (bis `DIAG_EXEC_HASH_MAX_BYTES`, Default
1 MiB). Die Laufzeitfelder der `ExecStart`-Eigenschaft (`pid=`, `status=`,
`start_time=`) fließen nicht ein, sonst änderte sich der Hash bei jedem Lauf.
`config_rev` allein taugt dafür nicht: sie ist die Revision des *ganzen*
Repos und ändert sich auch bei einem reinen Doku-Commit.

**Secrets:** `journal_tail`, `unit_file` und `status_text` werden
namensbasiert geschwärzt (`*key*`/`*token*`/`*password*`/`*secret*`/… in
Shell-Zuweisungen und JSON-Feldern, PEM-Blöcke, age-Keys, Basic-Auth-URLs) --
grobes Text-Matching wie `src/redact.js` im claude-runner, keine beweisbar
vollständige Sperre. **Geschwärzt wird vor dem Kürzen**: andersherum könnte
der Schnitt mitten in einen Wert fallen und dessen Namensmuster abtrennen,
der Rest des Wertes stünde dann im Klartext im Paket.

**Vier Eigenschaften, die bestehende Hooks schützen:**

1. **stdin ist eine Datei, keine Pipe.** Das Paket wird vorher unter
   `stateDir` abgelegt und per `< datei` eingehängt. Ein Hook, der stdin gar
   nicht liest (alle heutigen Hooks), merkt davon nichts -- er kann weder
   blockieren noch an `SIGPIPE` scheitern.
2. **Eigene Zeitlimits** für das Einsammeln (`diagnosticsTimeoutSeconds`,
   Default 15 s) und für den Hook selbst (`alertHookTimeoutSeconds`, Default
   20 s). Die erste ntfy-Meldung hängt nie daran, dass ein Hook zurückkommt.
3. **Jeder Fehler wird zur Notizzeile:** fehlendes `jq`, nicht lesbares
   `diagnose.sh`, Exit≠0, Zeitlimit -- alles landet als Text in der
   ntfy-Nachricht, die Meldung selbst geht trotzdem raus. Ohne Paket wird der
   Hook weiterhin aufgerufen, dann mit leerem stdin.
4. **Begrenzte Ausgabe:** die Notiz *eines* Hooks wird auf
   `alertHookNoteMaxBytes` (Default 2000) gekürzt -- Anfang behalten (dort
   steht die eigentliche Antwort), Hinweis angehängt. Ein gesprächiger oder
   Amok laufender Hook (ein `set -x` im Hook reicht) soll die Nachricht nicht
   so aufblähen, dass ntfy sie ablehnt und damit genau die Meldung verloren
   geht, um die es geht; das Zeitlimit allein genügt dafür nicht, in 20
   Sekunden passen Megabytes Text. `0` schaltet das Kürzen ab.

**Erholte Units (`alertHookRecovery`, Default aus):** war eine Unit gemeldet
und ist sie im nächsten Lauf nicht mehr failed, kann der Hook ein Paket mit
`"state": "ok"` bekommen, damit der Empfänger den Vorfall als erledigt
verbucht. Nur auf ausdrücklichen Wunsch des Hosts: ein Hook, der stdin nicht
liest, sieht in beiden Fällen nur `<cmd> <unit>` und würde für eine *gesunde*
Unit einen Triage-Job starten. Diese ok-Aufrufe landen nur im Journal, nie in
einer ntfy-Nachricht (eine erholte Unit ist kein Alarm), und sind
„mindestens einmal": schlägt der ntfy-Push im selben Lauf fehl, bleibt der
State unverändert und der nächste Lauf ruft erneut auf -- der Empfänger muss
sie idempotent behandeln.

Konfigurierbar per Umgebungsvariable (im NixOS-Modul über `extraEnv`):
`DIAG_JOURNAL_LINES` (60), `DIAG_JOURNAL_MAX_BYTES` (8192),
`DIAG_UNIT_FILE_MAX_BYTES` (4096), `DIAG_STATUS_MAX_BYTES` (4096),
`DIAG_ERROR_NORM_MAX_BYTES` (400), `DIAG_EXEC_HASH_MAX_BYTES` (1048576).

### NixOS (Flake-Input)

```nix
{
  inputs.homelab-tools.url = "github:zebraartefakt/homelab-tools";
  # ...
  outputs = { self, nixpkgs, homelab-tools, ... }: {
    nixosConfigurations.g12 = nixpkgs.lib.nixosSystem {
      modules = [
        homelab-tools.nixosModules.failed-units-watcher
        (
          { config, ... }:
          {
            services.failed-units-watcher = {
              enable = true;
              hostLabel = "g12 (vps)";
              networkDependencies = [ "tailscaled.service" "network-online.target" ];
              ntfy = {
                url = "http://media.allosaurus-bonito.ts.net:8880";
                passwordFile = config.sops.secrets."ntfy/password".path;
              };
              # G12-spezifisch: claude-runner-Triage-Job pro bestaetigter Unit.
              alertHookCommand = "/run/current-system/sw/bin/g12-unit-triage-hook";
            };
          }
        )
      ];
    };
  };
}
```

Ein Host ohne Alert-Hook (z.B. `llm`) lässt `alertHookCommand` einfach weg:

```nix
services.failed-units-watcher = {
  enable = true;
  hostLabel = "llm";
  networkDependencies = [ "tailscaled.service" "network-online.target" ];
  ntfy = {
    url = "http://media.allosaurus-bonito.ts.net:8880";
    passwordFile = config.sops.secrets."ntfy_password".path;
  };
};
```

Optionen: `enable`, `package`, `schedule` (OnCalendar-Liste, Default alle 5
Minuten), `stateDir`, `reminderAfterSeconds` (Default 24h), `hostLabel`
(Default `config.networking.hostName`), `ntfy.{url,user,topic,passwordFile}`,
`alertHookCommand` (optional), `alertHookTimeoutSeconds` (Default 20),
`alertHookNoteMaxBytes` (Default 2000), `alertHookRecovery` (Default
`false`), `diagnosticsTimeoutSeconds` (Default 15), `configRevCommand`
(optional), `networkDependencies`, `extraEnv`.

### Tests

`tests/run-failed-units-watcher-tests.sh` und `tests/run-diagnose-tests.sh`
(beide Teil von `./run-tests.sh`, siehe oben) decken Erkennungslogik und
Diagnosepaket ohne Netz/systemd ab -- `systemctl`, `journalctl` und `curl`
werden je Testfall durch kleine Stub-Skripte ersetzt, die ihre Antworten aus
Fixture-Dateien lesen:

- Watcher: Zwei-Läufe-Bestätigung, Reminder, ntfy-Fehlschlag, Alert-Hook
  Erfolg/Fehlschlag, Paket auf stdin (als Datei, nicht als Pipe), Hook ohne
  stdin-Leser, hängender Hook (Zeitlimit), gesprächiger Hook (Byte-Grenze),
  fehlendes `diagnose.sh`, erholte
  Units mit/ohne `alertHookRecovery`, mehrere Units gleichzeitig, Aufräumen
  des Scratch-Verzeichnisses -- und derselbe Pfad noch einmal unter `set -e`
  (so läuft das Skript im Nix-Paket, siehe `writeShellApplication`).
- Diagnosepaket: Normalisierung (gleiche Ursache mit anderen Zeiten/PIDs →
  gleiches `error_norm`, verschiedene Ursachen → verschiedenes,
  Versionsnummern bleiben unterscheidbar), Auswahl der Fehlerzeile,
  Schwärzen, Kürzungsgrenzen inkl. „schwärzen vor kürzen", `state=ok`,
  `unit_rev` (stabil / folgt Unit-Datei und ExecStart-Skriptinhalt /
  ignoriert Laufzeitfelder), „nur lesende Befehle".

`nix flake check` baut zusätzlich einen `nixosTest`
(`failed-units-watcher-nixos-test`), der die Nix-Modul-Verdrahtung selbst
prüft (Optionen -> Service/Timer/StateDirectory/Environment,
StateDirectory-Inhalt nach echtem `systemctl start`) und als einziger Ort das
Zusammenspiel von Paket und Diagnosepaket im Store (`DIAGNOSE_LIB`, `jq`/
`sed`/`grep` auf dem `runtimeInputs`-PATH, echtes `journalctl`) -- braucht KVM
(auf G12 vorhanden, siehe `system-features` in `/etc/nix/nix.conf`).

### Media (Flatcar): spätere Anbindung

Noch nicht umgesetzt, nur eine Einschätzung: `media` könnte
`watchers/failed-units-watcher.sh` grundsätzlich genauso wie
`inventory/host-inventory.sh` als Vendor-Checkout-Skript übernehmen (gleiches
Env-Var-Interface, kein NixOS nötig) und sein bisheriges
`scripts/failed-units-watcher.sh` ersetzen. Drei Unterschiede wären dabei zu
beachten, bevor das wirklich 1:1 austauschbar ist:

1. **State-Format geändert:** die media-eigene Fassung kennt kein
   `InvocationID`-Tracking -- ihre `last-known-failed.txt`/
   `pending-failed.txt` enthalten nur nackte Unit-Namen (eine pro Zeile),
   das hiesige Skript erwartet `<unit> <InvocationID> [<notified-epoch>]`.
   Eine Migration müsste alten State entweder einmalig umschreiben oder
   bewusst verwerfen (dann meldet der erste Lauf nach dem Umstieg jede
   aktuell schon bekannte Unit erneut als "neu").
2. **Verhaltensänderung:** media bekäme dadurch zwei Dinge automatisch
   mit, die es bisher nicht hat -- den 24h-Reminder (bisher: eine
   durchgehend failende Unit wird nach der ersten Meldung nie wieder
   gemeldet) und die Erkennung "gleiche Unit, neue InvocationID" als
   erneut bestätigungspflichtig (bisher: comm-basierter Mengenvergleich
   kennt diesen Fall nicht extra).
3. **Alert-Hook statt Inline-Logik:** medias `claude-runner-alert.sh`
   (Queueing/Busy-Verhalten, siehe Skriptkopf dort) müsste als eigenes,
   ausführbares Hook-Skript hinter `ALERT_HOOK_CMD` gestellt werden, statt
   wie bisher direkt im Watcher-Skript zu stehen.
4. **Zweite Datei im Vendor-Checkout:** das Diagnosepaket lebt in
   `watchers/lib/diagnose.sh` und wird per Default „neben dem Skript" unter
   `lib/` gesucht -- ein Vendor-Checkout muss also beide Dateien mitbringen
   (oder `DIAGNOSE_LIB` explizit setzen). Zur Laufzeit braucht es dafür `jq`
   (auf `media` ohnehin vorhanden, siehe Host-Inventar). Fehlt die Datei oder
   `jq`, läuft der Watcher weiter wie bisher -- der Hook bekommt dann leeres
   stdin und die ntfy-Nachricht eine Notizzeile.

Keiner dieser Punkte ist ein Blocker, aber keiner davon ist "nur
austauschen" -- die eigentliche Anbindung (inkl. State-Migration auf dem
laufenden Host) ist deshalb bewusst eine eigene, spätere Etappe.

## Changelog

Versionierung per Git-Tag (`v0.1.0` ... `v0.4.0`, siehe `git tag`), keine
separate Versionsdatei -- die Tag-Message selbst ist der Changelog-Eintrag
(siehe z.B. `git show v0.1.2`). Diese Sektion sammelt den Eintrag für den
nächsten Tag, den Martin nach Review/Merge setzt (siehe CLAUDE.md).

### v0.4.0 (2026-12-16)

- **Diagnosepaket für den Alert-Hook** (`watchers/lib/diagnose.sh`, neu) --
  Arbeitspakete 1+2 aus dem Entwurf „Alarme als Vorfälle statt als Dienste"
  (`mediaserver-stacks` `docs/alarm-vorfaelle.md`). Der Alert-Hook bekommt je
  bestätigter Unit ein JSON-Paket auf **stdin** (`$1` bleibt die Unit):
  Zustand, `result`/Exit-Code, normalisierte Fehlerzeile (`error_norm`),
  Journal-Ausschnitt (8 KiB), Unit-Datei (4 KiB), `config_rev` und neu
  `unit_rev` -- damit lässt sich ein *Vorfall* wiedererkennen, statt pro
  Fehlschlag blind einen Job zu starten (Anlass: sechs identische Jobs an
  drei Tagen für denselben absichtlichen WordPress-Fehlschlag). Details und
  Feldliste siehe „Diagnosepaket (Hook-Vertrag)" oben.

  **Für bestehende Hooks ändert sich nichts, was sie anfassen müssten:** stdin
  ist eine Datei (keine Pipe → kein Blockieren, kein `SIGPIPE`), `$1` ist
  unverändert die Unit, und jeder Fehler des neuen Teils (fehlendes `jq`,
  fehlendes `diagnose.sh`, Hook-Zeitlimit) wird zur Notizzeile in der
  ntfy-Nachricht statt zum Abbruch. Drei bewusst *per Default ausgeschaltete*
  bzw. begrenzende Neuerungen: `alertHookRecovery` (Hook-Aufruf mit
  `"state": "ok"` für wieder erholte Units -- aus, weil ein Hook, der stdin
  nicht liest, sonst einen Job für eine gesunde Unit startete),
  `alertHookTimeoutSeconds` (Default 20 s; ein hängender Hook wird jetzt
  abgebrochen, statt die ntfy-Meldung aufzuhalten) und
  `alertHookNoteMaxBytes` (Default 2000; die Notiz eines gesprächigen Hooks
  wird gekürzt, statt die Nachricht so aufzublähen, dass ntfy sie ablehnt).

  Abweichung vom Entwurf: Versionsnummern werden in `error_norm` **nicht**
  durch `<VER>` ersetzt -- sonst wären „7.1 -> 7.2" und „7.2 -> 7.3"
  derselbe Vorfall und der zweite Major-Sprung bliebe als „schon bekannt"
  unbemerkt. Ebenfalls neu gegenüber dem Entwurf: `unit_rev`, weil
  `config_rev` sich auch bei reinen Doku-Commits ändert und deshalb nicht
  beantwortet, ob am Dienst selbst etwas geändert wurde.

  Neue Modul-Optionen: `alertHookTimeoutSeconds`, `alertHookNoteMaxBytes`,
  `alertHookRecovery`, `diagnosticsTimeoutSeconds`, `configRevCommand`. Neue Laufzeit-Abhängigkeit
  des Pakets: `jq` (plus `sed`/`grep`/`bash` in `runtimeInputs`). Noch NICHT
  geändert: `vps-nixos`, `mediaserver-stacks` -- das Auswerten des Pakets
  (Fingerabdruck, Vorfallszustand, Katalog) ist Sache des Runners und folgt in
  einer eigenen Etappe.

### v0.3.0

- **host-inventory: `CONTAINERS=auto|docker|none`** -- behebt den Bug, dass
  ein Host ganz ohne Container-Runtime (z.B. ein reiner Rechen-Host) ein
  fehlendes docker dauerhaft als Fehler (`ok=false`) wertete, obwohl das
  dort der Normalzustand ist. Neuer Default `auto`: fehlendes docker-Binary
  wird zur Warnung statt Fehler, ein erreichbares, aber kaputtes docker (`docker info`
  schlägt fehl) bleibt weiterhin ein Fehler. `docker` erzwingt das bisherige
  Verhalten (fehlendes/kaputtes docker = Fehler, fuer Hosts wie media, die
  docker voraussetzen) -- die mitgelieferte Flatcar-Vorlage
  (`flatcar/host-inventory.service`) setzt das jetzt explizit. `none`
  überspringt den Container-/Image-Teil ganz, ohne Warnung. Neue, additive
  `host.json`-Eigenschaft `containers_collected` (bool) zeigt an, ob
  `containers`/`images` tatsächlich erfasst wurden. Neue NixOS-Modul-Option
  `services.host-inventory.containers` (Default `auto`). Noch NICHT
  geändert: `vps-nixos`, `mediaserver-stacks` (müssten `containers`/
  `CONTAINERS` jeweils selbst setzen, falls vom neuen Default `auto`
  abweichend gewünscht).

- **failed-units-watcher als zweiter gemeinsamer Baustein** (K12-Vorbereitung
  Etappe 6b): `watchers/failed-units-watcher.sh` +
  `nixosModules.failed-units-watcher`, 1:1 von G12s bisheriger
  Host-Kopie (`vps-nixos` `modules/services/failed-units-watcher.nix`)
  portiert (InvocationID-Tracking, Zwei-Läufe-Bestätigung, 24h-Reminder,
  Selbstbezüglichkeit) -- der G12-eigene claude-runner-Alert-Job ist dabei
  bewusst NICHT mit portiert, sondern über eine neue, optionale
  `alertHookCommand`-Option generisch gehalten (G12/llm binden ihn in
  Etappe 6c jeweils selbst ein). Noch NICHT geändert: `vps-nixos`,
  `mediaserver-stacks` (beide folgen erst in späteren Etappen).

## Lizenz

MIT, siehe `LICENSE`.
