// SPDX-License-Identifier: Apache-2.0
import AppKit
import UniformTypeIdentifiers
import ExplorerCore

/// One drawn icon per kind of file, without macOS's document-with-a-small-app-logo wrapper.
@MainActor
enum FileTypeIcon {
    struct Appearance {
        /// The system symbol and tint of the earlier single-colour icons; kept as the fallback.
        let symbol: String
        let color: NSColor
        let icon: ExplorerIcon
    }

    static func appearance(for entry: FileEntry) -> Appearance {
        if entry.canNavigate { return Appearance(symbol: "folder.fill", color: .systemYellow, icon: .folder) }
        let ext = entry.url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if ext == "pdf" { return Appearance(symbol: "doc.richtext.fill", color: .systemRed, icon: .pdf) }
        if ["zip", "rar", "7z", "tar", "gz", "bz2", "xz", "zst", "tgz"].contains(ext) || type?.conforms(to: .archive) == true {
            return Appearance(symbol: "archivebox.fill", color: .systemBrown, icon: .archive)
        }
        if ["ppt", "pptx", "odp", "key"].contains(ext) || type?.conforms(to: .presentation) == true {
            return Appearance(symbol: "rectangle.on.rectangle.fill", color: .systemOrange, icon: .slides)
        }
        if ["xls", "xlsx", "ods", "numbers", "csv", "tsv"].contains(ext) || type?.conforms(to: .spreadsheet) == true {
            return Appearance(symbol: "tablecells.fill", color: .systemGreen, icon: .sheet)
        }
        if type?.conforms(to: .image) == true { return Appearance(symbol: "photo.fill", color: .systemBlue, icon: .image) }
        // The system takes ".ts" for video (an MPEG transport stream); it is far more often
        // TypeScript, and the icon is chosen by the name alone.
        if ext == "ts" { return Appearance(symbol: "chevron.left.forwardslash.chevron.right", color: .systemTeal, icon: .code) }
        if type?.conforms(to: .movie) == true || ["mkv", "avi", "webm"].contains(ext) {
            return Appearance(symbol: "film.fill", color: .systemPurple, icon: .video)
        }
        if type?.conforms(to: .audio) == true || ["flac", "ogg", "opus"].contains(ext) {
            return Appearance(symbol: "music.note", color: .systemPink, icon: .audio)
        }
        if type?.conforms(to: .sourceCode) == true || ["json", "yaml", "yml", "toml", "xml", "sh"].contains(ext) {
            return Appearance(symbol: "chevron.left.forwardslash.chevron.right", color: .systemTeal, icon: .code)
        }
        if ["doc", "docx", "odt", "pages", "rtf"].contains(ext) {
            return Appearance(symbol: "doc.text.fill", color: .systemBlue, icon: .document)
        }
        if type?.conforms(to: .text) == true || ext == "log" {
            return Appearance(symbol: "text.alignleft", color: .secondaryLabelColor, icon: .text)
        }
        if ["dmg", "iso", "img"].contains(ext) { return Appearance(symbol: "externaldrive.fill", color: .systemGray, icon: .disk) }
        if ["pkg", "apk"].contains(ext) { return Appearance(symbol: "shippingbox.fill", color: .systemBrown, icon: .archive) }
        return Appearance(symbol: "doc.fill", color: .secondaryLabelColor, icon: .file)
    }

    /// A protected folder: the folder with a padlock on its corner, closed while it asks for the
    /// password and open while the folder is.
    static func secureFolderImage(open: Bool, side: CGFloat) -> NSImage {
        let description = L10n.text(open ? "kind.secure_folder_open" : "kind.secure_folder")
        let folder = PremiumIcons.image(.folder, side: side)
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { bounds in
            folder.draw(in: bounds)
            let badge = (side * 0.52).rounded()
            let disc = NSRect(x: bounds.maxX - badge, y: 0, width: badge, height: badge)
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath(ovalIn: disc).fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: badge * 0.6, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [open ? .systemGreen : .labelColor]))
            if let lock = NSImage(systemSymbolName: open ? "lock.open.fill" : "lock.fill", accessibilityDescription: nil)?
                .withSymbolConfiguration(configuration) {
                let size = lock.size
                lock.draw(in: NSRect(x: disc.midX - size.width / 2, y: disc.midY - size.height / 2, width: size.width, height: size.height))
            }
            return true
        }
        image.accessibilityDescription = description
        return image
    }

    /// Icon side for a row of the given height; the file list and the folder tree share it.
    static func iconSide(rowHeight: CGFloat) -> CGFloat { min(30, max(22, rowHeight - 7)) }
    static var listRowHeight: CGFloat { max(29, ExplorerStyle.preferences.fontSize(for: .files) + 14) }
    static var listIconSide: CGFloat { iconSide(rowHeight: listRowHeight) }

    static func configure(_ cell: FileNameCell, for entry: FileEntry, rowHeight: CGFloat) {
        configure(cell, for: entry, side: iconSide(rowHeight: rowHeight))
    }

    static func configure(_ cell: FileNameCell, for entry: FileEntry, side: CGFloat) {
        cell.setIconSize(side)
        cell.icon.imageScaling = .scaleProportionallyUpOrDown
        cell.icon.imageAlignment = .alignCenter
        if entry.secureFolderURL != nil, entry.isDirectory, entry.url.isFileURL {
            cell.icon.image = secureFolderImage(open: entry.isOpenSecureFolder, side: side)
            cell.icon.contentTintColor = nil
        } else if entry.isPackage && entry.url.isFileURL {
            cell.icon.image = NSWorkspace.shared.icon(forFile: entry.url.path)
            cell.icon.contentTintColor = nil
        } else {
            cell.icon.image = PremiumIcons.image(appearance(for: entry).icon, side: side, description: L10n.current.fileKind(entry))
            cell.icon.contentTintColor = nil
        }
        cell.icon.setAccessibilityLabel(L10n.current.fileKind(entry))
        cell.shortcutBadge.isHidden = !(entry.isSymbolicLink || entry.isAlias)
        cell.shortcutBadge.setAccessibilityLabel(L10n.text("icon.shortcut"))
    }
}
