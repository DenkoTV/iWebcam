# iPhone Webcam für OBS

Eine eigene iOS-App, die das iPhone im lokalen Netz als 4K-Webcam für OBS nutzbar macht, mit möglichst wenig Verzögerung.

**Stand:** Prototyp (Meilenstein 2). Die App nimmt mit der Rückkamera auf, kodiert in Hardware (HEVC oder H.264, ohne B-Frames, Low-Latency-Modus), verpackt das Video als MPEG-TS und sendet es per SRT. OBS empfängt den Stream vorerst über die eingebaute Medienquelle. Ein eigenes OBS-Plugin mit noch weniger Latenz folgt später.

## So funktioniert es

```
iPhone: Kamera (AVFoundation) -> Hardware-Encoder (VideoToolbox) -> MPEG-TS -> SRT-Listener :9000
                                                                                     |
                                                                       WLAN / LAN    v
PC:                                                   OBS-Medienquelle (SRT-Caller, ffmpeg)
```

Das iPhone wartet auf Port 9000, OBS verbindet sich dorthin. Kodiert wird erst, wenn OBS verbunden ist; das spart Akku und Wärme.

## App bauen (ohne Mac)

Die App wird in der Cloud mit GitHub Actions gebaut:

1. Bei jedem Push auf `main` startet der Workflow **„iOS-App bauen“** (Reiter *Actions*). Manuell geht es über *Run workflow*.
2. Nach ca. 10 Minuten (beim ersten Mal etwas länger, weil libsrt gebaut wird) liegt unten im Lauf das Artefakt **iPhoneWebcam-ipa**.
3. Herunterladen und entpacken. Darin liegt `iPhoneWebcam.ipa` (unsigniert).

## Auf dem iPhone installieren (Windows, kostenlose Apple-ID)

1. [Sideloadly](https://sideloadly.io/) installieren. Es braucht die Apple-Geräte-App bzw. iTunes von Apple, damit Windows das iPhone erkennt.
2. iPhone per Kabel anschließen, in Sideloadly die IPA-Datei wählen, mit deiner Apple-ID anmelden, *Start*.
3. Auf dem iPhone: *Einstellungen › Allgemein › VPN und Geräteverwaltung* › deiner Apple-ID vertrauen.
4. Ab iOS 16 zusätzlich den Entwicklermodus einschalten: *Einstellungen › Datenschutz und Sicherheit › Entwicklermodus*.

Mit einer kostenlosen Apple-ID läuft die App 7 Tage, danach einfach erneut mit Sideloadly installieren.

## In OBS empfangen

1. App öffnen, Auflösung, fps, Codec und Bitrate wählen, **Starten** tippen. Beim ersten Mal nach Kamera- und Netzwerkzugriff gefragt werden und beides erlauben.
2. Die App zeigt eine Adresse wie `srt://192.168.1.23:9000?mode=caller&latency=40000`.
3. In OBS: *Quelle hinzufügen › Medienquelle*:
   - **Lokale Datei**: aus
   - **Eingabe**: die Adresse aus der App
   - **Eingabeformat**: `mpegts`
   - **Netzwerkpuffer**: 0 MB
   - **Hardware-Dekodierung verwenden, falls verfügbar**: an
   - **Wiedergabe neu starten, wenn Quelle aktiv wird**: aus
   - **Neu verbinden**: an, Verzögerung 1 s
   - **FFmpeg-Optionen**: `fflags=nobuffer flags=low_delay`
4. PC und iPhone müssen im gleichen Netz sein. Am besten: PC per Kabel am Router, iPhone im 5-GHz-WLAN.

Ruckelt das Bild oder bricht ab, in der Adresse `latency=40000` auf `80000` oder `120000` erhöhen (Wert in Mikrosekunden) oder die Bitrate senken.

## Aufbau des Repositorys

| Pfad | Inhalt |
| --- | --- |
| `ios/App/` | Swift-Quellcode der App |
| `ios/project.yml` | Projektbeschreibung für XcodeGen (daraus entsteht das Xcode-Projekt) |
| `scripts/build-srt-ios.sh` | baut [libsrt](https://github.com/Haivision/srt) für iOS |
| `.github/workflows/ios.yml` | Cloud-Build der unsignierten IPA |

## Nächste Schritte

- Latenz messen und einstellen (Ziel unter 120 ms mit der Medienquelle)
- Eigenes OBS-Plugin für Windows mit Hardware-Dekodierung und kleinem Puffer (Ziel unter 100 ms)
- Automatische Erkennung im Netz (Bonjour) und Kamerasteuerung aus OBS (Objektiv, Fokus, Belichtung, Zoom, Licht)
- USB-Verbindung, Ton vom iPhone
