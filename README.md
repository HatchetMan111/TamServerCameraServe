# 🎥 TamServe-Proxmox

**Repository:** [github.com/HatchetMan111/TamServerCameraServe](https://github.com/HatchetMan111/TamServerCameraServe) · **Upstream:** [aryamandarda/tamserve](https://github.com/aryamandarda/tamserve)

**Live-Kamera-Tracking auf Proxmox: Eine VM mit durchgereichter NVIDIA-GPU findet und verfolgt Tiere, Personen und Dinge auf allen Kameras gleichzeitig – per Namens-Prompt („pig“, „cow“, „person“) statt per Klick. Ein Modell, eine GPU, exakte Masken, Web-Oberfläche und offene API.**

Installer für [aryamandarda/tamserve](https://github.com/aryamandarda/tamserve) (Apache-2.0) als Debian-VM mit GPU-Passthrough. Gedacht z. B. für die Überwachung von Schweinen und Rindern im Stall – aber ehrlich gesagt mit allen Stärken **und Grenzen** (siehe „Was man damit wirklich machen kann“).

| | |
|---|---|
| **VM** | Debian 13 (oder 12) per Cloud-Image + cloud-init, vollautomatisch |
| **GPU** | NVIDIA per PCIe-Passthrough (`hostpci`), Treiber in der VM |
| **Dienst** | `tamserve serve` als systemd-Service, Web-UI + API auf Port **8000** |
| **Sicherheit** | Zufälliges API-Token (wird am Ende ausgegeben), nur LAN/VPN – nie ins Internet |
| **Modi** | Install / `--update` / `--uninstall` / `--status` / `--prepare-host` |

---

## Inhaltsverzeichnis

- [Schnellstart (3 Schritte)](#schnellstart-3-schritte)
- [Voraussetzungen](#voraussetzungen)
- [Was man damit wirklich machen kann](#was-man-damit-wirklich-machen-kann)
  - [1. Live verfolgen, was du benennst](#1-live-verfolgen-was-du-benennst)
  - [2. Events auswerten: Zählen, Aktivität, Alarme selbst bauen](#2-events-auswerten-zählen-aktivität-alarme-selbst-bauen)
  - [3. Video-Dateien offline auswerten](#3-video-dateien-offline-auswerten)
  - [4. Als Python-Bibliothek (Punkt-Modus, eigener Code)](#4-als-python-bibliothek-punkt-modus-eigener-code)
  - [5. Mehrere GPUs / Remote-Worker](#5-mehrere-gpus--remote-worker)
- [Einsatzfälle Stall & Hof: sinnvoll / bedingt / nicht sinnvoll](#einsatzfälle-stall--hof-sinnvoll--bedingt--nicht-sinnvoll)
- [Weitere sinnvolle Einsatzfälle](#weitere-sinnvolle-einsatzfälle)
- [Kamera-Empfehlungen für den Stall](#kamera-empfehlungen-für-den-stall)
- [Leistung: was die GPU schaffen muss](#leistung-was-die-gpu-schaffen-muss)
- [Optionen](#optionen)
- [Sicherheit](#sicherheit)
- [Fehlerbehebung](#fehlerbehebung)
- [Deinstallieren & Host-Vorbereitung rückgängig machen](#deinstallieren--host-vorbereitung-rückgängig-machen)
- [Lizenzhinweise](#lizenzhinweise)

---

## Schnellstart (3 Schritte)

**Schritt 1 – Host vorbereiten (einmalig, danach Host neu starten):**

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)" -- --prepare-host
# danach: Proxmox-Host neu starten (IOMMU/vfio werden erst nach Reboot aktiv)
```

Der Befehl setzt IOMMU-Kernelparameter, bindet die NVIDIA-Karte per `vfio-pci` an die VM und sperrt den Host-NVIDIA-Treiber. Die eingebaute Intel-iGPU (falls vorhanden) bleibt für die Host-Konsole nutzbar; PVE-Web-GUI/SSH gehen immer.

**Schritt 2 – Installieren:**

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)"
```

Der Installer erkennt die NVIDIA-GPU, legt die VM an (Default: 4 vCPU, 12 GB RAM, 48 GB Disk, nächste freie ID ab 200), reicht die GPU durch, installiert Treiber + tamserve in der VM und startet den Dienst. Am Ende stehen **URL und Token** in der Summary. Dauert je nach Netz/GPU 10–30 Minuten (PyTorch-Download, SAM-3-Gewichte 3,5 GB).

**Schritt 3 – SAM-3-Login (für die Namenssuche, einmalig nötig):**

SAM 3 („finde alle Schweine“) liegt hinter Metas Lizenz bei Hugging Face:

1. Lizenz auf <https://huggingface.co/facebook/sam3> akzeptieren (kostenloses HF-Konto)
2. Token erzeugen: <https://huggingface.co/settings/tokens> (Read-Recht genügt)
3. Token-Datei anlegen und in die VM übernehmen:

```bash
printf '%s' 'DEIN_TOKEN' > /root/hf-token.txt && chmod 600 /root/hf-token.txt
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)" -- --update --hf-token-file /root/hf-token.txt
```

Ohne Token läuft die Installation trotzdem durch: Die Web-Oberfläche ist da, aber die **Namenssuche bleibt aus** (tamserve kann dann nur Objekten folgen, die man per Klick markiert – im Server-Modus also praktisch nicht nutzbar). Der Installer warnt am Ende mit genau diesem Befehl.

**Dann im Browser:** Die Summary-URL öffnen (`http://<VM-IP>:8000/?token=…`), Kamera hinzufügen (RTSP-Adresse + Suchbegriffe wie `pig, person`) – fertig.

---

## Voraussetzungen

| Was | Brauchst du | Warum |
|---|---|---|
| **Proxmox VE** | 8 oder 9, x86_64-Host, root-Shell | VM-Erzeugung, Passthrough, cloud-init |
| **NVIDIA-GPU** | **Ampere oder neuer** (RTX 3060/4060, A2000 …), mind. 8 GB VRAM empfohlen | tamserve läuft auf CUDA. Ältere Karten ohne bf16 (GTX 1660, T4) sind laut Upstream dramatisch langsam. Kein AMD/Intel – nur NVIDIA. |
| **IOMMU** | Intel VT-d bzw. AMD-Vi im BIOS/UEFI **an**, Host-Reboot nach `--prepare-host` | Sonst kann die Karte nicht an die VM gegeben werden |
| **Hugging-Face-Konto** | kostenlos, SAM-3-Lizenz akzeptiert, Read-Token | Gewichte von SAM 3 sind gated (3,5 GB) |
| **Kameras** | RTSP-fähige IP-Kameras im selben LAN (PoE bevorzugt), fester Blickwinkel | tamserve liest den Videostrom per RTSP (OpenCV) |
| **Speicherplatz** | VM-Disk 48 GB (anpassbar per `--disk`) | Debian + NVIDIA-Treiber + PyTorch-CUDA + SAM-3-Gewichte + Compile-Cache |
| **Netz** | VM im LAN mit DHCP (oder `--ip` statisch) | Kameras und Browser müssen die VM erreichen |

> **Keine NVIDIA-GPU?** Der Installer bietet `--gpu none` (CPU-Demo-Modus). Der ist ehrlich nur zum Ausprobieren von Oberfläche/API brauchbar – für Live-Kameras viel zu langsam. Für den Stall ohne NVIDIA-GPU ist ein klassischer Ansatz (z. B. Frigate mit Intel-iGPU/Coral + Objektdetektor) sinnvoller; tamserve ist auf die tiefe Objekterkennung per SAM 3 auf der GPU spezialisiert (dafür braucht es **kein Training** – „pig“ geht einfach so, siehe unten).

---

## Was man damit wirklich machen kann

tamserve ist eine **Tracking-Engine** für SAM 2/EdgeTAM + SAM 3: Ein einziges Modell pro GPU verfolgt gleichzeitig alle Objekte auf allen Kameras – statt wie üblich pro Kamera eine eigene Modellkopie. Ergebnis pro Objekt und Frame: ID, Name, Bounding-Box, Fläche und auf Wunsch die exakte Pixel-Maske. Es ist **keine** Überwachungskamera-Software mit Aufnahme, Zeitstrahl oder Alarmierung – diese Teile kommen aus der API (siehe Punkt 2) bzw. einer parallelen NVR (z. B. Frigate für Aufzeichnung).

### 1. Live verfolgen, was du benennst

Der Server-Modus (`tamserve serve`, hier installiert) ist der Kern:

- **Im Browser**: Kameras hinzufügen (Name, RTSP-Adresse, Begriffe), Live-Bild mit Umrandungen und Labels, pro Kamera FPS und Tieranzahl im Blick. Begriffe lassen sich **während der Laufzeit ändern** („such jetzt zusätzlich nach `person`“).
- **Zwei Wege, ein Ziel**:
  - **Per Name** (SAM 3, braucht HF-Token): Du schreibst z. B. `pig`, `cow`, `person`, `the white pig` – SAM 3 findet alles Passende im Bild, EdgeTAM verfolgt es danach günstig Frame für Frame. Neu hinzukommende Tiere werden automatisch aufgenommen, verschwundene losgelassen.
  - **Per Punkt/Box** (ohne SAM 3, als Bibliothek): Ein Detektor oder ein Klick im Bild sagt „hier ist das Objekt“, der Tracker folgt ihm. Im Web-Server ist das nicht der Hauptweg – der setzt auf Namen.
- **Persistenz**: Kameras (inkl. RTSP-Passwörter) überleben Neustarts (`cameras.json`, nur für den Dienst lesbar).
- **Ruhige Kameras billiger**: Mit `--still` (Installer: `--still`) schaut das System bei unverändertem Bild nur selten nach – ideal für feste Stallkameras, in denen sich die meiste Zeit nichts bewegt. Per Kamera geht auch `look_every` (z. B. alle 15 Frames statt 3 suchen → mehr Kameras pro GPU, neue Tiere werden später entdeckt).

### 2. Events auswerten: Zählen, Aktivität, Alarme selbst bauen

Darüber wird tamserve erst zum Werkzeug im Stall. Die API liefert live:

```bash
curl -N -H "Authorization: Bearer <TOKEN>" "http://<VM-IP>:8000/api/events"
# event: frame
# data: {"camera": "stall1", "frame": 1840, "objects": [
#   {"id": 3, "name": "pig", "box": [412, 118, 561, 483], "area": 31250}, ...]}
```

- **`/api/events`** (Server-Sent Events): pro Frame und Objekt ID, Begriff, Box, Fläche; mit `?masks=1` zusätzlich die exakte Maske (COCO-Format). Daraus baust du z. B. Aktivitätsindex pro Tier/Bucht, Liegezeiten (Maske über Fressplatz/Wanne), „Tier liegt seit X Minuten reglos“ → Alarm per Telegram/Home Assistant/eigener Logik.
- **`/api/cameras`**: Zustand jeder Kamera (tracking, reconnecting …), FPS, Anzahl pro Begriff – für eine Statusanzeige/Dashboard.
- **`/api/cameras/<name>/live.mjpg`** und **`/picture.jpg`**: Das verfolgte Bild als MJPEG-Strom bzw. Schnappschuss – passt direkt in Dashboards, Tablet an der Stalltür oder Home Assistant (Generic-Camera).
- **Status-Events**: Kamera abbricht/kommt zurück, Datei zu Ende usw.

Was tamserve **nicht** mitbringt: fertige Alarme, Schwellenwerte, Zonen-Logik, Retention. Das ist gewollt schlank – die Events sind der Baukasten, die Regeln schreibst du selbst (kleines Skript auf einem beliebigen System, das `/api/events` abonniert).

### 3. Video-Dateien offline auswerten

In der VM liegt auch das Kommando für Aufzeichnungen (z. B. Export aus der NVR):

```bash
qm guest exec <VM-ID> -- /opt/tamserve/venv/bin/tamserve track video.mp4 --names pig person --video
```

Es schreibt `tracks/<name>.json` (alle Objekte aller Frames: Box, Maske, stabile Nummer, COCO-Format) und auf Wunsch `<name>.tracked.mp4` mit eingezeichneten Tieren. Sinnvoll für: Kalbe-/Abferkel-Beobachtung im Nachhinein auswerten, Verhaltensprotokolle, Fehlersuche („warum hat die Kuh gestern Nacht unruhig gewirkt?“).

### 4. Als Python-Bibliothek (Punkt-Modus, eigener Code)

Wer selbst programmieren will, nutzt tamserve in der VM als Bibliothek: Frames rein (`engine.step(frames, prompts)`), Masken raus – Quelle egal (OpenCV/RTSP, Datei, eigener Detektor). SAM 3 ist optional: Mit einem eigenen Detektor (z. B. YOLO) als „Finder“ und EdgeTAM als Folger geht es auch ohne HF-Token – dann bist du für die Erkennungsqualität selbst verantwortlich. Der Installer installiert das Paket komplett; Beispiele stehen im Upstream-README.

### 5. Mehrere GPUs / Remote-Worker

Der Server kann Kameras auf GPUs **anderer Maschinen** verteilen (`tamserve worker` dort, `--workers` hier). Für den Stallbetrieb mit einer Karte nicht nötig, aber der Weg, wenn z. B. 12+ Kameras an einer Karte nicht mehr reichen: zweite Karte/ein zweiter Rechner als Worker, gleiche Oberfläche.

---

## Einsatzfälle Stall & Hof: sinnvoll / bedingt / nicht sinnvoll

Ehrliche Einordnung – tamserve sieht **Formen und Bewegung**, keine Gesundheit:

### ✅ Sinnvoll

| Einsatz | So geht’s |
|---|---|
| **Anwesenheit & grobe Anzahl pro Bucht** | Prompt `pig`/`cow` pro Kamera; `/api/cameras` zeigt die Anzahl. Gut bei übersichtlicher Bucht ohne Dauer-Liegehaufen. |
| **Aktivitätsbudget** | Aus Box-Bewegung + Maskenfläche pro Objekt: Wie viel bewegt sich die Gruppe, wann ist Ruhe? Vergleiche Tag/Nacht, Fütterungszeiten. |
| **Liegen/Fressen an festen Plätzen** | Masken/Boxen gegen definierte Zonen im Bild rechnen (eigene Logik auf den Events): Zeit am Trog, Zeit in der Liegeecke. |
| **Abferkel-/Kalbe-Unruhe beobachten** | Tier wird unruhig, steht auf/liegt wiederholt, läuft Kreise → Aktivitäts-Spitze im Event-Strom + Live-Bild/Schnappschuss („Tier seit 20 min in Geburtshaltung/wechselnd“ als Hinweis, keine Diagnose). |
| **„Person im Stall nachts“** | Prompt `person` mitführen: Alarm, wenn nachts jemand in der Bucht ist. |
| **Rinder auf der Weide / am Gatter** | Große, getrennte Tiere, fester Kamerablick: Tracking stabil, Anwesenheit am Gatter/Tränke gut messbar. |
| **Verhalten im Nachhinein** | `tamserve track` auf Aufzeichnungen: Vergleiche Verhalten vor/nach Futterumstellung, Stallumbau etc. |

### ⚠️ Bedingt sinnvoll (mit Vorsicht/Daten prüfen)

| Einsatz | Einschränkung |
|---|---|
| **Einzeltiere über Stunden/Tage verfolgen** | Die ID gilt pro Kamera und nur, solange das Tier gesehen wird. Nach Verdeckung > `hold` (Default 300 Frames) oder beim Liegehaufen übereinander kommen Tiere unter neuer Nummer zurück. Für „dieses eine Tier über den Tag“ eher grob. |
| **Exakt zählen** | Tiere, die sich decken (Ferkelhaufen, Kühe hintereinander), werden gezählt wie sie sichtbar sind – verdeckte Tiere fehlen, ID-Wechsel verfälschen Zählungen. Als Trend („deutlich weniger sichtbar als sonst“) brauchbar, als Inventur nicht. |
| **Krankheits-Hinweise** | „Tier bewegt sich seit 2 Stunden deutlich weniger als sonst“ ist ein valider Hinweis für den Blick des Landwirts – aber keine Diagnose. Lahmheit, Fieber, Mastitis sieht kein Tracking. |
| **Nachts per IR** | Schwarz-Weiß-IR-Bilder müssen mit den Prompts funktionieren – vor Ort mit einer Kamera testen (Restlicht/Wärmebild hilft oft mehr). |

### ❌ Nicht sinnvoll / falsches Werkzeug

- **Tieridentität über Kameras und Tage** (Ohrmarke/Face-Re-ID): tamserve nummeriert pro Kamera neu; es gibt keine Wiedererkennung über Ansichten hinweg.
- **Gesundheitsdiagnose, Gewicht, Futteraufnahme exakt**: braucht Sensoren/Modelle anderer Art.
- **Videoaufzeichnung & Archiv**: tamserve zeichnet nicht auf. Für Aufzeichnung Frigate/ZoneMinder/NVR parallel betreiben und tamserve als Analyse-Schicht darüber/daneben nutzen.
- **Pan-Tilt-Kameras als Tracking-Basis**: Schwenkende Bilder machen Verfolgung schwerer (und `--still` unbrauchbar). Feste Kameras sind der Sweet Spot.

### Praxis-Tipps für den Stall

- **Feste Kamera, Übersicht, eine Bucht pro Kamera** – kein Zoom ins Detail, dafür komplette Fläche.
- **Substream nutzen** (meist `stream1`/`subtype` 720p): Weniger Bandbreite, tamserve braucht keine 4K fürs Tracking; 3–5 fps pro Kamera reichen für Schweine/Rinder (System teilt sich die GPU-FPS auf alle Kameras).
- **Begriffe englisch und einfach testen**: erst `pig`/`cow`, dann `pig lying down`, `white pig` u. ä. ausprobieren – was das Modell sauber findet, hängt vom Licht/Blickwinkel ab.
- **Prompts können doppelt finden**: Wer gleichzeitig `chicken` und `rooster` sucht, bekommt denselben Vogel ggf. doppelt. Begriffe sparsam halten.
- **Licht schlägt Modell**: Streiflicht, spiegelnde Tränken, Fliegen auf der Linse und Spinnweben kosten mehr Genauigkeit als jede Einstellung. Kamera erreichbar montieren (Reinigung!).
- **Strom/PoE & Kabelschutz** im Stall einplanen (Nagetiere!). tamserve ist nur die Software auf der sonnigen Seite.

---

## Weitere sinnvolle Einsatzfälle

Außerhalb des Stalls ist das Muster „viele Kameras, ein Modell, Objekte per Name“ stark, z. B.:

- **Werkstatt/Lager**: `forklift`, `person`, `pallet` – wer ist wo, steht was im Weg?
- **Wildtier-/Weidekameras**: Tiere zählen/bewegen sich im Revier, ohne dass jemand Stunden Material sichten muss.
- **Haustier**: Hund/Katze an der Tür, im Garten – „ist jemand da?“ plus Live-Bild aufs Handy.
- **Sport/Training**: Spieler/Ball auf dem Platz verfolgen (Masken für Auswertung), auch hier gilt: feste Kamera, gute Übersicht.
- **Forschung/Labor**: Verhalten von Versuchstieren über lange Zeiträume – genau die „wildlife and lab monitoring“-Nische, für die das Upstream-Projekt gebaut ist.

Gemeinsamer Nenner aller sinnvollen Fälle: **wenige, feste Kameras mit guter Übersicht; wenige Begriffe; viele Objekte gleichzeitig** – dort gewinnt das geteilte Modell.

---

## Leistung: was die GPU schaffen muss

Alle Zahlen vom Upstream (RTX 4090, EdgeTAM, 1 Objekt/Kamera) – auf deiner Karte entsprechend kleiner, mit SAM-3-Namenssuche ist der Durchsatz begrenzt (die „Looks“ kosten):

| Szenario | 1 Kamera | 6 Kameras | 16 Kameras |
|---|---|---|---|
| Server (Name-Suche, RTX 4090) | ~18 fps | ~4–5 fps/Kamera | ~1–2 fps/Kamera |
| Nur Folgen nach Punkt/Box (RTX 4090) | 219 fps total | 323 fps bei 8 Kameras | 321 fps bei 64 Kameras (5,7 GB VRAM) |

Wichtig für den Stall: **Es zählen nicht 25 fps**, sondern ob die Tiere erkennbar verfolgt werden. 3 fps bei ruhigen Schweinen/Rindern sind völlig ausreichend – der Rest ist GPU für die Erkennungs-Looks. Faustregeln:

- **RTX 3060 (12 GB) / 4060 / A2000**: 2–6 Stallkameras à 720p/Substream, 3–5 fps – realistischer Sweet Spot.
- **RTX 4070/4080/4090**: deutlich mehr Kameras oder höhere FPS (`look_every` kleiner), auch mit mehreren Begriffen pro Kamera.
- **--compile** macht das Folgen ~25 % schneller, kostet aber ~20 min beim allerersten Start (danach ~95 s). Für den Test ohne `--compile` starten; per `--update --compile` nachziehen.
- **--still** ist der Sparhebel für ruhige Stallkameras: unveränderte Bilder werden kaum untersucht.
- VRAM: EdgeTAM-Folgen braucht bei 8 Kameras nur ~2,2 GB; mit SAM 3 und mehreren Kameras mehrere GB – 8 GB Karten sind das sinnvolle Minimum, 12 GB komfortabel.

CPU-Modus (`--gpu none`) ist nur Demo: SAM 3 per CPU-Ausweichpfad ist Größenordnungen langsamer.

---

## Optionen

Aufruf jeweils als Einzeiler mit Zusatz hinter dem schließenden Anführungszeichen, z. B.:

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)" -- --id 210 --gpu 0000:01:00.0 --still
```

| Option | Default | Bedeutung |
|---|---|---|
| `--prepare-host` | – | Host für Passthrough einrichten (IOMMU + vfio). **Danach Host neu starten.** Dann Installation normal wiederholen. |
| `--id ID` | nächste freie ab 200 | VM-ID (bei Update/Uninstall/Status explizit möglich) |
| `--hostname NAME` | `tamserve` | VM-Hostname |
| `--storage NAME` | `local-lvm`, sonst größte `images`-Storage | Storage für die VM-Disk |
| `--disk GB` | 48 | Größe der VM-Disk |
| `--cores N` / `--memory MB` | 4 / 12288 | vCPUs / RAM der VM |
| `--bridge BR` | `vmbr0` (sonst erste `vmbr*`) | Netzwerk-Bridge |
| `--ip CIDR` / `--gateway GW` | DHCP | Statische-IP-Variante |
| `--port PORT` | 8000 | Web/API-Port in der VM |
| `--debian 12\|13` | 13 | Debian-Version der VM |
| `--gpu MODE` | `auto` | `auto` = NVIDIA erkennen + durchreichen · `none` = CPU-Demo · PCI-Adresse wie `0000:01:00.0` |
| `--no-gpu-audio` | (Audio wird mitgereicht) | Nur nehmen, wenn qm start mit Audio-Funktion meckert |
| `--model NAME` | `edgetam` | `edgetam` (Default, schnell) · `sam2.1-tiny/small/base-plus/large` (genauer/langsamer) |
| `--compile` | aus | Erster Start ~20 min, danach ~25 % schneller |
| `--still` | aus | Ruhige Kameras billiger verfolgen (Stall: empfohlen) |
| `--tamserve-version V` | neueste | Version pinnen, z. B. `--tamserve-version 0.5.0` |
| `--hf-token-file DATEI` | – | HF-Token-Datei für SAM 3 (auch bei `--update` zum Nachtragen) |
| `--force` | – | Vorhandene VM gleichen Namens löschen + neu anlegen |
| `--yes` | – | Rückfragen überspringen (Uninstall) |
| `--update` | – | Treiber prüfen + tamserve erneuern; Kameras/Token bleiben |
| `--uninstall` | – | VM löschen (inkl. Kamerakonfiguration!) |
| `--status` | – | Status, GPU, SAM-3-Login, URL anzeigen (startet keine gestoppte VM) |
| `--debug` | – | Voller `bash -x`-Trace |

**Beispiele für den Stall:**

```bash
# 4-Kamera-Stall, ruhige Bilder billiger, mittlere GPU:
... " --still --model edgetam

# Große Installation, viele Kameras, Genauigkeit vor FPS:
... " --cores 8 --memory 24576 --disk 80 --compile

# Zweite GPU-Karte an fester PCI-Adresse:
... " --gpu 0000:03:00.0
```

---

## Sicherheit

- Der Dienst lauscht auf `0.0.0.0:8000` **mit Token-Pflicht**. Der Token (64 Hex-Zeichen, wird bei der Installation erzeugt) liegt in der VM unter `/etc/tamserve/token` (0600-Gruppe `tamserve`) und steht in der Installer-Summary. Web-UI: URL mit `?token=…` einmal öffnen – der Browser merkt ihn sich.
- **Nie ins Internet exponieren**: tamserve kann kein HTTPS. Nur im LAN, per VPN (WireGuard/Tailscale) oder hinter eigenem Reverse-Proxy mit TLS betreiben. Wer den Token kennt, kann Kameras umbiegen und RTSP-Streams ansehen – wie ein Passwort behandeln.
- Die Kamera-Liste (`cameras.json`) enthält **RTSP-Passwörter im Klartext** (in der VM, Dateirechte 0600 für root/dienst). VM-Backups entsprechend vertraulich behandeln.
- Der HF-Token wird nur als Datei in die VM kopiert, dort in `/etc/tamserve/tamserve.env` (0600) geschrieben und die Kopie in der VM gelöscht. Er steht nicht in Prozesslisten oder Logs des Installers.
- `--prepare-host` sperrt den Host-NVIDIA-Treiber und entfernt die GPU vom Host (Konsole ohne GPU). Das ist für dedizierte Server gewollt; auf einem Host, der die GPU auch für anderes (z. B. Jellyfin-Transcoding) nutzt, **vorher planen** – eine Karte kann nur in einer VM treiben.

---

## Fehlerbehebung

| Symptom | Ursache / Fix |
|---|---|
| Installer: „IOMMU ist AUS“ | VT-d/AMD-Vi im BIOS an + `--prepare-host` + **Host rebooten**. Ohne IOMMU-Gruppe in `/sys/bus/pci/devices/<GPU>/iommu_group` kein Passthrough. |
| Installer: „GPU wird vom Host-Treiber genutzt“ | `--prepare-host` ausführen + rebooten (vfio-pci übernimmt danach beim Boot). |
| `qm start` schlägt mit hostpci fehl | IOMMU-Gruppe enthält fremde Geräte (z. B. USB-Controller im selben Slot-Bus) oder Karte braucht die Audio-Funktion mit: `qm set <ID> --hostpci1 <…>.1,pcie=1` (besitzt der Installer per Default). `--no-gpu-audio` ist der umgekehrte Fall. |
| VM startet, `nvidia-smi` leer | Treiber-Reboot abwarten (Installer macht einen), dann prüfen: `qm guest exec <ID> -- lspci -nn \| grep -i nvidia` muss die Karte zeigen, sonst Passthrough falsch. Secure Boot in der VM ist bei Debian-Treibern kein Thema (kein DKMS-Signing nötig). |
| Web-UI geht, aber keine Tiere werden gefunden | SAM-3-Token fehlt/falsch (Summary & `--status` zeigen „SAM-3-Login fehlt“), oder RTSP-URL falsch (Substream statt Hauptstrom testen), oder Begriffe passen nicht zum Bild (erst einfache englische Wörter, Licht prüfen). |
| HTTP 401 überall | Token fehlt/falsch: URL aus der Summary mit `?token=…` öffnen bzw. Header `Authorization: Bearer <TOKEN>` senden. |
| Erste Kamera „hängt“, FPS ~0 | RTSP-Zugang aus der VM testen: `qm guest exec <ID> -- python3 -c "import cv2; ..."` bzw. in der Web-UI Zustand `reconnecting` lesen; Sonderzeichen in RTSP-Passwörtern URL-kodieren (`@`, `:`, `/` im Passwort → `%40` etc.). |
| „SAM 3 Zugriff“ schlägt bei der Installation fehl | Lizenz für `facebook/sam3` im HF-Konto akzeptieren und Read-Token nehmen, dann `--update --hf-token-file …` wiederholen. |
| Tiere werden gefunden, aber IDs „springen“ | Normal bei Verdeckungen/Liegehaufen: `hold` verlängern und `look_every` senken (mehr FPS) hilft begrenzt; für exakte Einzelverfolgung ist tamserve das falsche Werkzeug (siehe Grenzen). |
| GPU-Karte wird warm bei 0 Kameras | Worker läuft trotzdem (Modell im VRAM). Bei `--still` und ohne Kameras minimal; für Dauer-Ruhepause VM stoppen (`qm stop`). |

Logs: `qm guest exec <VM-ID> -- journalctl -u tamserve -e` · Installations-Log der VM: `/var/log/tamserve-setup.log` · Installer-Log: `/tmp/tamserve-installer-<Zeit>.log` auf dem Host.

---

## Deinstallieren & Host-Vorbereitung rückgängig machen

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/TamServerCameraServe/main/install/tamserve.sh)" -- --uninstall --yes
```

Löscht die VM (inkl. Kamerakonfiguration, Token, Modell-Caches). Die Host-Anpassungen aus `--prepare-host` (vfio-Bindung, gesperrte Host-Treiber, IOMMU-Parameter) bleiben bestehen – sie sind harmlos, solange die GPU nicht wieder vom Host genutzt werden soll. Zum vollständigen Rückbau: `/etc/modprobe.d/vfio.conf` und `blacklist-nvidia-host.conf` von TamServerCameraServe entfernen, IOMMU-Parameter aus grub/cmdline nehmen, `update-grub` bzw. `proxmox-boot-tool refresh`, `update-initramfs -u -k all`, Host rebooten – danach lädt der Host-NVIDIA-Treiber wieder normal.

Der persistente VM-SSH-Schlüssel liegt auf dem Host unter `/root/.tamserve-vm/` und kann bei Bedarf zusammen mit der VM gelöscht werden.

---

## Lizenzhinweise

- **tamserve** (dieser Installer installiert es von PyPI): Apache-2.0. Upstream: <https://github.com/aryamandarda/tamserve>
- **EdgeTAM / SAM 2.1** (Tracking-Modelle): Apache-2.0 (Meta).
- **SAM 3** (Namenssuche): eigene Meta-Lizenz, Gewichte gegated auf Hugging Face (`facebook/sam3`) – vor produktiver Nutzung die dortigen Bedingungen lesen. Diese Installation holt SAM 3 nur mit deinem Token und deiner Akzeptanz.
- **Dieser Installer** (TamServerCameraServe): siehe Repo-Metadaten; er selbst enthält keine Modellgewichte und keinen Upstream-Code, sondern richtet eine VM ein und installiert tamserve aus dem offiziellen Paket.
