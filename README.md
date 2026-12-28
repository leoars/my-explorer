# My Explorer

[English](README.md) · [Português (Brasil)](README.pt-BR.md) · [Español](README.es.md) · [Français](README.fr.md) · [Deutsch](README.de.md) · [日本語](README.ja.md) · [한국어](README.ko.md) · [Italiano](README.it.md)

**My suite:** **My Explorer** · [My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/en.md) · [My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/en.md) · [My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/en.md)

My Explorer is a native file manager for macOS. It brings together a folder tree, tabs, a command bar and several view modes with the Trash, volumes, iCloud and the Mac's applications.

![Photo folder in Large icons, with thumbnails and the preview pane open, no photo selected yet](docs/screenshots/navigation-en.png)

## Install

Open the DMG, copy **My Explorer** to **Applications**, eject the disk image and open the app. Published releases are signed with Developer ID and notarized by Apple. [Download for Mac](https://github.com/leoars/my-explorer/releases/latest)

Requires macOS 14 or later, on Apple Silicon or Intel. If you are updating from an earlier version, macOS may ask again for privacy permissions and for access to the passwords the app saved in Keychain.

To install My Explorer, My Notepad, My Paint and My Calc in one go, use the [My suite installer](https://github.com/leoars/my-suite/blob/main/docs/readme/en.md).

## Features

### Navigation

- Folder tree with Home, Desktop, Documents, Downloads, Pictures, Music, Videos, This Mac, Volumes, Cloud storage, Saved searches, iPhone and iPad, and Trash.
- **iCloud Drive** and the local **Dropbox** folder have rows of their own in the tree when this Mac has them. They are the folders macOS and the Dropbox app keep on the Mac; My Explorer does not connect to either service.
- **Favorites** and **Recent** take one row each in the tree and open their folders in the list. The list can be sorted by column or kept in the group's order, and favorites are put in order by dragging them in the list. Cloud folders can be favorites too.
- A **Tags** section in the tree, with the system colours and the tags already seen: a click searches the Mac for the items with that tag.
- Tabs, each with its own history, selection, sorting and filter. The new tab button sits right after the last tab.
- Several windows: **File › New window** (⌘N) or the menu of the Dock icon opens another window on the folder in front, with tabs of its own.
- A single address bar: it shows the clickable folder trail and turns into the path as text when you click it, with suggestions as you type. The path of a file, such as `~/Documents/notes.txt`, opens its folder with the file selected.
- **Back**, **Forward**, **Up** and **Refresh**. The list refreshes by itself when files change outside the app.
- **Filter this folder** by name, and **Search Files…** by name, extension, content, date and tags, in this folder or across the whole Mac. Searches can be saved to the tree.
- Menus inside the window (My Explorer, File, Edit, View, Navigate, Window, Help), in addition to the macOS menu bar.
- Folders and files dragged to the Dock icon open in a tab. In Options › General, other apps' “Show in Finder” can open in My Explorer.

### Views and sorting

- Five modes, remembered per folder: **Details**, **List**, **Small icons**, **Large icons** and **Gallery**.
- In Large icons and Gallery, photos and videos appear as thumbnails.
- **Sort** by name, date modified, type or size, in ascending or descending order.
- In Details, drag the headers to change the order or width of the columns.
- **Group by** name, type, date modified, size or tag, in Details and the icon views, with date groups (Today, Yesterday, Earlier this week…). Groups collapse with a click, and the choice is kept per folder.
- Finder tag colours appear next to the name in the list and under the icons.
- **Quick Look** on the space bar, as in the Finder.
- **Hidden items** and **File name extensions** in the View menu.

![Documents folder in Details, with the Name, Date modified, Type and Size columns](docs/screenshots/details-en.png)

### File operations

- Command bar with **New**, **Cut**, **Copy**, **Paste**, **Rename**, **Share** and **Delete**.
- **New** › Folder, Text File, PNG Image, JPEG Image or Markdown File creates the item right in the list, with its name ready to edit: Enter keeps the name and Esc cancels the item. In a cloud or on a server, **New** › has only Folder.
- The same **New** › is in the menu of an empty spot of the list and, in the tree, in the menu of a folder, a volume or a cloud connection, where it creates the item inside the folder clicked. The list always leaves a blank space after the last item, so a full folder still has a spot to click.
- Cut items look dimmed until they are pasted.
- Copy and move with progress, pause and verification. If the name already exists: replace, merge folders, keep both or skip.
- Copies, moves and deletions run at the same time: one row each in the progress window, with its own **Pause** and **Cancel**. An operation on items another one is using waits its turn and starts by itself.
- **Undo** for up to 20 copies, moves and deletions in the session.
- Rename in place with F2 or with a slow second click on the name. With several items selected, rename them all at once, as in the Finder: replace text, add text or number them, with a preview.
- **Duplicate** and **Make Shortcut**, which creates a Finder alias next to the item.
- While dragging, resting on a folder opens it, and resting on another tab switches to it.
- Trash in the tree, where you can drop files from the list, with **Put Back**, **Delete Permanently…** and **Empty Trash…**.
- After a deletion the next item is selected, so pressing Del again deletes it too. This can be turned off in Options.
- When you lack permission to move a folder to the Trash, macOS asks for the administrator password, as in the Finder. When it is macOS privacy that refuses (for example in iCloud Drive without Full Disk Access), the app says so and opens the setting instead.
- **Compress to ZIP** and **Extract ZIP**. The ZIP takes the file's name without its extension, and files with the same name go into the same ZIP.
- A ZIP on this Mac opens as a folder, in the tree and in the list: copy, paste, move, rename, create folders and delete inside it, with **Undo**. When you change a file opened from a ZIP, the app offers to update the ZIP.
- Drag and drop inside the app, to other apps and from them.
- **Properties** with path and permissions; on a volume, total, used and free capacity. Properties opens in a window of its own, which can be moved.
- **Properties** of several items: how many, their kind and the total size, counting what is inside the folders.
- **Locked** and **Comments** in Properties, as in the Finder. A locked item asks for confirmation before going to the Trash.
- **Open With**, with the apps that open the selected files, **Other…** and changing the default app for the file type.
- **Share…** (including AirDrop), **Edit Finder tags…** and **Copy path**.
- Quick actions for images and PDFs: rotate, convert to JPEG or PNG, and create a PDF.

### Macros

- **Record Macro** records the keys you press in the windows of My Explorer; **Stop Recording** asks for a name. Clicks are not recorded.
- **Run Macro** plays the chosen macro in the window in front. The arrow next to it lists the macros by name, to choose one, rename it or delete it.
- In Options, choose whether a macro keeps the pauses between keys or plays them one after the other, as fast as the app keeps up.
- Shift+1 to Shift+0 run macros 1 to 10 on the selected items.

### Preview pane and media viewer

- The preview pane shows images, video and audio with playback controls, PDFs with page navigation, and other types through Quick Look.
- AVI videos (H.264, HEVC or Motion JPEG, with PCM, AAC or MP3 sound) play in the preview pane and in the viewer, without slow conversion.
- Markdown files are shown formatted in the preview pane (headings, lists and task lists, tables, code with syntax highlighting, footnotes, images from the same folder), with a switch to the source text. Remote images are not downloaded, and links open only when clicked.
- Code and settings files are shown in color in the preview pane. JSON is laid out with indentation, with levels that collapse and a switch to the text as written; an HTML file is shown as a page with its scripts off and no request to the network, and a link to the web opens only after you confirm its address.
- CSV and TSV files are shown as a table, with the header in place while the rows scroll and a switch to the text.
- ZIP, TAR, 7z, RAR and other archives show the list of what they hold, with sizes and dates, without extracting anything. Patches, subtitles, property lists and Jupyter notebooks are shown as readable text; nothing in a notebook is run.
- The viewer opens images, videos and audio in a window of its own, moves through the folder's files with the arrow keys and zooms from 1% to 800%.
- Animated images (WebP, GIF, APNG) play.
- Automatic video playback can be turned off in Options.

### Text recognition (OCR)

- **Extract text…** from images and scanned PDFs, with language detection, to copy or save as TXT.
- **Create searchable PDF…**, one file at a time or in batches of up to 50.
- Everything is done on the Mac itself.

### iCloud

- The state of each iCloud Drive item in the list: on the Mac, online only, downloading or uploading.
- Download a file with one click, with progress on the icon, and **Remove download from this Mac**.
- Download everything in a folder or just the selection, with confirmation for many files and a disk space reserve that is never exceeded.

### Cloud storage

- Amazon S3: connect a bucket, browse, copy between the Mac and the cloud, move, create folders and delete. Credentials are kept in the macOS Keychain.
- Azure Blob Storage and Google Cloud Storage are experimental.
- SFTP servers, signing in with a password or with an Ed25519 or ECDSA key without a passphrase, and the server's key checked on the first connection: browse, open, copy and paste or drag between the Mac and the server, create folders, rename and delete. On the server, deleting is final.
- Files and folders of a cloud or of a server can be dragged to the Finder and to other apps: the item is downloaded where it is dropped.

### Protected folders

- **Protect folder…** keeps a folder in a vault encrypted with AES-256 and opened with a password. Once opened, it is an ordinary folder in its own place, for My Explorer and for the other apps.
- Automatic locking when the session is locked, when the Mac sleeps and on quit, and optionally after a time without use (Options › General). A button in the status bar locks the folder you are in.
- **Open with Touch ID**, optional for each folder.
- If another app has a file of the folder open, My Explorer says so before locking.
- An optional master password opens every folder. If you forget it, you can create another and bind the folders to it with each folder's own password.

### Git

- State badges on the files of a local repository and the branch in the status bar.
- **View changes** and **View history**, stage and unstage files, commit, switch branches, fetch, pull and push, using the Git installed on the Mac. The actions run in Terminal or, if you prefer, inside My Explorer itself (Options › Integrations).

### Volumes and network

- Eject disks, **Connect to server…** over SMB, NFS, WebDAV or FTP (read-only) and import photos from an iPhone or iPad.
- The **Network** group in the tree finds file servers on the local network, and a click connects.

### Options and appearance

- Restore the tabs or the last folder at launch, confirm deletions, expand the tree to the open folder, and interface language.
- On the first launch of each day, the app checks that it still has Full Disk Access, which deleting in iCloud Drive needs, and explains how to turn it back on.
- Separate font sizes for the tree, the list, the menus and the bars. Light or dark theme, following the system.
- Updates: the app can check for new versions at launch and install the one you accept.
- Available in Portuguese, English, Spanish, French, German, Japanese, Korean and Italian, switching instantly.

### Automation

- A command line tool and an MCP server let an AI assistant work in folders you authorize, for 24 hours. Experimental and off by default: **Options → Integrations → Connect an AI assistant**.

## Shortcuts

The Ctrl shortcuts work the way you already know, including in text fields; so do their ⌘ equivalents.

| Keys | Action |
| --- | --- |
| Ctrl+T / Ctrl+W | Open or close a tab |
| ⌘N | New window |
| Ctrl+Tab / Ctrl+Shift+Tab | Next or previous tab |
| Ctrl+L | Edit the address |
| Ctrl+F / F3 | Filter the current folder |
| ⇧⌘F | Search files |
| Ctrl+X / Ctrl+C / Ctrl+V | Cut, copy and paste |
| Ctrl+Z | Undo the last operation |
| Ctrl+A | Select all |
| F2 | Rename |
| Space | Quick Look |
| ⌘D | Duplicate |
| ⌃⌘A | Make Shortcut |
| Shift+1 to Shift+0 | Run macros 1 to 10 |
| Del (Fn+⌫) | Delete the selection |
| Enter / Backspace | Open the item or go back |
| Option+← / → / ↑ | Back, forward or up |
| F5 / Ctrl+R | Refresh |
| Ctrl+Shift+N | New folder |
| Option+Enter | Properties |
| Ctrl++ / Ctrl+- | Increase or decrease font sizes |
| ⌘ , | Options |

## Part of the My suite

My Explorer is part of the My suite: four simple, straightforward applications for macOS, with the menus and shortcuts you already know.

- **My Explorer** (this repository): file manager.
- **[My Notepad](https://github.com/leoars/My-Notepad/blob/main/docs/readme/en.md)**: a simple text editor. With it installed, double-clicking a .txt file opens the text in My Notepad, and the context menu gains **Edit with My Notepad**.
- **[My Paint](https://github.com/leoars/my-paint/blob/main/docs/readme/en.md)**: a simple image editor. With it installed, the context menu for images gains **Edit with My Paint**.
- **[My Calc](https://github.com/leoars/my-calc/blob/main/docs/readme/en.md)**: a simple calculator.
- **[My Suite](https://github.com/leoars/my-suite/blob/main/docs/readme/en.md)**: the installer that brings the four apps together, letting you choose which ones to install.

## Install from source

You need a Mac with macOS 14 or later and Xcode with Swift 6. Open Terminal in the folder containing `Package.swift` and run the two commands below. To produce a universal app for Apple Silicon and Intel, set `MY_EXPLORER_ARCHITECTURES='arm64 x86_64'` before the build command.

```sh
bash scripts/build-app.sh release
open "dist/My Explorer.app"
```

To install, quit the app and copy `dist/My Explorer.app` into Applications. You can also open `Package.swift` in Xcode. Local builds use ad hoc signing by default.

## Test and contribute

Run the Swift tests and, in an unlocked graphical session, the interface tests. To report a problem, include your macOS version, Mac architecture, steps to reproduce and the expected result. Use sample files.

```sh
swift test
bash scripts/smoke-test.sh
```

Distributed under the [Apache 2.0 license](LICENSE). Attributions for the bundled libraries are in the [third-party notices](THIRD_PARTY_NOTICES.md).
