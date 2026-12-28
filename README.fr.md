# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**Suite My:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/fr.md) · [My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/fr.md) · [My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/fr.md)

My Explorer est un gestionnaire de fichiers natif pour macOS. Il réunit une arborescence de dossiers, des onglets, une barre de commandes et plusieurs modes d’affichage avec la Corbeille, les volumes, iCloud et les applications du Mac.

![Dossier de photos en Grandes icônes, avec des vignettes, une photo sélectionnée et le volet d’aperçu ouvert](docs/screenshots/navigation-fr.png)

## Installer

Ouvrez le DMG, copiez **My Explorer** dans **Applications**, éjectez l’image disque et ouvrez l’application. Les versions publiées sont signées avec Developer ID et notariées par Apple. [Télécharger pour Mac](https://github.com/leoars/my-explorer/releases/latest)

Nécessite macOS 14 ou ultérieur, sur Apple Silicon ou Intel. Si vous effectuez une mise à jour depuis une version antérieure, macOS peut redemander les autorisations de confidentialité et l’accès aux mots de passe que l’application a enregistrés dans Trousseaux d’accès.

Pour installer My Explorer, My Notepad, My Paint et My Calc en une seule fois, utilisez le [programme d’installation de la suite My](https://github.com/leoars/my-suite/blob/main/docs/readme/fr.md).

## Fonctionnalités

### Navigation

- Arborescence des dossiers avec Dossier personnel, Bureau, Documents, Téléchargements, Images, Musique, Vidéos, Ce Mac, Volumes, Stockage cloud, Recherches enregistrées, iPhone et iPad et Corbeille.
- **iCloud Drive** et le dossier local de **Dropbox** ont chacun leur ligne dans l’arborescence lorsqu’ils existent sur ce Mac. Ce sont les dossiers que macOS et l’app Dropbox conservent sur le Mac ; My Explorer ne se connecte à aucun des deux services.
- **Favoris** et **Récents** occupent chacun une ligne dans l’arborescence et ouvrent leurs dossiers dans la liste. La liste peut être triée par colonne ou garder l’ordre du groupe, et les favoris se réordonnent en les faisant glisser dans la liste. Les dossiers cloud peuvent aussi être des favoris.
- Une section **Tags** dans l’arborescence, avec les couleurs du système et les étiquettes déjà vues : un clic cherche sur le Mac les éléments portant cette étiquette.
- Des onglets, chacun avec son historique, sa sélection, son tri et son filtre. Le bouton de nouvel onglet se trouve juste après le dernier.
- Plusieurs fenêtres : **Fichier › Nouvelle fenêtre** (⌘N) ou le menu de l’icône du Dock ouvre une autre fenêtre sur le dossier de la fenêtre au premier plan, avec ses propres onglets.
- Une seule barre d’adresse : elle affiche le fil des dossiers, cliquable, et se transforme en chemin au format texte quand vous cliquez dessus, avec des suggestions pendant la saisie. Le chemin d’un fichier, comme `~/Documents/notes.txt`, ouvre son dossier avec le fichier sélectionné.
- **Précédent**, **Suivant**, **Dossier parent** et **Actualiser**. La liste s’actualise d’elle-même quand les fichiers changent en dehors de l’application.
- **Filtrer ce dossier** par nom, et **Rechercher des fichiers…** par nom, extension, contenu, date et étiquettes, dans ce dossier ou sur tout le Mac. Les recherches peuvent être enregistrées dans l’arborescence.
- Des menus dans la fenêtre (My Explorer, Fichier, Édition, Affichage, Navigation, Fenêtre, Aide), en plus de la barre des menus de macOS.
- Les dossiers et fichiers déposés sur l’icône du Dock s’ouvrent dans un onglet. Dans Options › Général, le « Afficher dans le Finder » des autres apps peut s’ouvrir dans My Explorer.

### Affichages et tri

- Cinq modes, mémorisés pour chaque dossier : **Détails**, **Liste**, **Petites icônes**, **Grandes icônes** et **Galerie**.
- En Grandes icônes et en Galerie, les photos et les vidéos s’affichent sous forme de vignettes.
- **Trier** par nom, date de modification, type ou taille, par ordre croissant ou décroissant.
- En Détails, faites glisser les en-têtes pour modifier l’ordre ou la largeur des colonnes.
- **Regrouper par** nom, type, date de modification, taille ou étiquette, en Détails et dans les affichages en icônes, avec des groupes de dates (Aujourd’hui, Hier, Plus tôt cette semaine…). Les groupes se replient d’un clic, et le choix est mémorisé pour chaque dossier.
- Les couleurs des étiquettes du Finder apparaissent à côté du nom dans la liste et sous les icônes.
- **Coup d’œil** avec la barre d’espace, comme dans le Finder.
- **Éléments masqués** et **Extensions de noms de fichiers** dans le menu Affichage.

![Dossier de documents en Détails, avec les colonnes Nom, Date de modification, Type et Taille](docs/screenshots/details-fr.png)

### Opérations sur les fichiers

- Barre de commandes avec **Nouveau**, **Couper**, **Copier**, **Coller**, **Renommer**, **Partager** et **Supprimer**.
- **Nouveau** › Dossier, Fichier texte, Image PNG, Image JPEG ou Fichier Markdown crée l’élément directement dans la liste, avec le nom prêt à être modifié : Entrée garde le nom et Échap annule l’élément. Dans un cloud ou sur un serveur, **Nouveau** › ne propose que Dossier.
- Le même **Nouveau** › se trouve dans le menu d’un espace vide de la liste et, dans l’arborescence, dans le menu d’un dossier, d’un volume ou d’une connexion cloud, où il crée l’élément dans le dossier cliqué. La liste laisse toujours un espace vide après le dernier élément, pour qu’un dossier plein ait encore un endroit où cliquer.
- Les éléments coupés apparaissent estompés jusqu’à ce qu’ils soient collés.
- Copie et déplacement avec progression, pause et vérification. Si le nom existe déjà : remplacer, fusionner les dossiers, conserver les deux ou ignorer.
- Les copies, déplacements et suppressions s’exécutent en même temps : une ligne pour chacun dans la fenêtre de progression, avec ses propres boutons **Pause** et **Annuler**. Une opération sur des éléments qu’une autre utilise attend son tour et démarre seule.
- **Annuler** pour un maximum de 20 copies, déplacements et suppressions de la session.
- Renommage sur place avec F2 ou par un second clic lent sur le nom. Avec plusieurs éléments sélectionnés, renommage de tous à la fois, comme dans le Finder : remplacer du texte, ajouter du texte ou numéroter, avec un aperçu.
- **Dupliquer** et **Créer un raccourci**, qui crée un alias du Finder à côté de l’élément.
- Pendant un glisser-déposer, s’arrêter sur un dossier l’ouvre, et s’arrêter sur un autre onglet bascule vers celui-ci.
- Corbeille dans l’arborescence, où vous pouvez déposer des fichiers de la liste, avec **Remettre**, **Supprimer définitivement…** et **Vider la corbeille…**.
- Après une suppression, l’élément suivant est sélectionné : il suffit d’appuyer de nouveau sur Del pour le supprimer aussi. Cela peut être désactivé dans les Options.
- Quand vous n’avez pas l’autorisation de placer un dossier dans la Corbeille, macOS demande le mot de passe administrateur, comme dans le Finder. Quand c’est la confidentialité de macOS qui refuse (par exemple dans iCloud Drive sans accès complet au disque), l’app l’explique et ouvre le réglage.
- **Compresser en ZIP** et **Extraire le ZIP**. Le ZIP prend le nom du fichier sans son extension, et les fichiers de même nom vont dans le même ZIP.
- Un ZIP de ce Mac s’ouvre comme un dossier, dans l’arborescence et dans la liste : copiez, collez, déplacez, renommez, créez des dossiers et supprimez à l’intérieur, avec **Annuler**. Quand vous modifiez un fichier ouvert depuis un ZIP, l’app propose de mettre à jour le ZIP.
- Glisser-déposer dans l’application, vers d’autres applications et depuis celles-ci.
- **Propriétés** avec le chemin et les autorisations ; pour un volume, capacité totale, utilisée et libre. Les Propriétés s’ouvrent dans leur propre fenêtre, qui peut être déplacée.
- **Propriétés** de plusieurs éléments : leur nombre, leur type et la taille totale, en comptant le contenu des dossiers.
- **Verrouillé** et **Commentaires** dans les Propriétés, comme dans le Finder. Un élément verrouillé demande une confirmation avant d’aller à la Corbeille.
- **Ouvrir avec**, avec les apps qui ouvrent les fichiers sélectionnés, **Autre…** et le changement de l’app par défaut pour le type de fichier.
- **Partager…** (y compris par AirDrop), **Modifier les étiquettes du Finder…** et **Copier le chemin**.
- Actions rapides pour les images et les PDF : faire pivoter, convertir en JPEG ou PNG et créer un PDF.

### Macros

- **Enregistrer une macro** enregistre les touches que vous pressez dans les fenêtres de My Explorer ; **Arrêter l’enregistrement** demande un nom. Les clics ne sont pas enregistrés.
- **Exécuter une macro** rejoue la macro choisie dans la fenêtre au premier plan. La flèche à côté liste les macros par nom, pour en choisir une, la renommer ou la supprimer.
- Dans les Options, choisissez si la macro garde l’intervalle entre les touches ou les exécute l’une après l’autre, aussi vite que l’app suit.
- Shift+1 à Shift+0 exécutent les macros 1 à 10 sur les éléments sélectionnés.

### Volet d’aperçu et visionneuse multimédia

- Le volet d’aperçu affiche les images, la vidéo et l’audio avec des commandes de lecture, les PDF avec le défilement des pages et les autres types grâce à Coup d’œil (Quick Look).
- Les vidéos AVI (H.264, HEVC ou Motion JPEG, avec son PCM, AAC ou MP3) se lisent dans le panneau d’aperçu et dans la visionneuse, sans conversion lente.
- Les fichiers Markdown s’affichent mis en forme dans le volet d’aperçu (titres, listes et listes de tâches, tableaux, code avec coloration syntaxique, notes de bas de page, images du même dossier), avec un bouton pour voir le texte source. Les images distantes ne sont pas téléchargées et les liens ne s’ouvrent que d’un clic.
- Les fichiers de code et de configuration s’affichent en couleur dans le volet d’aperçu. Le JSON est remis en forme avec une indentation, des niveaux qui se replient et une bascule vers le texte tel qu’il est écrit ; un fichier HTML s’affiche comme une page, scripts désactivés et sans aucun accès au réseau, et un lien vers le web ne s’ouvre qu’après confirmation de son adresse.
- Les fichiers CSV et TSV s’affichent sous forme de tableau, avec l’en-tête fixe pendant le défilement des lignes et une bascule vers le texte.
- Les archives ZIP, TAR, 7z, RAR et autres affichent la liste de leur contenu, avec tailles et dates, sans rien extraire. Les correctifs, sous-titres, listes de propriétés et notebooks Jupyter s’affichent comme du texte lisible ; rien dans un notebook n’est exécuté.
- La visionneuse ouvre les images, les vidéos et les fichiers audio dans une fenêtre à part, passe d’un fichier du dossier à l’autre avec les flèches et zoome de 1 % à 800 %.
- Les images animées (WebP, GIF, APNG) sont lues.
- La lecture automatique des vidéos peut être désactivée dans Options.

### Reconnaissance de texte (OCR)

- **Extraire le texte…** des images et des PDF numérisés, avec détection de la langue, pour le copier ou l’enregistrer au format TXT.
- **Créer un PDF consultable…**, un fichier à la fois ou par lot de 50 au maximum.
- Tout est traité sur le Mac lui-même.

### iCloud

- État de chaque élément d’iCloud Drive dans la liste : sur le Mac, en ligne uniquement, en cours de téléchargement ou d’envoi.
- Téléchargement d’un fichier en un clic, avec la progression sur l’icône, et **Supprimer le téléchargement de ce Mac**.
- Téléchargement de tout un dossier ou de la seule sélection, avec confirmation lorsque les fichiers sont nombreux et une réserve d’espace disque qui n’est jamais entamée.

### Stockage cloud

- Amazon S3 : connecter un bucket, parcourir, copier entre le Mac et le cloud, déplacer, créer des dossiers et supprimer. Les identifiants sont conservés dans Trousseaux d’accès de macOS.
- Azure Blob Storage et Google Cloud Storage sont expérimentaux.
- Serveurs SFTP, avec connexion par mot de passe ou par clé Ed25519 ou ECDSA sans phrase secrète, et la clé du serveur vérifiée à la première connexion : parcourir, ouvrir, copier et coller ou faire glisser entre le Mac et le serveur, créer des dossiers, renommer et supprimer. Sur le serveur, la suppression est définitive.
- Les fichiers et dossiers d’un nuage ou d’un serveur peuvent être glissés vers le Finder et vers d’autres applications : l’élément est téléchargé là où il est déposé.

### Dossiers protégés

- **Protéger le dossier…** place un dossier dans un coffre chiffré en AES-256, ouvert par mot de passe. Une fois ouvert, c’est un dossier ordinaire à son propre emplacement, pour My Explorer comme pour les autres applications.
- Verrouillage automatique au verrouillage de la session, à la mise en veille et à la fermeture de l’application, et, si vous le souhaitez, après un temps sans utilisation (Options › Général). Un bouton dans la barre d’état verrouille le dossier dans lequel vous vous trouvez.
- **Ouvrir avec Touch ID**, facultatif pour chaque dossier.
- Si une autre application a un fichier du dossier ouvert, My Explorer le signale avant de verrouiller.
- Un mot de passe principal facultatif ouvre tous les dossiers. Si vous l’oubliez, vous pouvez en créer un autre et y rattacher les dossiers avec le mot de passe de chacun.

### Git

- Marques d’état sur les fichiers d’un dépôt local et branche dans la barre d’état.
- **Voir les modifications** et **Voir l’historique**, indexer et désindexer des fichiers, commit, changement de branche, fetch, pull et push, avec le Git installé sur le Mac. Les actions s’exécutent dans Terminal ou, si vous préférez, dans My Explorer lui-même (Options › Intégrations).

### Volumes et réseau

- Éjecter des disques, **Se connecter au serveur…** en SMB, NFS, WebDAV ou FTP (en lecture seule) et importer les photos d’un iPhone ou d’un iPad.
- Le groupe **Réseau** de l’arborescence trouve les serveurs de fichiers du réseau local, et un clic suffit pour s’y connecter.

### Options et apparence

- Restaurer les onglets ou le dernier dossier à l’ouverture, confirmer les suppressions, développer l’arborescence jusqu’au dossier ouvert et langue de l’interface.
- À la première ouverture de chaque jour, l’app vérifie qu’elle a toujours l’accès complet au disque, nécessaire pour supprimer dans iCloud Drive, et explique comment le réactiver.
- Tailles de police distinctes pour l’arborescence, la liste, les menus et les barres. Thème clair ou sombre, selon le système.
- Mises à jour : l’application peut rechercher les nouvelles versions à l’ouverture et installer celle que vous acceptez.
- Disponible en portugais, anglais, espagnol, français, allemand, japonais, coréen et italien, avec changement immédiat.

### Automatisation

- Une ligne de commande et un serveur MCP permettent à un assistant IA de travailler dans les dossiers que vous autorisez, pendant 24 heures. Expérimental et désactivé par défaut : **Options → Intégrations → Connecter un assistant IA**.

## Raccourcis

Les raccourcis avec Ctrl fonctionnent comme vous les connaissez déjà, y compris dans les champs de texte ; leurs équivalents avec ⌘ aussi.

| Touches | Action |
| --- | --- |
| Ctrl+T / Ctrl+W | Ouvrir ou fermer un onglet |
| ⌘N | Nouvelle fenêtre |
| Ctrl+Tab / Ctrl+Shift+Tab | Onglet suivant ou précédent |
| Ctrl+L | Modifier l’adresse |
| Ctrl+F / F3 | Filtrer le dossier actuel |
| ⇧⌘F | Rechercher des fichiers |
| Ctrl+X / Ctrl+C / Ctrl+V | Couper, copier et coller |
| Ctrl+Z | Annuler la dernière opération |
| Ctrl+A | Tout sélectionner |
| F2 | Renommer |
| Espace | Coup d’œil |
| ⌘D | Dupliquer |
| ⌃⌘A | Créer un raccourci |
| Shift+1 à Shift+0 | Exécuter les macros 1 à 10 |
| Del (Fn+⌫) | Supprimer la sélection |
| Enter / Backspace | Ouvrir l’élément ou revenir en arrière |
| Option+← / → / ↑ | Précédent, suivant ou dossier parent |
| F5 / Ctrl+R | Actualiser |
| Ctrl+Shift+N | Nouveau dossier |
| Option+Enter | Propriétés |
| Ctrl++ / Ctrl+- | Agrandir ou réduire les polices |
| ⌘ , | Options |

## Un élément de la suite My

My Explorer fait partie de la suite My : quatre applications pour macOS simples et directes, avec les menus et les raccourcis de toujours.

- **My Explorer** (ce dépôt) : gestionnaire de fichiers.
- **[My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/fr.md)** : éditeur de texte simple. Une fois installé, un double-clic sur un fichier .txt ouvre le texte dans My Notepad, et le menu contextuel s’enrichit de **Modifier avec My Notepad**.
- **[My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/fr.md)** : éditeur d’images simple. Une fois installé, le menu contextuel des images s’enrichit de **Modifier avec My Paint**.
- **[My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/fr.md)** : calculatrice simple.
- **[My Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/fr.md)** : le programme d’installation qui réunit les quatre applications, avec le choix de celles à installer.

## Installer à partir du code source

Il faut un Mac avec macOS 14 ou ultérieur et Xcode avec Swift 6. Ouvrez Terminal dans le dossier contenant `Package.swift` et exécutez les deux commandes ci-dessous. Pour produire une application universelle pour Apple Silicon et Intel, définissez `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'` avant la commande de compilation.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

Pour l’installer, quittez l’application et copiez `dist/My Explorer.app` dans Applications. Vous pouvez aussi ouvrir `Package.swift` dans Xcode. Par défaut, la compilation locale utilise une signature ad hoc.

## Tester et contribuer

Exécutez les tests Swift et, dans une session graphique déverrouillée, les tests d’interface. Pour signaler un problème, indiquez la version de macOS, l’architecture du Mac, les étapes pour le reproduire et le résultat attendu. Utilisez des fichiers d’exemple.

```sh
swift test
bash scripts/smoke-test.sh
```

Distribué sous [licence Apache 2.0](LICENSE). Les attributions des bibliothèques incluses figurent dans les [mentions relatives aux tiers](THIRD_PARTY_NOTICES.md).
