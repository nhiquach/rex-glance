import AppKit
import SwiftUI
import WebKit

struct WebPreviewView: View {
    let session: HUDSession
    let url: URL
    @State private var browser = WebBrowser()
    @State private var viewport = WebViewport.auto
    @State private var annotating = false
    @State private var snapshot: WebSnapshot?
    @State private var captureID: UUID?
    @State private var snapshotError: String?
    @State private var confirmsRetake = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            if let error = annotating ? snapshotError : browser.failure {
                HStack {
                    Label(error, systemImage: "exclamationmark.circle")
                        .lineLimit(2)
                        .help(error)
                    Spacer()
                    if annotating {
                        Button("Retry", action: retake)
                    } else {
                        Button("Retry", action: browser.retry)
                    }
                }
                .font(.caption)
                .padding(8)
                .background(.orange.opacity(0.14))
            }
            Divider()
            ZStack {
                GeometryReader { geometry in
                    ScrollView(.horizontal) {
                        LiveWebView(browser: browser, url: url)
                            .frame(width: viewport.width ?? geometry.size.width, height: geometry.size.height)
                            .frame(minWidth: geometry.size.width)
                    }
                }
                .opacity(annotating && snapshot != nil ? 0 : 1)
                .allowsHitTesting(!annotating)
                .accessibilityHidden(annotating)
                if annotating {
                    if let snapshot {
                        ImageAnnotatorView(session: session, data: snapshot.pngData, beforeData: nil)
                            .allowsHitTesting(captureID == nil)
                    }
                    if captureID != nil {
                        ProgressView("Capturing snapshot…")
                            .padding(14)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
        }
        .onAppear {
            browser.onShortcut = handleShortcut
            session.webBrowser = browser
        }
        .onDisappear {
            browser.onShortcut = nil
            if session.webBrowser === browser { session.webBrowser = nil }
        }
        .task(id: captureID) {
            guard let id = captureID else { return }
            await captureSnapshot(id)
        }
        .confirmationDialog("Replace the snapshot and its visual notes?", isPresented: $confirmsRetake) {
            Button("Retake Snapshot", role: .destructive, action: startCapture)
        } message: {
            Text("Pins and boxes are tied to the pixels in the current snapshot.")
        }
    }

    private var toolbar: some View {
        HStack(spacing: 8) {
            Group {
                Button { browser.webView?.goBack() } label: { Image(systemName: "chevron.left") }
                    .disabled(!browser.canGoBack)
                    .accessibilityLabel("Back")
                    .help("Back")
                Button { browser.webView?.goForward() } label: { Image(systemName: "chevron.right") }
                    .disabled(!browser.canGoForward)
                    .accessibilityLabel("Forward")
                    .help("Forward")
                Button(action: browser.reload) { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("Reload")
                    .help("Reload (⌘R)")
            }
            .buttonStyle(.borderless)
            .disabled(annotating)

            let address = ((annotating ? snapshot?.url : nil) ?? browser.currentURL ?? url).absoluteString
            Text(address)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.primary.opacity(0.07), in: Capsule())
                .help(address)
            if browser.loading {
                ProgressView()
                    .controlSize(.small)
                    .accessibilityLabel("Loading page")
            }

            Picker("Viewport", selection: Binding(
                get: { (annotating ? snapshot?.viewport : nil) ?? viewport },
                set: { viewport = $0 }
            )) {
                ForEach(WebViewport.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("Viewport")
            .disabled(annotating)

            if annotating {
                Button("Retake Snapshot", action: retake)
                    .disabled(captureID != nil || !browser.canCapture)
                Button("Back to Live (A)", action: toggleAnnotation)
            } else {
                Button("Annotate (A)", action: toggleAnnotation)
                    .disabled(!browser.canCapture && !(session.hasWebAnnotations && session.webSnapshot != nil))
                    .help("Switch from live browsing to snapshot annotation")
            }
        }
        .controlSize(.small)
        .padding(8)
    }

    private func handleShortcut(_ shortcut: WebShortcut) -> Bool {
        switch shortcut {
        case .annotate:
            toggleAnnotation()
        case .reload where !annotating:
            browser.reload()
        case .reload:
            return false
        }
        return true
    }

    private func toggleAnnotation() {
        if annotating {
            session.finishWebAnnotation()
            captureID = nil
            snapshotError = nil
            annotating = false
            if let view = browser.webView { view.window?.makeFirstResponder(view) }
        } else {
            // Queued coordinates must keep the snapshot they were drawn on.
            let existing = session.hasWebAnnotations ? session.webSnapshot : nil
            guard browser.canCapture || existing != nil else { return }
            if browser.hasFocus { browser.webView?.window?.makeFirstResponder(nil) }
            snapshot = existing
            annotating = true
            if existing == nil { startCapture() }
        }
    }

    private func retake() {
        if session.hasWebAnnotations {
            confirmsRetake = true
        } else {
            startCapture()
        }
    }

    private func startCapture() {
        snapshotError = nil
        captureID = UUID()
    }

    private func captureSnapshot(_ id: UUID) async {
        let captureURL = browser.currentURL ?? url
        let data: Data
        do {
            data = try await browser.capture()
        } catch {
            guard !Task.isCancelled, captureID == id else { return }
            snapshotError = "Couldn’t capture the page. \(error.localizedDescription)"
            captureID = nil
            return
        }
        guard !Task.isCancelled, captureID == id, session.document?.kind == .webURL(url) else { return }
        session.clearWebAnnotations()
        let capture = WebSnapshot(pngData: data, url: captureURL, viewport: viewport)
        snapshot = capture
        session.webSnapshot = capture
        session.recordSnapshot(data)
        captureID = nil
    }
}

enum WebShortcut: String {
    case annotate
    case reload
}

struct WebSnapshot {
    let pngData: Data
    let url: URL
    let viewport: WebViewport
}

enum WebViewport: String, CaseIterable {
    case auto = "Auto"
    case desktop = "Desktop (1280)"
    case tablet = "Tablet (768)"
    case mobile = "Mobile (390)"

    var width: CGFloat? {
        switch self {
        case .auto: nil
        case .desktop: 1280
        case .tablet: 768
        case .mobile: 390
        }
    }
}

@MainActor
@Observable
final class WebBrowser {
    weak var webView: WKWebView?
    var currentURL: URL?
    var loading = false
    var canGoBack = false
    var canGoForward = false
    var failure: String?
    var onShortcut: ((WebShortcut) -> Bool)?
    var initialURL: URL?
    var requestedURL: URL?
    var failedURL: URL?

    var hasFocus: Bool {
        guard let webView, let responder = webView.window?.firstResponder as? NSView else { return false }
        return responder === webView || responder.isDescendant(of: webView)
    }

    var canCapture: Bool {
        !loading && failure == nil && currentURL.map(Self.allowsHTTP) == true
    }

    static func allowsHTTP(_ url: URL) -> Bool {
        ["http", "https"].contains(url.scheme?.lowercased() ?? "") && url.host?.isEmpty == false
    }

    func reload() {
        if failure != nil || webView?.reload() == nil { retry() }
    }

    func retry() {
        guard let url = failedURL ?? requestedURL ?? initialURL else { return }
        failure = nil
        failedURL = nil
        webView?.load(URLRequest(url: url))
    }

    func capture() async throws -> Data {
        guard canCapture, let webView, !webView.bounds.isEmpty else { throw SnapshotError.unavailable }
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        // WebKit renders the point-sized rect at the window's backing scale.
        let image = try await webView.takeSnapshot(configuration: configuration)
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let bitmap = bitmaps.max { $0.pixelsWide < $1.pixelsWide }
            ?? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        guard let data = bitmap?.representation(using: .png, properties: [:]) else {
            throw SnapshotError.unavailable
        }
        return data
    }

    private enum SnapshotError: LocalizedError {
        case unavailable

        var errorDescription: String? { "Snapshot image is unavailable." }
    }
}

private struct LiveWebView: NSViewRepresentable {
    let browser: WebBrowser
    let url: URL

    func makeCoordinator() -> Coordinator { Coordinator(browser: browser) }

    func makeNSView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        let content = configuration.userContentController
        content.add(coordinator, contentWorld: Coordinator.shortcutWorld, name: Coordinator.shortcutName)
        content.addUserScript(WKUserScript(source: Coordinator.shortcuts, injectionTime: .atDocumentStart,
                                          forMainFrameOnly: false, in: Coordinator.shortcutWorld))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        browser.webView = view
        browser.initialURL = url
        coordinator.observe(view)
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {}

    static func dismantleNSView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(
            forName: Coordinator.shortcutName, contentWorld: Coordinator.shortcutWorld
        )
        view.stopLoading()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandler {
        static let shortcutWorld = WKContentWorld.world(name: "Rex Glance")
        static let shortcutName = "glanceWebShortcut"
        // Check the actual key target, including editors in iframes and open shadow roots.
        static let shortcuts = """
            const isBlockedScheme = (href) => {
                if (!href) return false;
                const trimmed = href.replace(/[\\u0000-\\u0020]+/g, "");
                const match = trimmed.match(/^([a-zA-Z][a-zA-Z0-9+.-]*):/);
                if (!match) return false;
                const scheme = match[1].toLowerCase();
                return scheme !== "http" && scheme !== "https";
            };
            const guardBlockedLink = (event) => {
                if (event.type === "keydown" && event.key !== "Enter" && event.key !== " ") return;
                for (const node of event.composedPath()) {
                    if (node instanceof Element && node.matches("a[href], area[href]")) {
                        if (isBlockedScheme(node.getAttribute("href"))) {
                            event.preventDefault();
                            event.stopImmediatePropagation();
                        }
                        return;
                    }
                }
            };
            window.addEventListener("click", guardBlockedLink, true);
            window.addEventListener("auxclick", guardBlockedLink, true);
            window.addEventListener("keydown", guardBlockedLink, true);
            window.addEventListener("keydown", (event) => {
                if (!event.isTrusted || event.isComposing || event.keyCode === 229) return;
                if (event.composedPath().some(node => node instanceof HTMLElement &&
                    (node.isContentEditable || node.matches("input, textarea, select, [role=textbox]")))) return;
                if (event.ctrlKey || event.altKey) return;
                const key = event.key.toLowerCase();
                const shortcut = key === "a" && !event.metaKey ? "annotate" :
                    key === "r" && event.metaKey && !event.shiftKey ? "reload" : null;
                if (!shortcut) return;
                event.preventDefault();
                event.stopImmediatePropagation();
                if (!event.repeat) window.webkit.messageHandlers.glanceWebShortcut.postMessage(shortcut);
            }, true);
            """

        private weak var browser: WebBrowser?
        private var observations: [NSKeyValueObservation] = []

        init(browser: WebBrowser) { self.browser = browser }

        func observe(_ view: WKWebView) {
            func observation<Value>(_ keyPath: KeyPath<WKWebView, Value>) -> NSKeyValueObservation {
                view.observe(keyPath, options: [.initial]) { [weak self] _, _ in
                    Task { @MainActor [weak self] in self?.updateNavigationState() }
                }
            }
            observations = [
                observation(\.url), observation(\.isLoading),
                observation(\.canGoBack), observation(\.canGoForward),
            ]
        }

        private func updateNavigationState() {
            guard let browser, let view = browser.webView else { return }
            browser.currentURL = view.url
            browser.loading = view.isLoading
            browser.canGoBack = view.canGoBack
            browser.canGoForward = view.canGoForward
        }

        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let browser, message.webView === browser.webView, browser.hasFocus,
                  let value = message.body as? String, let shortcut = WebShortcut(rawValue: value) else { return }
            _ = browser.onShortcut?(shortcut)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
            guard let url = action.request.url else { return .cancel }
            if WebBrowser.allowsHTTP(url) {
                if action.targetFrame?.isMainFrame == true { browser?.requestedURL = url }
                return .allow
            }
            guard url.absoluteString == "about:blank", let frame = action.targetFrame,
                  !frame.isMainFrame || webView.backForwardList.currentItem == nil else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil, let url = action.request.url, WebBrowser.allowsHTTP(url) {
                webView.load(action.request)
            }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            browser?.failure = nil
            browser?.failedURL = nil
            updateNavigationState()
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) {
            showFailure(error)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            showFailure(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            browser?.failedURL = browser?.currentURL
            browser?.failure = "The web preview stopped unexpectedly."
        }

        private func showFailure(_ error: any Error) {
            let underlying = error as NSError
            guard underlying.domain != NSURLErrorDomain || underlying.code != NSURLErrorCancelled else { return }
            browser?.failedURL = underlying.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            browser?.failure = error.localizedDescription
        }
    }
}
