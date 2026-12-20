// SPDX-License-Identifier: Apache-2.0
import AppKit
import WebKit
import ExplorerCore

/// An HTML file in the preview pane, as a page or as its source. Looking at a file must not run
/// it or tell anyone it was looked at, so the page is shown with scripts off, with every request
/// that is not for a file of this Mac blocked, in a session that keeps nothing, and it cannot
/// leave the file: a link to the web opens in the browser only when clicked, and a link to
/// another file shows that file in My Explorer.
/// The web view's own menu offers to download a link or a picture, open a link in a window and
/// reload: requests the page's rules and its navigation delegate never see. Only what copies
/// or looks up stays.
final class HTMLPreviewWebView: WKWebView {
    static let keptMenuItems: Set<String> = [
        "WKMenuItemIdentifierCopy", "WKMenuItemIdentifierCopyLink", "WKMenuItemIdentifierCopyImage", "WKMenuItemIdentifierLookUp"
    ]

    static func trim(_ menu: NSMenu) {
        for item in menu.items where !item.isSeparatorItem && !keptMenuItems.contains(item.identifier?.rawValue ?? "") { menu.removeItem(item) }
        // No separator first, last or after another.
        var previousWasSeparator = true
        for item in menu.items {
            if item.isSeparatorItem && previousWasSeparator { menu.removeItem(item) } else { previousWasSeparator = item.isSeparatorItem }
        }
        if let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        Self.trim(menu)
    }
}

@MainActor
final class HTMLPreviewView: NSView, WKNavigationDelegate {
    var onRevealFile: ((URL) -> Void)?
    /// The page gave way to its source: there is nothing to switch between.
    var onPageUnavailable: (() -> Void)?
    private let fileURL: URL
    private let webView: HTMLPreviewWebView
    private let sourceView: MarkdownPreviewView
    private var startTask: Task<Void, Never>?
    private var initialLoadAllowed = false
    private(set) var mode: MarkdownPreviewView.Mode = .formatted
    /// The page could not be set up safely: only the source is shown.
    private(set) var pageUnavailable = false
    private(set) var pageFinished = false
    /// Navigations the page asked for and did not get.
    private(set) var refusedNavigations = 0

    /// Everything is blocked, then what never leaves this Mac is let through. (The rules take no
    /// alternatives in one pattern, hence one rule for each scheme.)
    private static let rulesSource = """
    [{"trigger":{"url-filter":".*"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^file:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^data:"},"action":{"type":"ignore-previous-rules"}},
     {"trigger":{"url-filter":"^about:"},"action":{"type":"ignore-previous-rules"}}]
    """
    private static var rules: WKContentRuleList?

    private static func blockingRules() async -> WKContentRuleList? {
        if let rules { return rules }
        guard let store = WKContentRuleListStore.default() else { return nil }
        rules = try? await store.compileContentRuleList(forIdentifier: "io.github.leoars.myexplorer.preview.local-only.1",
                                                        encodedContentRuleList: rulesSource)
        return rules
    }

    init(file: URL, source: NSAttributedString, text: String, style: MarkdownRenderStyle, mode: MarkdownPreviewView.Mode, width: CGFloat) {
        fileURL = file
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        configuration.allowsAirPlayForMediaPlayback = false
        webView = HTMLPreviewWebView(frame: NSRect(x: 0, y: 0, width: max(width, 120), height: 400), configuration: configuration)
        sourceView = MarkdownPreviewView(formatted: source, source: text, style: style, mode: .formatted, width: width)
        super.init(frame: webView.frame)
        webView.navigationDelegate = self
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsLinkPreview = false
        webView.setAccessibilityIdentifier("explorer.preview.html")
        for child in [webView, sourceView] as [NSView] {
            child.translatesAutoresizingMaskIntoConstraints = false
            addSubview(child)
            NSLayoutConstraint.activate([
                child.leadingAnchor.constraint(equalTo: leadingAnchor),
                child.trailingAnchor.constraint(equalTo: trailingAnchor),
                child.topAnchor.constraint(equalTo: topAnchor),
                child.bottomAnchor.constraint(equalTo: bottomAnchor)
            ])
        }
        setMode(mode)
        startTask = Task { [weak self] in
            let rules = await Self.blockingRules()
            guard !Task.isCancelled, let self else { return }
            // Without the rules the page could reach the network: it is not loaded at all.
            guard let rules else {
                self.showSourceOnly()
                return
            }
            self.webView.configuration.userContentController.add(rules)
            self.webView.loadFileURL(file, allowingReadAccessTo: file.deletingLastPathComponent())
        }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setMode(_ mode: MarkdownPreviewView.Mode) {
        self.mode = mode
        let page = mode == .formatted && !pageUnavailable
        webView.isHidden = !page
        sourceView.isHidden = page
    }

    var sourceText: String { sourceView.displayedText }
    var showsPage: Bool { !webView.isHidden }
    var pageTitle: String? { webView.title }

    /// The page as drawn, which the window's own capture does not include.
    func snapshotForSmoke() async -> NSImage? { try? await webView.takeSnapshot(configuration: nil) }

    func tearDown() {
        startTask?.cancel(); startTask = nil
        // The rules and the delegate stay: stopping does not cancel a refresh the page has
        // scheduled, and a web view that outlives this call must still be refused the network.
        webView.stopLoading()
        onPageUnavailable = nil
        sourceView.tearDown()
        removeFromSuperview()
    }

    // MARK: - Navigation

    private func isThisFile(_ url: URL) -> Bool {
        url.isFileURL && url.standardizedFileURL.path == fileURL.standardizedFileURL.path
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void) {
        guard let url = action.request.url else { decisionHandler(.cancel); return }
        // A frame inside the page may show another file of this Mac, never anything else.
        if let frame = action.targetFrame, !frame.isMainFrame {
            let allowed = url.isFileURL || url.scheme == "about"
            if !allowed { refusedNavigations += 1 }
            decisionHandler(allowed ? .allow : .cancel)
            return
        }
        if action.targetFrame != nil, isThisFile(url) {
            // The file itself, once; afterwards only its own anchors, when clicked.
            if !initialLoadAllowed {
                initialLoadAllowed = true
                decisionHandler(.allow)
                return
            }
            if action.navigationType == .linkActivated, url.fragment != nil {
                decisionHandler(.allow)
                return
            }
        }
        decisionHandler(.cancel)
        guard action.navigationType == .linkActivated else { refusedNavigations += 1; return }
        switch url.scheme?.lowercased() {
        case "http", "https", "mailto": confirmOpening(url)
        case "file":
            guard !isThisFile(url), let onRevealFile else { return }
            let target = url.standardizedFileURL
            // Whether it exists is asked off the main thread: a volume may stop answering.
            Task { [weak self] in
                let exists = await Task.detached(priority: .userInitiated) { FileManager.default.fileExists(atPath: target.path) }.value
                guard self != nil else { return }
                if exists { onRevealFile(target) } else { NSSound.beep() }
            }
        default: NSSound.beep()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { pageFinished = true }

    /// A page that cannot be shown leaves its source.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !pageFinished else { return }
        showSourceOnly()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        showSourceOnly()
    }

    /// A page may lay an invisible link over all of itself, so that any click is a click on it.
    /// The address is shown, and the link is opened only if the user says so.
    func linkConfirmation(for url: URL) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = L10n.text("preview.html.open_link")
        let address = url.absoluteString
        let shown = address.count > 300 ? String(address.prefix(300)) + "…" : address
        // The site comes first, on a line of its own: in "https://apple.com@example.net/" it is
        // example.net, which the address alone does not make plain.
        if let host = url.host(percentEncoded: false), !host.isEmpty { alert.informativeText = host + "\n\n" + shown } else { alert.informativeText = shown }
        alert.addButton(withTitle: L10n.text("command.open"))
        alert.addButton(withTitle: L10n.text("dialog.cancel"))
        return alert
    }

    private func confirmOpening(_ url: URL) {
        guard let window else { return }
        linkConfirmation(for: url).beginSheetModal(for: window) { response in
            if response == .alertFirstButtonReturn { NSWorkspace.shared.open(url) }
        }
    }

    private func showSourceOnly() {
        pageUnavailable = true
        setMode(mode)
        onPageUnavailable?()
    }
}
