# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**My-Suite:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/de.md) · [My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/de.md) · [My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/de.md)

My Explorer ist ein nativer Dateimanager für macOS. Er verbindet Ordnerbaum, Tabs, Befehlsleiste und mehrere Ansichten mit Papierkorb, Volumes, iCloud und den Apps des Mac.

![Fotoordner in der Ansicht „Große Symbole“ mit Miniaturen, einem ausgewählten Foto und geöffnetem Vorschaubereich](docs/screenshots/navigation-de.png)

## Installieren

Öffne die DMG-Datei, kopiere **My Explorer** in den Ordner **Programme**, wirf das Image aus und öffne die App. Die veröffentlichten Versionen sind mit Developer ID signiert und von Apple notarisiert. [Für Mac herunterladen](https://github.com/leoars/my-explorer/releases/latest)

Erfordert macOS 14 oder neuer, auf Apple Silicon oder Intel. Wenn du von einer früheren Version aktualisierst, fragt macOS möglicherweise erneut nach den Datenschutzberechtigungen und nach dem Zugriff auf die Passwörter, die die App im Schlüsselbund gesichert hat.

Um My Explorer, My Notepad, My Paint und My Calc auf einmal zu installieren, nutze das [Installationsprogramm der My-Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/de.md).

## Funktionen

### Navigation

- Ordnerbaum mit Benutzerordner, Schreibtisch, Dokumente, Downloads, Bilder, Musik, Videos, Dieser Mac, Volumes, Cloud-Speicher, Gesicherte Suchen, iPhone und iPad sowie Papierkorb.
- **iCloud Drive** und der lokale **Dropbox**-Ordner haben eigene Zeilen im Ordnerbaum, wenn sie auf diesem Mac vorhanden sind. Es sind die Ordner, die macOS und die Dropbox-App auf dem Mac führen; My Explorer verbindet sich mit keinem der beiden Dienste.
- **Favoriten** und **Zuletzt geöffnet** belegen im Baum je eine Zeile und öffnen ihre Ordner in der Liste. Die Liste lässt sich nach Spalten sortieren oder in der Reihenfolge der Gruppe lassen, und Favoriten werden durch Ziehen in der Liste geordnet. Auch Cloud-Ordner können Favoriten sein.
- Ein Bereich **Tags** im Baum, mit den Systemfarben und den bereits gesehenen Tags: Ein Klick sucht auf dem Mac nach den Objekten mit diesem Tag.
- Tabs, jeder mit eigenem Verlauf, eigener Auswahl, Sortierung und eigenem Filter. Die Taste für einen neuen Tab steht direkt hinter dem letzten Tab.
- Mehrere Fenster: **Datei › Neues Fenster** (⌘N) oder das Menü des Dock-Symbols öffnet ein weiteres Fenster im Ordner des vorderen Fensters, mit eigenen Tabs.
- Eine einzige Adressleiste: Sie zeigt den anklickbaren Ordnerpfad und wird beim Anklicken zum Pfad als Text, mit Vorschlägen während der Eingabe. Der Pfad einer Datei, etwa `~/Documents/Notizen.txt`, öffnet ihren Ordner mit der Datei ausgewählt.
- **Zurück**, **Vorwärts**, **Übergeordneter Ordner** und **Aktualisieren**. Die Liste aktualisiert sich von selbst, wenn sich Dateien außerhalb der App ändern.
- **Diesen Ordner filtern** nach Namen und **Dateien suchen…** nach Name, Erweiterung, Inhalt, Datum und Tags, in diesem Ordner oder auf dem gesamten Mac. Suchen lassen sich im Baum sichern.
- Menüs im Fenster (My Explorer, Datei, Bearbeiten, Ansicht, Navigation, Fenster, Hilfe), zusätzlich zur Menüleiste von macOS.
- Auf das Dock-Symbol gezogene Ordner und Dateien öffnen sich in einem Tab. Unter Optionen › Allgemein lässt sich „Im Finder zeigen“ anderer Apps in My Explorer öffnen.

### Ansichten und Sortierung

- Fünf Modi, die sich die App für jeden Ordner merkt: **Details**, **Liste**, **Kleine Symbole**, **Große Symbole** und **Galerie**.
- In „Große Symbole“ und in der Galerie erscheinen Fotos und Videos als Miniaturen.
- **Sortieren** nach Name, Änderungsdatum, Typ oder Größe, aufsteigend oder absteigend.
- In „Details“ änderst du durch Ziehen der Spaltenköpfe die Reihenfolge oder die Breite der Spalten.
- **Gruppieren nach** Name, Typ, Änderungsdatum, Größe oder Tag, in „Details“ und in den Symbolansichten, mit Datumsgruppen (Heute, Gestern, Anfang dieser Woche…). Gruppen lassen sich mit einem Klick zuklappen, und die Wahl wird pro Ordner gespeichert.
- Die Farben der Finder-Tags erscheinen neben dem Namen in der Liste und unter den Symbolen.
- **Übersicht** mit der Leertaste, wie im Finder.
- **Ausgeblendete Elemente** und **Dateinamenerweiterungen** im Menü „Ansicht“.

![Dokumentenordner in der Ansicht „Details“ mit den Spalten Name, Änderungsdatum, Typ und Größe](docs/screenshots/details-de.png)

### Dateioperationen

- Befehlsleiste mit **Neu**, **Ausschneiden**, **Kopieren**, **Einfügen**, **Umbenennen**, **Teilen** und **Löschen**.
- **Neu** › Ordner, Textdatei, PNG-Bild, JPEG-Bild oder Markdown-Datei legt das Objekt direkt in der Liste an, mit bearbeitbarem Namen: Eingabe behält den Namen, Esc verwirft das Objekt. In einer Cloud oder auf einem Server bietet **Neu** › nur Ordner.
- Dasselbe **Neu** › steht im Menü einer leeren Stelle der Liste und in der Seitenleiste im Menü eines Ordners, eines Volumes oder einer Cloud-Verbindung, wo es das Objekt im angeklickten Ordner anlegt. Die Liste lässt nach dem letzten Objekt immer etwas Platz frei, damit man auch in einem vollen Ordner noch eine freie Stelle anklicken kann.
- Ausgeschnittene Objekte erscheinen abgeblendet, bis sie eingefügt werden.
- Kopieren und Bewegen mit Fortschritt, Pause und Überprüfung. Wenn der Name bereits vorhanden ist: ersetzen, Ordner zusammenführen, beide behalten oder überspringen.
- Kopier-, Verschiebe- und Löschvorgänge laufen gleichzeitig: je eine Zeile im Fortschrittsfenster, mit eigenem **Anhalten** und **Abbrechen**. Ein Vorgang an Objekten, die ein anderer gerade verwendet, wartet und startet von selbst.
- **Rückgängig** für bis zu 20 Kopier-, Verschiebe- und Löschvorgänge der Sitzung.
- Umbenennen an Ort und Stelle mit F2 oder mit einem langsamen zweiten Klick auf den Namen. Sind mehrere Objekte ausgewählt, benennst du alle auf einmal um, wie im Finder: Text ersetzen, Text hinzufügen oder nummerieren, mit Vorschau.
- **Duplizieren** und **Verknüpfung erstellen**, das neben dem Objekt einen Finder-Alias anlegt.
- Beim Ziehen öffnet kurzes Verweilen auf einem Ordner diesen, und Verweilen auf einem anderen Tab wechselt zu ihm.
- Papierkorb im Baum, auf den du Dateien aus der Liste ziehen kannst, mit **Zurücklegen**, **Endgültig löschen…** und **Papierkorb entleeren…**.
- Nach dem Löschen ist das nächste Objekt ausgewählt: erneutes Drücken von Del löscht auch dieses. Das lässt sich in den Optionen abschalten.
- Fehlt die Berechtigung, einen Ordner in den Papierkorb zu legen, fragt macOS nach dem Administratorpasswort, wie im Finder. Verweigert der Datenschutz von macOS (etwa in iCloud Drive ohne Festplattenvollzugriff), erklärt die App das und öffnet die Einstellung.
- **Als ZIP komprimieren** und **ZIP entpacken**. Das ZIP erhält den Namen der Datei ohne Endung, und gleichnamige Dateien kommen in dasselbe ZIP.
- Ein ZIP auf diesem Mac öffnet sich als Ordner, im Baum und in der Liste: darin kopieren, einsetzen, bewegen, umbenennen, Ordner anlegen und löschen, mit **Rückgängig**. Nach Änderungen an einer aus einem ZIP geöffneten Datei bietet die App an, das ZIP zu aktualisieren.
- Drag & Drop innerhalb der App, in andere Apps und aus ihnen heraus.
- **Eigenschaften** mit Pfad und Zugriffsrechten; bei einem Volume gesamte, belegte und freie Kapazität. Die Eigenschaften öffnen sich in einem eigenen Fenster, das sich verschieben lässt.
- **Eigenschaften** mehrerer Objekte: Anzahl, Art und Gesamtgröße, einschließlich des Ordnerinhalts.
- **Geschützt** und **Kommentare** in den Eigenschaften, wie im Finder. Ein geschütztes Objekt fragt nach einer Bestätigung, bevor es in den Papierkorb kommt.
- **Öffnen mit**, mit den Apps, die die ausgewählten Dateien öffnen, **Andere …** und dem Wechsel der Standard-App für den Dateityp.
- **Teilen…** (auch per AirDrop), **Finder-Tags bearbeiten…** und **Pfad kopieren**.
- Schnellaktionen für Bilder und PDFs: drehen, in JPEG oder PNG konvertieren und PDF erstellen.

### Makros

- **Makro aufzeichnen** zeichnet die Tasten auf, die Sie in den Fenstern von My Explorer drücken; **Aufzeichnung beenden** fragt nach einem Namen. Klicks werden nicht aufgezeichnet.
- **Makro ausführen** wiederholt das ausgewählte Makro im vorderen Fenster. Der Pfeil daneben listet die Makros nach Namen, um eines auszuwählen, umzubenennen oder zu löschen.
- In den Optionen wählen Sie, ob ein Makro die Pausen zwischen den Tasten behält oder die Tasten nacheinander ausführt, so schnell die App folgen kann.
- Shift+1 bis Shift+0 führen die Makros 1 bis 10 für die ausgewählten Objekte aus.

### Vorschaubereich und Medienbetrachter

- Der Vorschaubereich zeigt Bilder, Video und Audio mit Wiedergabesteuerung, PDFs zum Blättern und alle übrigen Typen über die Übersicht (Quick Look).
- AVI-Videos (H.264, HEVC oder Motion JPEG, mit PCM-, AAC- oder MP3-Ton) laufen im Vorschaubereich und im Viewer, ohne langwierige Umwandlung.
- Markdown-Dateien erscheinen im Vorschaubereich formatiert (Überschriften, Listen und Aufgabenlisten, Tabellen, Code mit Syntaxhervorhebung, Fußnoten, Bilder aus demselben Ordner), mit einem Schalter für den Quelltext. Bilder aus dem Netz werden nicht geladen, und Links öffnen sich nur per Klick.
- Code- und Konfigurationsdateien erscheinen im Vorschaubereich farbig. JSON wird mit Einrückung neu angeordnet, mit einklappbaren Ebenen und einem Umschalter zum Text, wie er geschrieben ist; eine HTML-Datei erscheint als Seite, mit deaktivierten Skripten und ohne jeden Netzwerkzugriff, und ein Link ins Web wird erst geöffnet, nachdem du seine Adresse bestätigt hast.
- CSV- und TSV-Dateien erscheinen als Tabelle, mit feststehender Kopfzeile beim Scrollen der Zeilen und einem Umschalter zum Text.
- ZIP, TAR, 7z, RAR und andere Archive zeigen die Liste ihres Inhalts mit Größen und Daten, ohne etwas zu entpacken. Patches, Untertitel, Property-Listen und Jupyter-Notebooks erscheinen als lesbarer Text; nichts aus einem Notebook wird ausgeführt.
- Der Betrachter öffnet Bilder, Videos und Audiodateien in einem eigenen Fenster, wechselt mit den Pfeiltasten durch die Dateien des Ordners und zoomt von 1 % bis 800 %.
- Animierte Bilder (WebP, GIF, APNG) werden abgespielt.
- Die automatische Wiedergabe von Videos lässt sich in den Optionen ausschalten.

### Texterkennung (OCR)

- **Text extrahieren…** aus Bildern und gescannten PDFs, mit Spracherkennung, zum Kopieren oder Sichern als TXT.
- **Durchsuchbare PDF erstellen…**, für eine einzelne Datei oder im Stapel mit bis zu 50 Dateien.
- Alles geschieht direkt auf dem Mac.

### iCloud

- Status jedes Objekts in iCloud Drive in der Liste: auf dem Mac, nur online, wird geladen oder wird hochgeladen.
- Eine Datei mit einem Klick laden, mit Fortschritt am Symbol, und **Download von diesem Mac entfernen**.
- Den gesamten Inhalt eines Ordners oder nur die Auswahl laden, mit Rückfrage bei vielen Dateien und einer Speicherplatzreserve, die nie unterschritten wird.

### Cloud-Speicher

- Amazon S3: einen Bucket verbinden, durchsuchen, zwischen Mac und Cloud kopieren, bewegen, Ordner anlegen und löschen. Die Zugangsdaten liegen im Schlüsselbund von macOS.
- Azure Blob Storage und Google Cloud Storage sind experimentell.
- SFTP-Server, mit Anmeldung per Passwort oder per Ed25519- oder ECDSA-Schlüssel ohne Passphrase, wobei der Schlüssel des Servers bei der ersten Verbindung geprüft wird: durchsuchen, öffnen, zwischen Mac und Server kopieren und einsetzen oder ziehen, Ordner anlegen, umbenennen und löschen. Auf dem Server ist das Löschen endgültig.
- Dateien und Ordner aus einer Cloud oder von einem Server lassen sich in den Finder und in andere Apps ziehen: Das Objekt wird dort geladen, wo es abgelegt wird.

### Geschützte Ordner

- **Ordner schützen…** legt einen Ordner in einem mit AES-256 verschlüsselten Tresor ab, der sich mit einem Passwort öffnen lässt. Geöffnet ist er ein gewöhnlicher Ordner an seinem eigenen Ort, für My Explorer und für die anderen Apps.
- Automatische Sperre beim Sperren der Sitzung, beim Ruhezustand und beim Beenden sowie auf Wunsch nach einer Zeit ohne Nutzung (Optionen › Allgemein). Eine Taste in der Statusleiste sperrt den Ordner, in dem du dich befindest.
- **Mit Touch ID öffnen**, für jeden Ordner wählbar.
- Wenn eine andere App eine Datei des Ordners geöffnet hat, weist My Explorer vor dem Sperren darauf hin.
- Ein optionales Masterpasswort öffnet alle Ordner. Wenn du es vergisst, kannst du ein neues anlegen und die Ordner mit ihrem jeweiligen Passwort daran binden.

### Git

- Statusmarkierungen an den Dateien eines lokalen Repositorys und der Branch in der Statusleiste.
- **Änderungen anzeigen** und **Verlauf anzeigen**, Dateien zum Commit vormerken und wieder zurücknehmen, Commit, Branch wechseln, Fetch, Pull und Push, mit dem auf dem Mac installierten Git. Die Aktionen laufen im Terminal oder, wenn du möchtest, direkt in My Explorer (Optionen › Integrationen).

### Volumes und Netzwerk

- Datenträger auswerfen, **Mit Server verbinden…** über SMB, NFS, WebDAV oder FTP (nur lesend) und Fotos von einem iPhone oder iPad importieren.
- Die Gruppe **Netzwerk** im Baum findet die Dateiserver im lokalen Netzwerk, und ein Klick verbindet.

### Optionen und Erscheinungsbild

- Tabs oder den letzten Ordner beim Öffnen wiederherstellen, Löschvorgänge bestätigen, den Baum bis zum geöffneten Ordner aufklappen und Sprache der Oberfläche.
- Beim ersten Start jedes Tages prüft die App, ob sie noch Festplattenvollzugriff hat, den das Löschen in iCloud Drive braucht, und erklärt, wie er wieder aktiviert wird.
- Getrennte Schriftgrößen für Baum, Liste, Menüs und Leisten. Helles oder dunkles Design, passend zum System.
- Updates: Die App kann beim Öffnen nach neuen Versionen suchen und die Version installieren, der du zustimmst.
- Verfügbar auf Portugiesisch, Englisch, Spanisch, Französisch, Deutsch, Japanisch, Koreanisch und Italienisch, mit sofortigem Wechsel.

### Automatisierung

- Ein Kommandozeilenwerkzeug und ein MCP-Server erlauben einem KI-Assistenten, 24 Stunden lang in den Ordnern zu arbeiten, die du freigibst. Experimentell und standardmäßig ausgeschaltet: **Optionen → Integrationen → KI-Assistenten verbinden**.

## Tastaturkurzbefehle

Die Kurzbefehle mit Strg funktionieren so, wie du sie bereits kennst, auch in Textfeldern; die Entsprechungen mit ⌘ ebenfalls.

| Tasten | Aktion |
| --- | --- |
| Strg+T / Strg+W | Tab öffnen oder schließen |
| ⌘N | Neues Fenster |
| Strg+Tab / Strg+Shift+Tab | Nächster oder vorheriger Tab |
| Strg+L | Adresse bearbeiten |
| Strg+F / F3 | Aktuellen Ordner filtern |
| ⇧⌘F | Dateien suchen |
| Strg+X / Strg+C / Strg+V | Ausschneiden, kopieren und einfügen |
| Strg+Z | Letzten Vorgang rückgängig machen |
| Strg+A | Alles auswählen |
| F2 | Umbenennen |
| Leertaste | Übersicht |
| ⌘D | Duplizieren |
| ⌃⌘A | Verknüpfung erstellen |
| Shift+1 bis Shift+0 | Makros 1 bis 10 ausführen |
| Del (Fn+⌫) | Auswahl löschen |
| Enter / Backspace | Objekt öffnen oder zurückgehen |
| Option+← / → / ↑ | Zurück, vorwärts oder zum übergeordneten Ordner |
| F5 / Strg+R | Aktualisieren |
| Strg+Shift+N | Neuer Ordner |
| Option+Enter | Eigenschaften |
| Strg++ / Strg+- | Schrift vergrößern oder verkleinern |
| ⌘ , | Optionen |

## Teil der My-Suite

My Explorer gehört zur My-Suite: vier einfache, unkomplizierte Apps für macOS, mit den vertrauten Menüs und Kurzbefehlen.

- **My Explorer** (dieses Repository): Dateimanager.
- **[My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/de.md)**: einfacher Texteditor. Ist er installiert, öffnet ein Doppelklick auf eine .txt-Datei den Text in My Notepad, und im Kontextmenü erscheint **Mit My Notepad bearbeiten**.
- **[My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/de.md)**: einfaches Bildbearbeitungsprogramm. Ist es installiert, erscheint im Kontextmenü von Bildern **Mit My Paint bearbeiten**.
- **[My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/de.md)**: ein einfacher Rechner.
- **[My Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/de.md)**: das Installationsprogramm, das die vier Apps zusammenbringt; du wählst, welche installiert werden.

## Aus dem Quellcode installieren

Du brauchst einen Mac mit macOS 14 oder neuer und Xcode mit Swift 6. Öffne das Terminal im Ordner mit der Datei `Package.swift` und führe die beiden folgenden Befehle aus. Für eine universelle App für Apple Silicon und Intel setze vor dem Build-Befehl `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'`.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

Zum Installieren beende die App und kopiere `dist/My Explorer.app` in den Ordner „Programme“. Du kannst `Package.swift` auch in Xcode öffnen. Lokale Builds verwenden standardmäßig eine Ad-hoc-Signatur.

## Testen und mitwirken

Führe die Swift-Tests und, in einer entsperrten grafischen Sitzung, die Oberflächentests aus. Wenn du ein Problem meldest, gib die macOS-Version, die Architektur des Mac, die Schritte zum Nachvollziehen und das erwartete Ergebnis an. Verwende Beispieldateien.

```sh
swift test
bash scripts/smoke-test.sh
```

Veröffentlicht unter der [Apache-Lizenz 2.0](LICENSE). Die Nachweise zu den enthaltenen Bibliotheken stehen in den [Drittlizenzhinweisen](THIRD_PARTY_NOTICES.md).
