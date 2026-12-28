# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**Suite My:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/it.md) · [My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/it.md) · [My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/it.md)

My Explorer è un gestore di file nativo per macOS. Unisce albero delle cartelle, schede, barra dei comandi e diverse viste al Cestino, ai volumi, a iCloud e alle applicazioni del Mac.

![Cartella di foto in Icone grandi, con miniature, una foto selezionata e il riquadro di anteprima aperto](docs/screenshots/navigation-it.png)

## Installare

Apri il DMG, copia **My Explorer** in **Applicazioni**, espelli l’immagine disco e apri l’app. Le versioni pubblicate sono firmate con Developer ID e autenticate da Apple tramite notarizzazione. [Scarica per Mac](https://github.com/leoars/my-explorer/releases/latest)

Richiede macOS 14 o successivo, su Apple Silicon o Intel. Se aggiorni da una versione precedente, macOS potrebbe chiedere di nuovo i permessi di privacy e l’accesso alle password che l’app ha salvato nel Portachiavi.

Per installare My Explorer, My Notepad, My Paint e My Calc in una volta sola, usa il [programma di installazione della suite My](https://github.com/leoars/my-suite/blob/main/docs/readme/it.md).

## Funzionalità

### Navigazione

- Albero delle cartelle con Cartella personale, Scrivania, Documenti, Download, Immagini, Musica, Video, Questo Mac, Volumi, Archiviazione cloud, Ricerche salvate, iPhone e iPad e Cestino.
- **iCloud Drive** e la cartella locale di **Dropbox** hanno righe proprie nell’albero quando sono presenti su questo Mac. Sono le cartelle che macOS e l’app Dropbox mantengono sul Mac; My Explorer non si collega a nessuno dei due servizi.
- **Preferite** e **Recenti** occupano una riga ciascuna nell’albero e aprono le loro cartelle nell’elenco. L’elenco si può ordinare per colonna o lasciare nell’ordine del gruppo, e le preferite si riordinano trascinandole nell’elenco. Anche le cartelle cloud possono essere preferite.
- Una sezione **Tag** nell’albero, con i colori del sistema e i tag già visti: un clic cerca sul Mac gli elementi con quel tag.
- Schede, ciascuna con cronologia, selezione, ordinamento e filtro propri. Il pulsante per una nuova scheda si trova subito dopo l’ultima.
- Più finestre: **File › Nuova finestra** (⌘N) o il menu dell’icona nel Dock apre un’altra finestra sulla cartella della finestra in primo piano, con le proprie schede.
- Una sola barra degli indirizzi: mostra il percorso delle cartelle su cui puoi fare clic e diventa il percorso in formato testo quando ci fai clic, con suggerimenti mentre scrivi. Il percorso di un file, come `~/Documents/note.txt`, apre la sua cartella con il file selezionato.
- **Indietro**, **Avanti**, **Cartella superiore** e **Aggiorna**. L’elenco si aggiorna da solo quando i file cambiano dall’esterno.
- **Filtra questa cartella** per nome e **Cerca file…** per nome, estensione, contenuto, data e tag, in questa cartella o in tutto il Mac. Le ricerche si possono salvare nell’albero.
- Menu all’interno della finestra (My Explorer, File, Modifica, Visualizza, Navigazione, Finestra, Aiuto), oltre alla barra dei menu di macOS.
- Cartelle e file trascinati sull’icona nel Dock si aprono in una scheda. In Opzioni › Generali, il “Mostra nel Finder” delle altre app può aprirsi in My Explorer.

### Viste e ordinamento

- Cinque modalità, ricordate per ogni cartella: **Dettagli**, **Elenco**, **Icone piccole**, **Icone grandi** e **Galleria**.
- In Icone grandi e nella Galleria, foto e video compaiono con la miniatura.
- **Ordina** per nome, data di modifica, tipo o dimensioni, in ordine crescente o decrescente.
- In Dettagli, trascina le intestazioni per cambiare l’ordine o la larghezza delle colonne.
- **Raggruppa per** nome, tipo, data di modifica, dimensioni o tag, in Dettagli e nelle viste a icone, con gruppi di date (Oggi, Ieri, All’inizio della settimana…). I gruppi si comprimono con un clic, e la scelta resta salvata per ogni cartella.
- I colori dei tag del Finder compaiono accanto al nome nell’elenco e sotto le icone.
- **Visualizzazione rapida** con la barra spaziatrice, come nel Finder.
- **Elementi nascosti** ed **Estensioni nomi file** nel menu Visualizza.

![Cartella di documenti in Dettagli, con le colonne Nome, Data di modifica, Tipo e Dimensioni](docs/screenshots/details-it.png)

### Operazioni sui file

- Barra dei comandi con **Nuovo**, **Taglia**, **Copia**, **Incolla**, **Rinomina**, **Condividi** ed **Elimina**.
- **Nuovo** › Cartella, File di testo, Immagine PNG, Immagine JPEG o File Markdown crea l’elemento direttamente nell’elenco, con il nome pronto da modificare: Invio mantiene il nome ed Esc annulla l’elemento. In un cloud o su un server, **Nuovo** › ha solo Cartella.
- Lo stesso **Nuovo** › si trova nel menu di uno spazio vuoto dell’elenco e, nell’albero, nel menu di una cartella, di un volume o di una connessione cloud, dove crea l’elemento dentro la cartella cliccata. L’elenco lascia sempre uno spazio vuoto dopo l’ultimo elemento, così anche una cartella piena ha ancora un punto dove cliccare.
- Gli elementi tagliati appaiono attenuati finché non vengono incollati.
- Copia e spostamento con avanzamento, pausa e verifica. Se il nome esiste già: sostituire, unire le cartelle, conservare entrambi o ignorare.
- Copie, spostamenti ed eliminazioni avvengono contemporaneamente: una riga per ciascuno nella finestra di avanzamento, con **Pausa** e **Annulla** propri. Un’operazione su elementi che un’altra sta usando attende il proprio turno e parte da sola.
- **Annulla** per un massimo di 20 copie, spostamenti ed eliminazioni della sessione.
- Rinomina sul posto con F2 o con un secondo clic lento sul nome. Con più elementi selezionati, li rinomina tutti in una volta, come nel Finder: sostituire testo, aggiungere testo o numerarli, con anteprima.
- **Duplica** e **Crea collegamento**, che crea un alias del Finder accanto all’elemento.
- Durante il trascinamento, fermarsi su una cartella la apre, e fermarsi su un’altra scheda passa a quella.
- Cestino nell’albero, dove puoi rilasciare i file dell’elenco, con **Ripristina**, **Elimina definitivamente…** e **Svuota cestino…**.
- Dopo un’eliminazione resta selezionato l’elemento successivo: basta premere di nuovo Del per eliminare anche quello. Si può disattivare nelle Opzioni.
- Quando manca il permesso di spostare una cartella nel Cestino, macOS chiede la password di amministratore, come nel Finder. Quando è la privacy di macOS a rifiutare (per esempio in iCloud Drive senza accesso completo al disco), l’app lo spiega e apre l’impostazione.
- **Comprimi in ZIP** ed **Estrai ZIP**. Lo ZIP prende il nome del file senza l’estensione e i file con lo stesso nome finiscono nello stesso ZIP.
- Uno ZIP di questo Mac si apre come cartella, nell’albero e nell’elenco: copia, incolla, sposta, rinomina, crea cartelle ed elimina al suo interno, con **Annulla**. Quando modifichi un file aperto da uno ZIP, l’app propone di aggiornare lo ZIP.
- Trascinamento all’interno dell’app, verso altre applicazioni e da esse.
- **Proprietà** con percorso e permessi; su un volume, capacità totale, utilizzata e libera. Le Proprietà si aprono in una finestra propria, che si può spostare.
- **Proprietà** di più elementi: quanti sono, il tipo e la dimensione totale, contando il contenuto delle cartelle.
- **Bloccato** e **Commenti** in Proprietà, come nel Finder. Un elemento bloccato chiede conferma prima di finire nel Cestino.
- **Apri con**, con le app che aprono i file selezionati, **Altro…** e la modifica dell’app predefinita per il tipo di file.
- **Condividi…** (anche tramite AirDrop), **Modifica tag del Finder…** e **Copia percorso**.
- Azioni rapide per immagini e PDF: ruotare, convertire in JPEG o PNG e creare un PDF.

### Macro

- **Registra macro** registra i tasti premuti nelle finestre di My Explorer; **Interrompi registrazione** chiede un nome. I clic non vengono registrati.
- **Esegui macro** ripete la macro scelta nella finestra in primo piano. La freccia accanto elenca le macro per nome, per sceglierne una, rinominarla o eliminarla.
- Nelle Opzioni scegli se la macro conserva l’intervallo tra i tasti o li esegue uno dopo l’altro, alla velocità che l’app riesce a seguire.
- Da Shift+1 a Shift+0 si eseguono le macro da 1 a 10 sugli elementi selezionati.

### Riquadro di anteprima e visualizzatore multimediale

- Il riquadro di anteprima mostra immagini, video e audio con i controlli di riproduzione, i PDF con lo scorrimento delle pagine e gli altri tipi tramite Visualizzazione rapida (Quick Look).
- I video AVI (H.264, HEVC o Motion JPEG, con audio PCM, AAC o MP3) si riproducono nel pannello di anteprima e nel visualizzatore, senza conversioni lente.
- I file Markdown sono mostrati formattati nel riquadro di anteprima (titoli, elenchi ed elenchi di attività, tabelle, codice con evidenziazione della sintassi, note a piè di pagina, immagini della stessa cartella), con un selettore per vedere il testo sorgente. Le immagini remote non vengono scaricate e i link si aprono solo con un clic.
- I file di codice e di configurazione sono mostrati a colori nel riquadro di anteprima. Il JSON è riorganizzato con rientri, con livelli che si comprimono e un selettore per passare al testo così com’è scritto; un file HTML è mostrato come pagina, con gli script disattivati e senza alcun accesso alla rete, e un link al web si apre solo dopo che ne hai confermato l’indirizzo.
- I file CSV e TSV sono mostrati come tabella, con l’intestazione fissa mentre le righe scorrono e un selettore per passare al testo.
- ZIP, TAR, 7z, RAR e altri archivi mostrano l’elenco di ciò che contengono, con dimensioni e date, senza estrarre nulla. Patch, sottotitoli, elenchi di proprietà e notebook Jupyter sono mostrati come testo leggibile; nulla di un notebook viene eseguito.
- Il visualizzatore apre immagini, video e audio in una finestra dedicata, scorre i file della cartella con le frecce e ingrandisce dall’1% all’800%.
- Le immagini animate (WebP, GIF, APNG) vengono riprodotte.
- La riproduzione automatica dei video si può disattivare in Opzioni.

### Riconoscimento del testo (OCR)

- **Estrai testo…** da immagini e PDF acquisiti da scanner, con rilevamento della lingua, per copiarlo o salvarlo come TXT.
- **Crea PDF ricercabile…**, un file alla volta o in blocco fino a 50.
- Tutto avviene sul Mac stesso.

### iCloud

- Stato di ogni elemento di iCloud Drive nell’elenco: sul Mac, solo online, in scaricamento o in caricamento.
- Scaricare un file con un clic, con l’avanzamento sull’icona, e **Rimuovi il download da questo Mac**.
- Scaricare tutto il contenuto di una cartella o solo la selezione, con conferma quando i file sono molti e una riserva di spazio su disco che non viene mai intaccata.

### Archiviazione cloud

- Amazon S3: collegare un bucket, sfogliare, copiare tra il Mac e il cloud, spostare, creare cartelle ed eliminare. Le credenziali restano nel Portachiavi di macOS.
- Azure Blob Storage e Google Cloud Storage sono sperimentali.
- Server SFTP, con accesso tramite password o con una chiave Ed25519 o ECDSA senza passphrase, e la chiave del server verificata alla prima connessione: sfogliare, aprire, copiare e incollare o trascinare tra il Mac e il server, creare cartelle, rinominare ed eliminare. Sul server l’eliminazione è definitiva.
- I file e le cartelle di un cloud o di un server si possono trascinare nel Finder e in altre app: l’elemento viene scaricato dove viene rilasciato.

### Cartelle protette

- **Proteggi cartella…** custodisce una cartella in una cassaforte cifrata con AES-256, che si apre con una password. Una volta aperta, è una cartella normale al proprio posto, per My Explorer e per le altre app.
- Blocco automatico quando la sessione viene bloccata, quando il Mac va in stop e all’uscita e, se vuoi, dopo un periodo di inutilizzo (Opzioni › Generali). Un pulsante nella barra di stato blocca la cartella in cui ti trovi.
- **Apri con Touch ID**, facoltativo per ogni cartella.
- Se un’altra app ha aperto un file della cartella, My Explorer lo segnala prima di bloccare.
- Una password principale facoltativa apre tutte le cartelle. Se la dimentichi, puoi crearne un’altra e ricollegarvi le cartelle con la password di ciascuna.

### Git

- Indicatori di stato sui file di un repository locale e il branch nella barra di stato.
- **Visualizza modifiche** e **Visualizza cronologia**, aggiungere e togliere file dall’area di staging, commit, cambio di branch, fetch, pull e push, con il Git installato sul Mac. Le azioni vengono eseguite nel Terminale o, se preferisci, all’interno di My Explorer stesso (Opzioni › Integrazioni).

### Volumi e rete

- Espellere i dischi, **Connetti al server…** tramite SMB, NFS, WebDAV o FTP (in sola lettura) e importare foto da un iPhone o iPad.
- Il gruppo **Rete** nell’albero trova i file server della rete locale, e basta un clic per connettersi.

### Opzioni e aspetto

- Ripristinare le schede o l’ultima cartella all’apertura, confermare le eliminazioni, espandere l’albero fino alla cartella aperta e lingua dell’interfaccia.
- Alla prima apertura di ogni giorno, l’app verifica di avere ancora l’accesso completo al disco, necessario per eliminare in iCloud Drive, e spiega come riattivarlo.
- Dimensioni dei caratteri separate per l’albero, l’elenco, i menu e le barre. Tema chiaro o scuro, in base al sistema.
- Aggiornamenti: l’app può cercare nuove versioni all’apertura e installare quella che accetti.
- Disponibile in portoghese, inglese, spagnolo, francese, tedesco, giapponese, coreano e italiano, con cambio immediato.

### Automazione

- Una riga di comando e un server MCP permettono a un assistente IA di lavorare nelle cartelle che autorizzi, per 24 ore. Sperimentale e disattivato per impostazione predefinita: **Opzioni → Integrazioni → Collega un assistente IA**.

## Scorciatoie

Le scorciatoie con Ctrl funzionano come già le conosci, anche nei campi di testo; lo stesso vale per le equivalenti con ⌘.

| Tasti | Azione |
| --- | --- |
| Ctrl+T / Ctrl+W | Aprire o chiudere una scheda |
| ⌘N | Nuova finestra |
| Ctrl+Tab / Ctrl+Shift+Tab | Scheda successiva o precedente |
| Ctrl+L | Modificare l’indirizzo |
| Ctrl+F / F3 | Filtrare la cartella corrente |
| ⇧⌘F | Cercare file |
| Ctrl+X / Ctrl+C / Ctrl+V | Tagliare, copiare e incollare |
| Ctrl+Z | Annullare l’ultima operazione |
| Ctrl+A | Selezionare tutto |
| F2 | Rinominare |
| Spazio | Visualizzazione rapida |
| ⌘D | Duplica |
| ⌃⌘A | Crea collegamento |
| Da Shift+1 a Shift+0 | Eseguire le macro da 1 a 10 |
| Del (Fn+⌫) | Eliminare la selezione |
| Enter / Backspace | Aprire l’elemento o tornare indietro |
| Option+← / → / ↑ | Indietro, avanti o cartella superiore |
| F5 / Ctrl+R | Aggiornare |
| Ctrl+Shift+N | Nuova cartella |
| Option+Enter | Proprietà |
| Ctrl++ / Ctrl+- | Aumentare o ridurre i caratteri |
| ⌘ , | Opzioni |

## Parte della suite My

My Explorer fa parte della suite My: quattro applicazioni per macOS semplici e dirette, con i menu e le scorciatoie di sempre.

- **My Explorer** (questo repository): gestore di file.
- **[My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/it.md)**: editor di testo semplice. Quando è installato, il doppio clic su un file .txt apre il testo in My Notepad e il menu contestuale si arricchisce di **Modifica con My Notepad**.
- **[My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/it.md)**: editor di immagini semplice. Quando è installato, il menu contestuale delle immagini si arricchisce di **Modifica con My Paint**.
- **[My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/it.md)**: una semplice calcolatrice.
- **[My Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/it.md)**: il programma di installazione che riunisce le quattro app, con la scelta di quali installare.

## Installare dal codice sorgente

Serve un Mac con macOS 14 o successivo e Xcode con Swift 6. Apri Terminale nella cartella che contiene `Package.swift` ed esegui i due comandi seguenti. Per generare un’app universale per Apple Silicon e Intel, imposta `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'` prima del comando di compilazione.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

Per installare l’app, chiudila e copia `dist/My Explorer.app` in Applicazioni. Puoi anche aprire `Package.swift` in Xcode. La build locale usa una firma ad hoc per impostazione predefinita.

## Testare e contribuire

Esegui i test Swift e, in una sessione grafica sbloccata, i test dell’interfaccia. Per segnalare un problema, indica la versione di macOS, l’architettura del Mac, i passaggi per riprodurlo e il risultato atteso. Usa file di esempio.

```sh
swift test
bash scripts/smoke-test.sh
```

Distribuito con [licenza Apache 2.0](LICENSE). Le attribuzioni delle librerie incluse si trovano nelle [note sulle licenze di terze parti](THIRD_PARTY_NOTICES.md).
