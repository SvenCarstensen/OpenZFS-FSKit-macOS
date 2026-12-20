# Vier externe Laufwerke für den FSKit-Testpool

Das Skript verwendet den Userspace-Dienst `zfs-fskit-pool`. OpenZFS schreibt
in vier reguläre vdev-Dateien auf bereits gemounteten APFS-Volumes. Jedes
Volume liegt in einem eigenen Container auf einer anderen physischen HDD
oder SSD. Das Skript fragt macOS über `diskutil` ab. `create`, `replace` und `recover`
können private Verzeichnisse anlegen und reservieren Speicherplatz in neuen
Dateien. Die Datenträgerverwaltung und das Mounten erfolgen außerhalb des
Skripts. Verwende Testdaten, die du bei einem Ausfall entbehren kannst.

## Voraussetzungen

- Verwende Python 3.9 oder neuer und baue `zfs-fskit-pool` gemäß der
  [Projektanleitung](../../README.md). Führe die Befehle mit demselben
  normalen Benutzerkonto aus.
- macOS muss die vier Laufwerke einzeln als externe physische Datenträger
  melden. In `diskutil` muss `VirtualOrPhysical` den Wert `Physical` haben.
  `Internal` und `OSInternalMedia` müssen beide falsch sein. Unterstützte
  `BusProtocol`-Werte sind `USB`, `Thunderbolt`, `PCI-Express`, `SATA`,
  `Serial ATA`, `FireWire`, `SAS`, `USB 4`, `Thunderbolt 3` und `Thunderbolt 4`.
- Wähle vorhandene, beschreibbare APFS-Datenvolumes ohne spezielle Rolle unter
  `/Volumes`. Jeder ausgewählte Container muss genau einen physischen Store
  haben. Das Laufwerk darf weder das System noch `Entwicklung` enthalten.
  Für Schreibzugriffe muss macOS auch das physische Laufwerk als
  beschreibbar melden. SMART darf unbekannt oder nicht verfügbar sein.
  Ein gemeldetes Ergebnis der Zustandsprüfung muss `Verified` lauten.
- Auf den vier Volumes müssen die Besitzrechte ausgewertet werden. Das
  Volume-Wurzelverzeichnis darf nur für seinen Eigentümer schreibbar sein
  und keine zugriffsgewährenden erweiterten ACL-Einträge haben.
  Das Skript benötigt Schreibzugriff am Mountpunkt, sofern dort noch kein
  privater Ordner `OpenZFS-FSKit-<uid>` für den ausführenden Benutzer besteht.
  Der Ordner benötigt Modus `0700`. vdev-Dateien benötigen Modus `0600`.
  Ordner und Dateien müssen dem ausführenden Benutzer gehören und frei von
  erweiterten ACLs sein.

## Prüfen und anlegen

`inventory` erkennt die passenden physischen Laufwerke auch vor dem Formatieren
und listet ihre temporären Kennungen, Busprotokolle und Kapazitäten. Einzelne
`diskutil`-Abfragen können bis zu 150 Sekunden dauern. `plan` prüft die vier
angegebenen Mountpunkte, die getrennten physischen Datenträger und den freien
Platz. Die Größe ist pro Laufwerk in MiB angegeben. Das Beispiel reserviert
jeweils 16 GiB. Lass auf jedem Volume freien Platz für APFS-Metadaten und
andere Dateien. Freier Platz kann sich zwischen Planung und Anlage ändern.

Die Vorabreservierung erfolgt in Schritten von bis zu 16 GiB. APFS kann
beim abschließenden Synchronisieren den gesamten reservierten Bereich
auf das Laufwerk schreiben. Das kann bei mehreren Terabyte über USB Stunden
dauern, auch wenn der Finder schon die endgültige Dateigröße anzeigt.
Die Laufwerke werden nacheinander vorbereitet. Halte die Stromversorgung und
die Verbindung bis zur Erfolgsmeldung aufrecht. Prüfe danach mit
`status` die vier Mitglieder und den verfügbaren Platz im Dataset.

```sh
./scripts/fskit-ssds.py inventory
./scripts/fskit-ssds.py plan disk_lab 16384 \
  '/Volumes/Laufwerk A' '/Volumes/Laufwerk B' '/Volumes/Laufwerk C' '/Volumes/Laufwerk D'
./scripts/fskit-ssds.py create disk_lab 16384 \
  '/Volumes/Laufwerk A' '/Volumes/Laufwerk B' '/Volumes/Laufwerk C' '/Volumes/Laufwerk D'
```

Speichere die ausgegebenen vier `Member references` in Slotreihenfolge
außerhalb des Arrays. Sie bestehen aus Volume-UUID, APFS-Partitions-UUID und
einer Dateigeneration. Damit kann das Skript die Mitglieder nach einem
Wechsel der `diskN`-Kennungen wiederfinden. Die UUIDs identifizieren die
partitionierten Speicher und Volumes. Sie sind keine Hardware-Seriennummern.

## Status und Betrieb

Ersetze `REF1` bis `REF4` durch die gespeicherten Referenzen. `status` öffnet
und exportiert den Pool im Lesemodus. Der Vordergrunddienst `serve-ro` bietet
einen schreibgeschützten Datenzugriff, `serve` erlaubt Schreibzugriffe. Der
Zugriff über FSKit benötigt die in der Projektanleitung beschriebene
App-Group-Konfiguration. Beende den laufenden Dienst mit `Ctrl-C`, bevor du
andere Poolbefehle ausführst. Dieselben Dateien sind exklusiv gesperrt.

```sh
set -- REF1 REF2 REF3 REF4
./scripts/fskit-ssds.py status disk_lab "$@"
./scripts/fskit-ssds.py serve-ro disk_lab "$@"
./scripts/fskit-ssds.py serve disk_lab "$@"
./scripts/fskit-ssds.py snapshot disk_lab vor-test "$@"
./scripts/fskit-ssds.py scrub disk_lab "$@"
```

### Lokaler Dateizugriff ohne signierte App Group

Mit `--socket` öffnen `serve` und `serve-ro` einen lokalen Unix-Socket für
`zfs-fskit-files`. Verwende einen kanonischen absoluten Pfad mit höchstens
103 Byte. Sein übergeordnetes Verzeichnis muss existieren, dir gehören und
Modus `0700` haben. Der Socket selbst wird beim Start exklusiv angelegt.

```sh
set -- REF1 REF2 REF3 REF4
socket_dir=$(mktemp -d /private/tmp/fskit.XXXXXX)
printf '%s\n' "$socket_dir/s"
./scripts/fskit-ssds.py serve-ro disk_lab "$@" --socket "$socket_dir/s"
```

Setze im zweiten Terminal `ZFS_FSKIT_SOCKET` für den Dateiclient auf den
ausgegebenen Pfad.

```sh
ZFS_FSKIT_SOCKET='/private/tmp/fskit.ABC123/s' ./zfs-fskit-files ls disk_lab
```

## Ein Mitglied ersetzen oder wiederherstellen

`replace` benötigt vier vorhandene Mitglieder. Bei `recover` gibst du die
Referenz des fehlenden Mitglieds weiterhin an seiner ursprünglichen Stelle
an. Das Skript lässt `recover` nur zu, wenn diese vdev-Datei oder ihr Volume
fehlt. Drei Mitglieder müssen verfügbar sein. Der neue Zielpfad wird aus
Poolname, Slotnummer und Dateigeneration gebildet. Bei Erfolg ersetzt du die
vier gespeicherten Referenzen durch die neu ausgegebene Liste.

```sh
./scripts/fskit-ssds.py replace disk_lab 2 '/Volumes/Laufwerk Ersatz' "$@" --dry-run
./scripts/fskit-ssds.py replace disk_lab 2 '/Volumes/Laufwerk Ersatz' "$@"

# Beispiel für einen separaten Ausfall von Slot 3 nach erfolgreichem Ersatz
set -- REF1 NEUE_REF2 REF3 REF4
./scripts/fskit-ssds.py recover disk_lab 3 '/Volumes/Laufwerk Wiederherstellung' "$@" --dry-run
./scripts/fskit-ssds.py recover disk_lab 3 '/Volumes/Laufwerk Wiederherstellung' "$@"
```

Ziel- und Bestandsdateien haben dieselbe Größe. `--dry-run` prüft die
Zuordnung und zeigt die geplanten Pfade, ohne Dateiverzeichnisse anzulegen
oder den Pooldienst aufzurufen. Neue Dateien werden exklusiv erstellt.
Die ersetzte Datei sowie Dateien eines teilweise fehlgeschlagenen Vorgangs
bleiben zur Prüfung erhalten. Die Ausgabe `Proposed member references`
zeigt den geplanten Stand. `Member references` wird nach erfolgreichem
Abschluss ausgegeben. Wenn nach einem fehlgeschlagenen Vorgang unklar ist,
welcher Satz von Dateien den Pool bildet, prüfe die bisherigen und die
vorgeschlagenen Referenzen mit `status`. Mit `--generation N` wählen
`plan`, `create`, `replace` und `recover` eine andere positive
Dateigeneration, falls der vorgesehene Zielpfad bereits existiert.

## Verifikation

```sh
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest discover -s tests/fskit -p test_ssds.py -v
```

Die Selektortests simulieren das `diskutil`-Inventar und den Aufruf des
Pooldiensts. Testdateien entstehen ausschließlich unter `.local-build/`.
Die Tests prüfen keine Hardware, kein Gehäuseverhalten bei Unterbrechungen
und keine FSKit-Mounts. Mehrere Laufwerke im selben Gehäuse können sich
eine Verbindung und die Stromversorgung teilen.
