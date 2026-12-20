// SPDX-License-Identifier: Apache-2.0
import AppKit
import AVKit
import PDFKit
import Quartz
import UniformTypeIdentifiers
import ExplorerCore
import ExplorerLocalization

/// Embeds native Quick Look without opening another window or fetching remote objects.
/// https://developer.apple.com/documentation/quicklookui/qlpreviewview
@MainActor
final class PreviewPaneController: NSViewController {
    private let heading = ExplorerStyle.label(L10n.text("preview.title"))
    private let fileName = ExplorerStyle.label("", color: .secondaryLabelColor, area: .files)
    private let placeholder = NSTextField(wrappingLabelWithString: L10n.text("preview.empty"))
    private let previewContainer = NSView()
    private let ocrButton = OutlinedButton()
    private let actionsButton = NSPopUpButton(frame: .zero, pullsDown: true)
    private let actionsStack = NSStackView()
    var onExtractText: ((URL) -> Void)?
    /// A link in a Markdown file to a file or folder on this Mac shows it in the window.
    var onRevealFile: ((URL) -> Void)?
    private var quickLook: QLPreviewView?
    private let imageView = NSImageView()
    private let playerView = AVPlayerView()
    private var playbackSession: MediaPlaybackSession?
    private var playerStatus: NSKeyValueObservation?
    private var soundObservations: [NSKeyValueObservation] = []
    /// The item this pane already asked iCloud for, so a download that leaves it unavailable is
    /// not asked for again and again.
    private var downloadAttempted: URL?
    private var animation: ImageAnimation?
    private var pdfView: PDFView?
    private var pdfBar: NSStackView?
    private var pdfPageLabel: NSTextField?
    private var pdfPageObserver: NSObjectProtocol?
    /// Formatted text: a Markdown document, or a file of code or JSON.
    private var markdownView: MarkdownPreviewView?
    private var htmlView: HTMLPreviewView?
    private var tableView: TablePreviewView?
    /// The kind of the code, JSON or HTML file that is showing; nil for everything else.
    private(set) var shownTextKind: TextPreviewKind?
    /// Something to know about what is showing, such as a JSON file that is not valid.
    private let notice = NSTextField(wrappingLabelWithString: "")
    private let markdownMode = NSSegmentedControl()
    /// Formatted or source: the choice carries over to the next Markdown, JSON or HTML file while
    /// the app runs.
    private static var markdownPreference: MarkdownPreviewView.Mode = .formatted
    /// The item whose download this pane is waiting for.
    private var downloading: URL?
    /// Selecting is not opening: above this size a video or sound that is only in iCloud is not downloaded
    /// just because the selection rested on it.
    static let automaticVideoDownloadLimit: Int64 = 200 * 1024 * 1024
    private var loadTask: Task<Void, Never>?
    private var timeoutTask: Task<Void, Never>?
    private var generation: UInt64 = 0
    var previewImageLoaded: Bool { imageView.image != nil && !imageView.isHidden }
    private var displayedEntry: FileEntry?
    private(set) var previewedURL: URL?
    var message: String { placeholder.isHidden ? "" : placeholder.stringValue }

    private let imageLoader: PreviewImageLoader

    init(imageLoader: PreviewImageLoader = .shared) {
        self.imageLoader = imageLoader
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 420))
        view.setAccessibilityIdentifier("explorer.preview.pane")
        view.setAccessibilityLabel(L10n.text("preview.title"))
        heading.font = ExplorerStyle.font(.bars, weight: .semibold)
        fileName.lineBreakMode = .byTruncatingMiddle
        fileName.setAccessibilityIdentifier("explorer.preview.filename")
        placeholder.font = ExplorerStyle.font(.files)
        placeholder.textColor = .secondaryLabelColor
        placeholder.alignment = .center
        placeholder.maximumNumberOfLines = 0
        placeholder.setAccessibilityIdentifier("explorer.preview.message")
        ocrButton.title = L10n.text("ocr.title")
        ocrButton.font = ExplorerStyle.font(.bars)
        ocrButton.setContentHuggingPriority(.required, for: .vertical)
        ocrButton.target = self; ocrButton.action = #selector(extractText)
        ocrButton.isEnabled = false
        // Shown only for what text can be extracted from.
        ocrButton.isHidden = true
        ocrButton.setAccessibilityIdentifier("explorer.preview.ocr")
        actionsStack.orientation = .vertical
        actionsStack.alignment = .leading
        actionsStack.spacing = 4
        actionsStack.setContentHuggingPriority(.required, for: .vertical)
        markdownMode.segmentCount = 2
        markdownMode.setLabel(L10n.text("preview.markdown.formatted"), forSegment: 0)
        markdownMode.setLabel(L10n.text("preview.markdown.source"), forSegment: 1)
        markdownMode.trackingMode = .selectOne
        markdownMode.font = ExplorerStyle.font(.bars)
        markdownMode.target = self
        markdownMode.action = #selector(changeMarkdownMode)
        markdownMode.setAccessibilityLabel(L10n.text("preview.markdown.mode"))
        markdownMode.setAccessibilityIdentifier("explorer.preview.markdown.mode")
        markdownMode.isHidden = true
        notice.font = ExplorerStyle.font(.bars)
        notice.textColor = .secondaryLabelColor
        notice.maximumNumberOfLines = 0
        notice.isSelectable = false
        notice.isHidden = true
        notice.setAccessibilityIdentifier("explorer.preview.notice")
        actionsStack.addArrangedSubview(notice)
        actionsStack.addArrangedSubview(markdownMode)
        actionsStack.addArrangedSubview(ocrButton)
        actionsStack.addArrangedSubview(actionsButton)
        actionsButton.font = ExplorerStyle.font(.bars)
        actionsButton.bezelStyle = .regularSquare
        actionsButton.heightAnchor.constraint(greaterThanOrEqualToConstant: ceil(actionsButton.font!.ascender - actionsButton.font!.descender) + 12).isActive = true
        actionsButton.setAccessibilityLabel(L10n.text("quick.title"))
        actionsButton.isHidden = true
        for child in [heading, fileName, actionsStack, previewContainer, placeholder] {
            child.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(child)
        }
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.imageAlignment = .alignCenter
        imageView.isHidden = true
        imageView.setAccessibilityIdentifier("explorer.preview.image")
        previewContainer.addSubview(imageView)
        playerView.translatesAutoresizingMaskIntoConstraints = false
        playerView.controlsStyle = .inline
        playerView.showsFullScreenToggleButton = false
        playerView.showsSharingServiceButton = false
        playerView.isHidden = true
        playerView.setAccessibilityIdentifier("explorer.preview.player")
        previewContainer.addSubview(playerView)
        // With every action hidden the stack has no height of its own; without this it would
        // stretch and squeeze the preview down to nothing.
        let noActions = actionsStack.heightAnchor.constraint(equalToConstant: 0)
        noActions.priority = .defaultLow
        noActions.isActive = true
        NSLayoutConstraint.activate([
            playerView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            playerView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            playerView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            playerView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            imageView.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            imageView.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor),
            heading.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            heading.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            heading.topAnchor.constraint(equalTo: view.topAnchor, constant: 16),
            fileName.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            fileName.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -16),
            fileName.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 8),
            previewContainer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            previewContainer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            actionsStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 16),
            actionsStack.topAnchor.constraint(equalTo: fileName.bottomAnchor, constant: 6),
            actionsStack.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -16),
            previewContainer.topAnchor.constraint(equalTo: actionsStack.bottomAnchor, constant: 10),
            previewContainer.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -8),
            placeholder.centerYAnchor.constraint(equalTo: previewContainer.centerYAnchor),
            placeholder.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 20),
            placeholder.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -20),
            notice.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32),
            view.widthAnchor.constraint(greaterThanOrEqualToConstant: 220)
        ])
    }

    func update(entries: [FileEntry]) {
        loadViewIfNeeded()
        // Coming back to an item is a new chance to download it.
        if entries.count != 1 || entries.first?.url != downloadAttempted { downloadAttempted = nil }
        defer {
            if let menu = QuickActionCommands.menu(for: entries, in: view.window) {
                menu.insertItem(withTitle: L10n.text("quick.title"), action: nil, keyEquivalent: "", at: 0)
                actionsButton.menu = menu
                actionsButton.isHidden = false
            } else {
                actionsButton.menu = nil
                actionsButton.isHidden = true
            }
        }
        guard entries.count == 1, let entry = entries.first else {
            clear(messageKey: entries.isEmpty ? "preview.empty" : "preview.multiple")
            return
        }
        guard entry.url.isFileURL else { clear(messageKey: "preview.remote"); return }
        guard !entry.isDirectory else { clear(messageKey: "preview.folder"); return }
        fileName.stringValue = entry.displayName(showExtensions: ExplorerStyle.preferences.showFileExtensions)
        fileName.toolTip = entry.name
        // The listing reads the item again while it downloads and after it arrives (its iCloud
        // state changes, the file does not): neither may stop the wait or rebuild what is shown.
        let sameFile = previewedURL == entry.url && displayedEntry.map {
            $0.url == entry.url && $0.size == entry.size && $0.modified == entry.modified && $0.isAlias == entry.isAlias } == true
        let showing = !imageView.isHidden || !playerView.isHidden || quickLook != nil || pdfView != nil || markdownView != nil || htmlView != nil || tableView != nil
        if sameFile, downloading == entry.url || showing { displayedEntry = entry; return }
        guard displayedEntry != entry || previewedURL != entry.url else { return }
        closePreview()
        displayedEntry = entry
        previewedURL = entry.url
        let kind = MediaKind.detect(entry)
        ocrButton.isEnabled = ExplorerWindowController.canExtractText([entry])
        ocrButton.isHidden = !ocrButton.isEnabled
        imageView.setAccessibilityLabel(fileName.stringValue)
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        let expectedGeneration = generation
        let isImage = UTType(filenameExtension: entry.url.pathExtension)?.conforms(to: .image) == true
        let pointEdge = max(previewContainer.bounds.width, previewContainer.bounds.height)
        let rawEdge = pointEdge * (view.window?.backingScaleFactor ?? 2)
        let pixelEdge = rawEdge.isFinite ? Int(ceil(min(1600, max(320, rawEdge)))) : 640
        let loader = imageLoader
        let imageNote = L10n.text("preview.notebook.image")
        // Coalesce keyboard navigation before opening any payload or starting Quick Look.
        loadTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            guard !Task.isCancelled else { return }
            let worker = Task.detached(priority: .userInitiated) {
                let prepared = PreviewImageLoader.markdown(await loader.prepare(entry, image: isImage, maximumEdge: pixelEdge), entry: entry)
                let notebook = PreviewImageLoader.notebook(prepared, entry: entry, imageNote: imageNote)
                return PreviewImageLoader.table(PreviewImageLoader.text(notebook, entry: entry), entry: entry)
            }
            let prepared = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration,
                  self.previewedURL == entry.url else { return }
            self.loadTask = nil
            self.timeoutTask?.cancel(); self.timeoutTask = nil
            switch prepared {
            case .image(let thumbnail):
                self.imageView.image = NSImage(cgImage: thumbnail.image, size: NSSize(width: thumbnail.image.width, height: thumbnail.image.height))
                self.imageView.isHidden = false
                self.placeholder.isHidden = true
                self.animateIfAnimated(entry.url, generation: expectedGeneration)
            case .markdown(let url, let payload):
                self.installMarkdown(url, payload, entryURL: entry.url)
            case .text(let url, let payload):
                self.installText(url, payload, entryURL: entry.url)
            case .table(_, let payload):
                self.installTable(payload, entryURL: entry.url)
            case .quickLook(let url):
                if kind == .video || kind == .audio { self.installVideo(url) }
                else if UTType(filenameExtension: url.pathExtension)?.conforms(to: .pdf) == true { self.installPDF(url) }
                else { self.installQuickLook(url) }
            case .needsDownload:
                // A ".ts" file that is only in iCloud may be source code, not a short video.
                let small = kind == .image || ((kind == .video || kind == .audio) && (entry.size ?? .max) <= Self.automaticVideoDownloadLimit
                                                && !TextPreviewFile.mayBeTransportStream(entry.url))
                if small, self.downloadAttempted != entry.url { self.download(entry, generation: expectedGeneration) }
                else { self.clear(messageKey: "preview.needs_download") }
            case .unavailable: self.clear(messageKey: "preview.unavailable")
            }
        }
        timeoutTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            guard let self, self.generation == expectedGeneration else { return }
            self.clear(messageKey: "preview.unavailable")
        }
    }

    private func installQuickLook(_ url: URL) {
        guard let preview = QLPreviewView(frame: previewContainer.bounds, style: .compact) else {
            clear(messageKey: "preview.unavailable"); return
        }
        preview.autostarts = false
        preview.shouldCloseWithWindow = false // This controller owns explicit cancellation/teardown.
        preview.translatesAutoresizingMaskIntoConstraints = false
        preview.setAccessibilityIdentifier("explorer.preview.content")
        previewContainer.addSubview(preview)
        NSLayoutConstraint.activate([
            preview.leadingAnchor.constraint(equalTo: previewContainer.leadingAnchor),
            preview.trailingAnchor.constraint(equalTo: previewContainer.trailingAnchor),
            preview.topAnchor.constraint(equalTo: previewContainer.topAnchor),
            preview.bottomAnchor.constraint(equalTo: previewContainer.bottomAnchor)
        ])
        quickLook = preview
        preview.previewItem = url as NSURL
        placeholder.isHidden = true
    }

    /// An image or a short video that is only in iCloud is downloaded once the selection rests on
    /// it, as the media viewer does, and shown when it arrives. Selecting something else stops
    /// the wait, not the download.
    private func download(_ entry: FileEntry, generation expectedGeneration: UInt64) {
        let url = entry.url
        placeholder.stringValue = L10n.text("media.downloading")
        placeholder.isHidden = false
        downloading = url
        loadTask = Task { [weak self] in
            // Arrow keys running down a list must not download every item they pass.
            do { try await Task.sleep(for: .milliseconds(600)) } catch { return }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration, self.previewedURL == url else { return }
            self.downloadAttempted = url
            do { try await Task.detached { try ICloudAvailability.request(.download, at: url) }.value }
            catch {
                guard !Task.isCancelled, self.generation == expectedGeneration, self.previewedURL == url else { return }
                self.clear(messageKey: "preview.needs_download")
                return
            }
            var stalled = 0
            while true {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                let (downloaded, state) = await Task.detached {
                    (ICloudAvailability.isDownloaded(at: url), ICloudAvailability.current(at: url))
                }.value
                guard !Task.isCancelled, self.generation == expectedGeneration, self.previewedURL == url else { return }
                if downloaded == true {
                    let fresh = self.displayedEntry ?? entry
                    self.loadTask = nil
                    self.downloading = nil
                    self.displayedEntry = nil
                    self.update(entries: [fresh])
                    return
                }
                // Half a minute without the download even starting (no network) gives up.
                stalled = state == .downloading ? 0 : stalled + 1
                if downloaded == nil || state == .failed || stalled >= 60 {
                    self.clear(messageKey: "media.download_failed")
                    return
                }
            }
        }
    }

    /// A video or a sound plays in the pane itself, with the player's own controls (play, the
    /// progress bar, the sound); it waits for the person to start it.
    private func installVideo(_ url: URL) {
        let expectedGeneration = generation
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        playbackSession = MediaPlaybackSession.start(url: url) { [weak self] session, outcome in
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration, self.playbackSession === session else {
                    session.retireAfterDetachingUI()
                    return
                }
                guard outcome == .ready, let player = session.playerForAttachment() else {
                    // What this player cannot open (an AVI, say) Quick Look may still show.
                    if outcome != .cancelled { self.detachPlayback(); self.installQuickLook(url) }
                    return
                }
                MediaSound.apply(to: player)
                self.soundObservations = MediaSound.follow(player)
                self.playerView.player = player
                self.playerView.isHidden = false
                self.placeholder.isHidden = true
                self.playerStatus = player.currentItem?.observe(\.status, options: [.new]) { [weak self] item, _ in
                    guard item.status == .failed else { return }
                    Task { @MainActor [weak self] in
                        guard let self, self.generation == expectedGeneration else { return }
                        self.clear(messageKey: "preview.unavailable")
                    }
                }
            }
        }
        // Every player slot is taken: Quick Look still shows the video.
        if playbackSession == nil { installQuickLook(url) }
    }

    /// For when the same item starts playing elsewhere, as in the media viewer.
    func pausePlayback() { playerView.player?.pause() }

    private func detachPlayback() {
        let session = playbackSession
        playbackSession = nil
        playerStatus?.invalidate(); playerStatus = nil
        soundObservations.forEach { $0.invalidate() }
        soundObservations = []
        playerView.player?.pause()
        playerView.player = nil
        playerView.isHidden = true
        session?.retireAfterDetachingUI()
    }

    private struct RenderedMarkdown: @unchecked Sendable { let text: NSAttributedString }

    /// A Markdown file is shown formatted in the pane, with a switch to its source. It was read and
    /// parsed with the rest of the preparation; laying it out happens off the main thread too.
    private func installMarkdown(_ url: URL, _ payload: MarkdownPayload, entryURL: URL) {
        let expectedGeneration = generation
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        let style = renderStyle()
        loadTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                RenderedMarkdown(text: MarkdownRenderer.render(payload.document, documentURL: url, style: style))
            }
            let rendered = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration, self.previewedURL == entryURL else { return }
            self.loadTask = nil
            let view = MarkdownPreviewView(formatted: rendered.text, source: payload.source, style: style, mode: Self.markdownPreference,
                                           width: self.previewContainer.bounds.width)
            view.translatesAutoresizingMaskIntoConstraints = false
            view.onRevealFile = { [weak self] target in self?.onRevealFile?(target) }
            self.previewContainer.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: self.previewContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: self.previewContainer.trailingAnchor),
                view.topAnchor.constraint(equalTo: self.previewContainer.topAnchor),
                view.bottomAnchor.constraint(equalTo: self.previewContainer.bottomAnchor)
            ])
            self.markdownView = view
            self.markdownMode.selectedSegment = view.mode.rawValue
            self.markdownMode.setAccessibilityLabel(L10n.text("preview.markdown.mode"))
            self.markdownMode.isHidden = false
            self.placeholder.isHidden = true
        }
    }

    private func renderStyle() -> MarkdownRenderStyle {
        MarkdownRenderStyle(baseSize: CGFloat(ExplorerStyle.preferences.fontSize(for: .files)),
                            imageFormat: L10n.text("preview.markdown.image"),
                            untitledImage: L10n.text("preview.markdown.image.untitled"),
                            footnoteBack: L10n.text("preview.markdown.footnote.back"))
    }

    /// Code is shown as written, in color. A JSON file is laid out again, its objects and arrays
    /// collapsing one by one, with a switch to the text as it is in the file; one that is not valid stays as written, with a line saying where
    /// it fails. An HTML file is shown as a page, with a switch to its source.
    private func installText(_ url: URL, _ payload: TextPayload, entryURL: URL) {
        let expectedGeneration = generation
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        let style = renderStyle()
        let language: String, shown: String
        switch payload.kind {
        case .json: language = "json"; shown = payload.formatted ?? payload.source
        case .html: language = "html"; shown = payload.source
        case .code(let name): language = name; shown = payload.source
        case .plain: language = ""; shown = payload.source
        case .diff: language = "diff"; shown = payload.source
        case .propertyList: language = payload.language ?? "xml"; shown = payload.source
        }
        let folds = payload.formatted != nil
        loadTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> (RenderedMarkdown, [JSONFoldRegion]) in
                let text = MarkdownRenderer.code(shown, language: language, style: style)
                let regions = folds ? JSONFolds.regions(in: shown) : []
                return (RenderedMarkdown(text: regions.isEmpty ? text : JSONFoldMarks.mark(text, regions: regions)), regions)
            }
            let (rendered, regions) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration, self.previewedURL == entryURL else { return }
            self.loadTask = nil
            let width = self.previewContainer.bounds.width
            let content: NSView
            var switches = false
            if payload.kind == .html {
                let view = HTMLPreviewView(file: url, source: rendered.text, text: payload.source, style: style, mode: Self.markdownPreference, width: width)
                view.onRevealFile = { [weak self] target in self?.onRevealFile?(target) }
                view.onPageUnavailable = { [weak self, weak view] in
                    guard let self, let view, self.htmlView === view else { return }
                    self.markdownMode.isHidden = true
                }
                self.htmlView = view
                self.markdownMode.selectedSegment = view.mode.rawValue
                switches = true
                content = view
            } else {
                // Only a JSON file that was laid out again has two ways of being shown.
                switches = payload.formatted != nil
                let view = MarkdownPreviewView(formatted: rendered.text, source: payload.source, style: style,
                                               mode: switches ? Self.markdownPreference : .formatted, width: width, folds: regions)
                self.markdownView = view
                self.markdownMode.selectedSegment = view.mode.rawValue
                content = view
            }
            content.translatesAutoresizingMaskIntoConstraints = false
            self.previewContainer.addSubview(content)
            NSLayoutConstraint.activate([
                content.leadingAnchor.constraint(equalTo: self.previewContainer.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: self.previewContainer.trailingAnchor),
                content.topAnchor.constraint(equalTo: self.previewContainer.topAnchor),
                content.bottomAnchor.constraint(equalTo: self.previewContainer.bottomAnchor)
            ])
            self.shownTextKind = payload.kind
            self.markdownMode.setAccessibilityLabel(L10n.text("preview.text.mode"))
            self.markdownMode.isHidden = !switches
            if let line = payload.invalidLine {
                self.notice.stringValue = L10n.format("preview.json.invalid", line.formatted(.number.locale(L10n.current.locale)))
                self.notice.isHidden = false
            } else if payload.converted {
                self.notice.stringValue = L10n.text("preview.plist.binary")
                self.notice.isHidden = false
            }
            self.placeholder.isHidden = true
        }
    }

    /// A CSV or TSV file is shown as a table, with a switch to its text; an archive, as the list
    /// of what it holds. Past the rows shown, a line says how many there are.
    private func installTable(_ payload: TablePayload, entryURL: URL) {
        let expectedGeneration = generation
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        let style = renderStyle()
        let language = L10n.current
        let titles = (name: L10n.text("column.name"), size: L10n.text("column.size"), modified: L10n.text("column.modified"))
        loadTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) { () -> (PreviewGrid, RenderedMarkdown?, String) in
                switch payload {
                case .delimited(let table, let source):
                    let columns = (0..<table.columnCount).map { index -> PreviewGrid.Column in
                        let title = index < table.header.count ? table.header[index].split(whereSeparator: \.isNewline).joined(separator: " ") : ""
                        return PreviewGrid.Column(title: title.isEmpty ? language.number(index + 1) : title)
                    }
                    return (PreviewGrid(columns: columns, rows: table.rows, numbered: true),
                            RenderedMarkdown(text: MarkdownRenderer.code(source, language: nil, style: style)), source)
                case .archive(let listing):
                    let rows = listing.entries.map { entry in
                        [entry.isDirectory ? entry.path + "/" : entry.path, entry.size.map(language.bytes) ?? "", entry.modified.map(language.date) ?? ""]
                    }
                    let columns = [PreviewGrid.Column(title: titles.name), PreviewGrid.Column(title: titles.size, alignsRight: true), PreviewGrid.Column(title: titles.modified)]
                    return (PreviewGrid(columns: columns, rows: rows), nil, "")
                }
            }
            let (grid, source, text) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.generation == expectedGeneration, self.previewedURL == entryURL else { return }
            self.loadTask = nil
            let view = TablePreviewView(grid: grid, source: source?.text, sourceText: text, style: style,
                                        mode: source == nil ? .formatted : Self.markdownPreference, width: self.previewContainer.bounds.width)
            view.translatesAutoresizingMaskIntoConstraints = false
            self.previewContainer.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: self.previewContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: self.previewContainer.trailingAnchor),
                view.topAnchor.constraint(equalTo: self.previewContainer.topAnchor),
                view.bottomAnchor.constraint(equalTo: self.previewContainer.bottomAnchor)
            ])
            self.tableView = view
            self.markdownMode.selectedSegment = view.mode.rawValue
            self.markdownMode.setAccessibilityLabel(L10n.text("preview.text.mode"))
            self.markdownMode.isHidden = source == nil
            switch payload {
            case .delimited(let table, _):
                var lines: [String] = []
                if table.totalRows > table.rows.count {
                    lines.append(L10n.format("preview.table.rows_limited", language.number(table.rows.count), language.number(table.totalRows)))
                }
                if table.columnsCut { lines.append(L10n.format("preview.table.columns_limited", language.number(table.columnCount))) }
                self.notice.stringValue = lines.joined(separator: language.language == .japanese ? "" : " ")
            case .archive(let listing):
                var lines = [language.itemCount(listing.totalEntries) + (listing.totalBytes.map { " · " + language.bytes($0) } ?? "")]
                if listing.totalEntries > listing.entries.count { lines.append(L10n.format("preview.archive.limited", language.number(listing.entries.count))) }
                if !listing.complete { lines.append(L10n.text("preview.archive.incomplete")) }
                if listing.encrypted { lines.append(L10n.text("preview.archive.encrypted")) }
                // Japanese sets no space after its full stop.
                self.notice.stringValue = lines.joined(separator: language.language == .japanese ? "" : " ")
            }
            self.notice.isHidden = self.notice.stringValue.isEmpty
            self.placeholder.isHidden = true
        }
    }

    @objc private func changeMarkdownMode(_ sender: NSSegmentedControl) {
        guard let mode = MarkdownPreviewView.Mode(rawValue: sender.selectedSegment) else { return }
        Self.markdownPreference = mode
        markdownView?.setMode(mode)
        htmlView?.setMode(mode)
        tableView?.setMode(mode)
    }

    var markdownText: String? { markdownView?.displayedText }
    var markdownDisplayMode: MarkdownPreviewView.Mode? { markdownView?.mode }
    var markdownImageCount: Int { markdownView?.loadedImageCount ?? 0 }
    var markdownImagesSettled: Bool { markdownView?.imagesSettled ?? false }
    var markdownStorage: NSTextStorage? { markdownView?.formattedStorage }
    var jsonFolding: JSONFoldingTextView? { markdownView?.foldingView }
    var showsQuickLook: Bool { quickLook != nil }
    var showsPlayer: Bool { !playerView.isHidden }
    var noticeText: String { notice.isHidden ? "" : notice.stringValue }
    var showsModeSwitch: Bool { !markdownMode.isHidden }
    var htmlPreview: HTMLPreviewView? { htmlView }
    var tablePreview: TablePreviewView? { tableView }
    /// The actions of the shown document's context menu, as a right-click builds it.
    func markdownContextMenuActions() -> [String]? { markdownView?.contextMenuActions() }
    func selectMarkdownMode(_ mode: MarkdownPreviewView.Mode) {
        markdownMode.selectedSegment = mode.rawValue
        changeMarkdownMode(markdownMode)
    }
    @discardableResult func scrollMarkdown(to anchor: String) -> Bool { markdownView?.scroll(to: anchor) ?? false }
    /// Follows a link of the shown Markdown file as a click does; nil when there is no such link.
    func followMarkdownLink(titled text: String) -> MarkdownLinkTarget? {
        guard let view = markdownView, let link = view.link(titled: text) else { return nil }
        if case .web = link.target { return link.target }
        view.activate(link)
        return link.target
    }

    private struct PDFBox: @unchecked Sendable { let document: PDFDocument? }

    /// A PDF is read in the pane itself: it scrolls from page to page, and a bar under it steps
    /// through the pages and tells which one is showing. What cannot be opened this way (a locked
    /// document) goes to Quick Look.
    private func installPDF(_ url: URL) {
        let expectedGeneration = generation
        placeholder.stringValue = L10n.text("status.loading")
        placeholder.isHidden = false
        loadTask = Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) { PDFBox(document: PDFDocument(url: url)) }.value
            guard !Task.isCancelled, let self, self.generation == expectedGeneration, self.previewedURL != nil else { return }
            self.loadTask = nil
            guard let document = box.document, !document.isLocked, document.pageCount > 0 else { self.installQuickLook(url); return }
            let view = PDFView()
            view.translatesAutoresizingMaskIntoConstraints = false
            view.displayMode = .singlePageContinuous
            view.displaysPageBreaks = true
            view.autoScales = true
            view.backgroundColor = .clear
            view.setAccessibilityIdentifier("explorer.preview.pdf")
            view.document = document
            let previous = ExplorerStyle.button("chevron.up", title: L10n.text("preview.pdf.previous"), target: self, action: #selector(self.previousPDFPage))
            let next = ExplorerStyle.button("chevron.down", title: L10n.text("preview.pdf.next"), target: self, action: #selector(self.nextPDFPage))
            let label = ExplorerStyle.label("", color: .secondaryLabelColor)
            label.alignment = .center
            label.setAccessibilityIdentifier("explorer.preview.pdf.page")
            let bar = NSStackView(views: [previous, label, next])
            bar.orientation = .horizontal
            bar.spacing = 6
            bar.translatesAutoresizingMaskIntoConstraints = false
            self.previewContainer.addSubview(view)
            self.previewContainer.addSubview(bar)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: self.previewContainer.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: self.previewContainer.trailingAnchor),
                view.topAnchor.constraint(equalTo: self.previewContainer.topAnchor),
                view.bottomAnchor.constraint(equalTo: bar.topAnchor, constant: -4),
                bar.centerXAnchor.constraint(equalTo: self.previewContainer.centerXAnchor),
                bar.bottomAnchor.constraint(equalTo: self.previewContainer.bottomAnchor),
                bar.heightAnchor.constraint(equalToConstant: 30)
            ])
            self.pdfView = view; self.pdfBar = bar; self.pdfPageLabel = label
            self.pdfPageObserver = NotificationCenter.default.addObserver(forName: .PDFViewPageChanged, object: view, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.updatePDFPage() }
            }
            self.placeholder.isHidden = true
            self.updatePDFPage()
        }
    }

    private func updatePDFPage() {
        guard let pdfView, let document = pdfView.document else { return }
        let index = pdfView.currentPage.map { document.index(for: $0) } ?? 0
        let number: (Int) -> String = { $0.formatted(.number.locale(L10n.current.locale)) }
        pdfPageLabel?.stringValue = L10n.format("preview.pdf.page", number(index + 1), number(document.pageCount))
    }

    @objc private func previousPDFPage() { pdfView?.goToPreviousPage(nil) }
    @objc private func nextPDFPage() { pdfView?.goToNextPage(nil) }

    private func closePDF() {
        if let pdfPageObserver { NotificationCenter.default.removeObserver(pdfPageObserver) }
        pdfPageObserver = nil
        pdfView?.document = nil
        pdfView?.removeFromSuperview(); pdfView = nil
        pdfBar?.removeFromSuperview(); pdfBar = nil
        pdfPageLabel = nil
    }

    /// An animated picture plays in the pane, in place of its first frame.
    private func animateIfAnimated(_ url: URL, generation expectedGeneration: UInt64) {
        Task { [weak self] in
            guard await Task.detached(priority: .userInitiated, operation: { ImageAnimation.isAnimated(url) }).value,
                  let self, self.generation == expectedGeneration, self.previewedURL == url, !self.imageView.isHidden else { return }
            self.animation = ImageAnimation(url: url) { [weak self] frame in
                guard let self, self.generation == expectedGeneration, !self.imageView.isHidden else { return }
                self.imageView.image = NSImage(cgImage: frame, size: NSSize(width: frame.width, height: frame.height))
            }
        }
    }

    func closePreview() {
        animation?.stop(); animation = nil
        closePDF()
        markdownView?.tearDown(); markdownView = nil
        htmlView?.tearDown(); htmlView = nil
        tableView?.tearDown(); tableView = nil
        shownTextKind = nil
        notice.isHidden = true
        notice.stringValue = ""
        markdownMode.isHidden = true
        detachPlayback()
        downloading = nil
        actionsButton.menu = nil
        actionsButton.isHidden = true
        ocrButton.isEnabled = false
        // Shown only for what text can be extracted from.
        ocrButton.isHidden = true
        generation &+= 1
        loadTask?.cancel(); loadTask = nil
        timeoutTask?.cancel(); timeoutTask = nil
        imageView.image = nil
        imageView.isHidden = true
        quickLook?.previewItem = nil
        quickLook?.close()
        quickLook?.removeFromSuperview()
        quickLook = nil
        displayedEntry = nil
        previewedURL = nil
    }

    @objc private func extractText(_ sender: Any?) {
        guard let displayedEntry, ExplorerWindowController.canExtractText([displayedEntry]) else { return }
        onExtractText?(displayedEntry.url)
    }

    private func clear(messageKey: String) {
        closePreview()
        fileName.stringValue = ""
        fileName.toolTip = nil
        placeholder.stringValue = L10n.text(messageKey)
        placeholder.isHidden = false
    }
}
