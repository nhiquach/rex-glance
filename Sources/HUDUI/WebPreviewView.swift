import AppKit
import GlanceCore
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

    private var webOrigin: WebOriginContext? { session.document?.webOrigin }
    private var loadURL: URL {
        guard let webOrigin else { return url }
        if let lastDisplay = session.webLastDisplayURL {
            return webOrigin.loadURL(for: lastDisplay)
        }
        return webOrigin.forwardedURL
    }
    private var liveURL: URL? { browser.initialURL == loadURL ? browser.currentURL : nil }
    private var missingRequiredForward: Bool {
        remoteOriginHost != nil && GlanceURLParser.isLoopbackHost(url.host(percentEncoded: false) ?? "") && webOrigin == nil
    }
    private var liveViewIdentity: String {
        "\(webOrigin?.originHost ?? remoteOriginHost ?? "local"):\(webOrigin?.localPort ?? 0):\(session.webReconnectGeneration)"
    }

    enum NavigationDecision: Equatable {
        case allow
        case redirect(URL)
        case block(String)
    }

    nonisolated static func navigationDecision(for targetURL: URL, webOrigin: WebOriginContext?) -> NavigationDecision {
        guard let webOrigin else { return .allow }
        let rewritten = webOrigin.loadURL(for: targetURL)
        if rewritten != targetURL { return .redirect(rewritten) }
        if let host = targetURL.host(percentEncoded: false), GlanceURLParser.isLoopbackHost(host) {
            if GlanceURLParser.effectivePort(for: targetURL) == webOrigin.localPort {
                return .allow
            }
            return .block("Blocked navigation to local address \(targetURL.absoluteString) from remote preview (\(webOrigin.originHost)).")
        }
        return .allow
    }

    private var remoteOriginHost: String? {
        if let webOrigin { return webOrigin.originHost }
        let server = session.document?.target.server
        guard GlanceURLParser.isRemoteServer(server) else { return nil }
        return server?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canReconnect: Bool {
        !annotating && webOrigin != nil && session.onReconnectWebForward != nil
    }

    static func displayURL(for loadedURL: URL, webOrigin: WebOriginContext?) -> URL {
        webOrigin?.displayURL(for: loadedURL) ?? loadedURL
    }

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
                        if canReconnect {
                            Button("Reconnect Forward") { session.onReconnectWebForward?() }
                        }
                    }
                }
                .font(.caption)
                .padding(8)
                .background(.orange.opacity(0.14))
            }
            Divider()
            ZStack {
                if missingRequiredForward {
                    VStack(spacing: 8) {
                        Image(systemName: "network.slash")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text("Remote forward closed")
                            .font(.headline)
                        Text("Origin \(remoteOriginHost ?? "remote") · \(url.absoluteString)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        if session.onReconnectWebForward != nil, !session.isReviewExpired {
                            Button("Reconnect Forward") { session.onReconnectWebForward?() }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .opacity(annotating && snapshot != nil ? 0 : 1)
                } else {
                    GeometryReader { geometry in
                        ScrollView(.horizontal) {
                            LiveWebView(
                                browser: browser,
                                url: loadURL,
                                webOrigin: webOrigin,
                                isolateStorage: remoteOriginHost != nil,
                                onDisplayURLChange: { session.webLastDisplayURL = $0 }
                            )
                            .id(liveViewIdentity)
                            .frame(width: viewport.width ?? geometry.size.width, height: geometry.size.height)
                            .frame(minWidth: geometry.size.width)
                        }
                    }
                    .opacity(annotating && snapshot != nil ? 0 : 1)
                    .allowsHitTesting(!annotating)
                    .accessibilityHidden(annotating)
                }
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
            if session.webAnnotating, let existing = session.webSnapshot {
                snapshot = existing
                annotating = true
            }
            bindElementResolver()
        }
        .onDisappear {
            browser.onShortcut = nil
            if session.webBrowser === browser {
                session.resolveWebElement = nil
                session.webBrowser = nil
            }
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
                if canReconnect && browser.failure == nil {
                    Button { session.onReconnectWebForward?() } label: { Image(systemName: "network") }
                        .accessibilityLabel("Reconnect Forward")
                        .help("Reconnect Forward")
                }
            }
            .buttonStyle(.borderless)
            .disabled(annotating)

            if let origin = remoteOriginHost {
                Label(origin, systemImage: webOrigin != nil ? "network" : "globe")
                    .font(.system(.caption, design: .monospaced, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .foregroundStyle(Color.accentColor)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
                    .help(originHelp(origin))
            }

            let rawCurrent = (annotating ? snapshot?.url : nil) ?? liveURL ?? url
            let address = Self.displayURL(for: rawCurrent, webOrigin: webOrigin).absoluteString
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

    private func originHelp(_ origin: String) -> String {
        guard let webOrigin else { return "Remote origin: \(origin)" }
        return "Remote origin: \(webOrigin.originHost) · Forwarded via 127.0.0.1:\(webOrigin.localPort) → \(webOrigin.remoteHost):\(webOrigin.remotePort)"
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
            session.webAnnotating = false
            captureID = nil
            snapshotError = nil
            annotating = false
            bindElementResolver()
            if let view = browser.webView { view.window?.makeFirstResponder(view) }
        } else {
            // Queued coordinates must keep the snapshot they were drawn on.
            let existing = session.hasWebAnnotations ? session.webSnapshot : nil
            guard browser.canCapture || existing != nil else { return }
            if browser.hasFocus { browser.webView?.window?.makeFirstResponder(nil) }
            snapshot = existing
            annotating = true
            session.webAnnotating = true
            bindElementResolver()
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
        let captureURL = Self.displayURL(for: liveURL ?? url, webOrigin: webOrigin)
        let result: (pngData: Data, domIndex: DOMSnapshotIndex?)
        do {
            result = try await browser.capture()
        } catch {
            guard !Task.isCancelled, captureID == id else { return }
            snapshotError = "Couldn’t capture the page. \(error.localizedDescription)"
            captureID = nil
            return
        }
        guard !Task.isCancelled, captureID == id, session.webBrowser === browser,
              session.document?.kind == .webURL(url) else { return }
        session.clearWebAnnotations()
        let capture = WebSnapshot(pngData: result.pngData, url: captureURL, viewport: viewport, domIndex: result.domIndex)
        snapshot = capture
        session.webSnapshot = capture
        bindElementResolver()
        session.recordSnapshot(result.pngData)
        captureID = nil
    }

    private func bindElementResolver() {
        guard session.webBrowser === browser else { return }
        if annotating, let index = snapshot?.domIndex {
            session.resolveWebElement = { index.element(for: $0) }
        } else {
            session.resolveWebElement = nil
        }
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
    let domIndex: DOMSnapshotIndex?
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

    func capture() async throws -> (pngData: Data, domIndex: DOMSnapshotIndex?) {
        guard canCapture, let webView, !webView.bounds.isEmpty else { throw SnapshotError.unavailable }
        let url = webView.url
        let configuration = WKSnapshotConfiguration()
        configuration.rect = webView.bounds
        let domJSON = try? await webView.callAsyncJavaScript(
            Self.collectDOM, arguments: [:], in: nil, contentWorld: LiveWebView.Coordinator.shortcutWorld
        ) as? String
        try Task.checkCancellation()
        // WebKit renders the point-sized rect at the window's backing scale.
        let image = try await webView.takeSnapshot(configuration: configuration)
        let bitmaps = image.representations.compactMap { $0 as? NSBitmapImageRep }
        let bitmap = bitmaps.max { $0.pixelsWide < $1.pixelsWide }
            ?? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))
        guard let bitmap, let data = bitmap.representation(using: .png, properties: [:]) else {
            throw SnapshotError.unavailable
        }
        let domIndex = !webView.isLoading && webView.url == url && webView.bounds == configuration.rect
            ? domJSON.flatMap {
                DOMSnapshotIndex.parse(jsonData: Data($0.utf8),
                                       pixelSize: CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
            }
            : nil
        return (data, domIndex)
    }

    private static let collectDOM = #"""
        const viewportWidth = window.innerWidth;
        const viewportHeight = window.innerHeight;
        const skipped = new Set(["head", "script", "style", "meta", "link", "noscript", "template"]);
        const meaningful = /^(a|button|input|select|textarea|label|summary|img|svg|h[1-6])$/;
        const blockingTags = new Set(["button", "input", "select", "textarea", "img", "svg", "canvas", "video", "iframe"]);
        const identifier = /^[a-zA-Z_][a-zA-Z0-9_-]*$/;
        const limit = 400;
        const buckets = [[], [], []];
        const styleCache = new WeakMap();
        const styleOf = element => {
            let style = styleCache.get(element);
            if (!style) {
                style = getComputedStyle(element);
                styleCache.set(element, style);
            }
            return style;
        };

        const composedParent = node => {
            if (!node) return null;
            if (node.parentElement) return node.parentElement;
            const parent = node.parentNode;
            return parent && parent.nodeType === Node.DOCUMENT_FRAGMENT_NODE && parent.host ? parent.host : null;
        };

        const composedContains = (ancestor, node) => {
            for (let cur = node; cur; ) {
                if (cur === ancestor) return true;
                if (cur.parentNode) {
                    cur = cur.parentNode;
                } else if (cur.host) {
                    cur = cur.host;
                } else {
                    return false;
                }
            }
            return false;
        };

        const deepElementsFromPoint = (x, y) => {
            const result = [];
            const seen = new Set();
            const visitedRoots = new Set();
            const walkRoot = root => {
                if (!root || visitedRoots.has(root) || typeof root.elementsFromPoint !== "function") return;
                visitedRoots.add(root);
                const hits = root.elementsFromPoint(x, y) || [];
                for (const hit of hits) {
                    if (hit.shadowRoot && !visitedRoots.has(hit.shadowRoot)) walkRoot(hit.shadowRoot);
                    if (!seen.has(hit)) {
                        seen.add(hit);
                        result.push(hit);
                    }
                }
            };
            walkRoot(document);
            return result;
        };

        const clean = (value, length) => (value ?? "")
            .slice(0, length * 2).replace(/\s+/g, " ").trim().slice(0, length).toWellFormed();

        const cssEscape = value => {
            if (typeof CSS !== "undefined" && typeof CSS.escape === "function") return CSS.escape(value);
            return value.replace(/([^\w-])/g, "\\$1");
        };

        const localSelectorFor = element => {
            const tag = element.localName;
            const root = element.getRootNode();
            const isUnique = selector => {
                try { return root.querySelectorAll(selector).length === 1; } catch { return false; }
            };
            const id = element.id;
            if (id && id.length <= 64) {
                const escapedID = cssEscape(id);
                const idSelector = tag + "#" + escapedID;
                if (idSelector.length <= 140 && isUnique("#" + escapedID)) {
                    return idSelector.toWellFormed();
                }
            }
            let fallbackAttr = null;
            for (const attribute of ["data-testid", "data-test", "name"]) {
                const value = element.getAttribute(attribute);
                if (value && value.length <= 64 && !/[\x00-\x1f\x7f-\x9f\u2028\u2029]/.test(value)) {
                    const selector = tag + "[" + attribute + "='" + value.replace(/['\\]/g, "\\$&") + "']";
                    if (selector.length <= 140) {
                        if (isUnique(selector)) return selector.toWellFormed();
                        if (!fallbackAttr) fallbackAttr = selector.toWellFormed();
                    }
                }
            }
            const classes = [];
            for (let i = 0; i < 16 && i < element.classList.length; i++) {
                const name = element.classList[i];
                if (name.length <= 28 && identifier.test(name)) classes.push(name);
                if (classes.length === 2) break;
            }
            if (classes.length) {
                const classSelector = tag + classes.map(name => "." + name).join("");
                if (isUnique(classSelector) || !fallbackAttr) return classSelector;
            }
            return fallbackAttr || tag;
        };

        const selectorFor = element => {
            const chain = [localSelectorFor(element)];
            let cur = element;
            for (let depth = 0; depth < 4; depth++) {
                const root = cur.getRootNode();
                if (!(root instanceof ShadowRoot) || !root.host) break;
                chain.unshift(localSelectorFor(root.host));
                cur = root.host;
            }
            while (chain.length > 1 && chain.join(" >>> ").length > 140) {
                chain.shift();
            }
            return chain.join(" >>> ").slice(0, 140).toWellFormed();
        };

        const directText = element => {
            let text = "";
            let count = 0;
            for (let node = element.firstChild; node && count < 16 && text.length < 160;
                 node = node.nextSibling, count++) {
                if (node.nodeType === Node.TEXT_NODE) text += node.data.slice(0, 160 - text.length);
            }
            return clean(text, 80);
        };

        const textFor = element => {
            const text = directText(element);
            if (text || element.childElementCount !== 1) return text;
            const child = element.firstElementChild;
            if (!child.getClientRects().length) return "";
            const style = styleOf(child);
            return style.visibility === "visible" && style.opacity !== "0" ? directText(child) : "";
        };

        const isVisiblyBlocking = element => {
            const tag = element.localName;
            if (tag === "html" || tag === "body") return false;
            const style = styleOf(element);
            if (style.visibility !== "visible" || style.opacity === "0" || style.pointerEvents === "none") return false;
            if (blockingTags.has(tag)) return true;
            if (style.backgroundImage && style.backgroundImage !== "none") return true;
            const bg = style.backgroundColor;
            if (bg && bg !== "transparent") {
                const match = bg.match(/rgba?\(\s*[\d.]+\s*,\s*[\d.]+\s*,\s*[\d.]+(?:\s*,\s*([\d.]+))?\s*\)/);
                if (!match) return true;
                const alpha = match[1] === undefined ? 1 : parseFloat(match[1]);
                if (alpha > 0.05) return true;
            }
            return false;
        };

        const visibleRectFor = element => {
            const r = element.getBoundingClientRect();
            let left = Math.max(0, r.left);
            let top = Math.max(0, r.top);
            let right = Math.min(viewportWidth, r.right);
            let bottom = Math.min(viewportHeight, r.bottom);
            if (right <= left || bottom <= top) return null;

            const selfStyle = styleOf(element);
            let fixed = selfStyle.position === "fixed";
            let absolute = selfStyle.position === "absolute";
            for (let parent = composedParent(element); parent && parent !== document.documentElement;
                 parent = composedParent(parent)) {
                const ps = styleOf(parent);
                if (ps.display === "none" || ps.opacity === "0" || ps.contentVisibility === "hidden") return null;
                const isCB = ps.transform !== "none" || ps.filter !== "none" || ps.perspective !== "none" ||
                    /paint|layout|strict|content/.test(ps.contain || "");
                if (fixed) {
                    if (!isCB) continue;
                    fixed = false;
                } else if (absolute) {
                    if (ps.position === "static" && !isCB) continue;
                    absolute = false;
                }
                const clipX = /(hidden|clip|scroll|auto)/.test(ps.overflowX);
                const clipY = /(hidden|clip|scroll|auto)/.test(ps.overflowY);
                if (clipX || clipY) {
                    const pr = parent.getBoundingClientRect();
                    if (clipX) {
                        left = Math.max(left, pr.left);
                        right = Math.min(right, pr.right);
                    }
                    if (clipY) {
                        top = Math.max(top, pr.top);
                        bottom = Math.min(bottom, pr.bottom);
                    }
                    if (right <= left || bottom <= top) return null;
                }
                if (ps.position === "fixed") {
                    fixed = true;
                    absolute = false;
                } else if (ps.position === "absolute") {
                    absolute = true;
                }
            }
            return { x: left, y: top, width: right - left, height: bottom - top };
        };

        const isFullyOccluded = (element, rect) => {
            if (styleOf(element).pointerEvents === "none") return false;
            const clampX = x => Math.max(0.5, Math.min(viewportWidth - 0.5, x));
            const clampY = y => Math.max(0.5, Math.min(viewportHeight - 0.5, y));
            const cx = clampX(rect.x + rect.width / 2);
            const cy = clampY(rect.y + rect.height / 2);
            const points = [[cx, cy]];
            if (rect.width >= 4 && rect.height >= 4) {
                const dx = Math.min(2, rect.width * 0.2);
                const dy = Math.min(2, rect.height * 0.2);
                points.push(
                    [clampX(rect.x + dx), clampY(rect.y + dy)],
                    [clampX(rect.x + rect.width - dx), clampY(rect.y + dy)],
                    [clampX(rect.x + dx), clampY(rect.y + rect.height - dy)],
                    [clampX(rect.x + rect.width - dx), clampY(rect.y + rect.height - dy)]
                );
            }
            for (const [px, py] of points) {
                const stack = deepElementsFromPoint(px, py);
                let blocked = false;
                for (const hit of stack) {
                    if (composedContains(element, hit) || composedContains(hit, element)) break;
                    if (isVisiblyBlocking(hit)) {
                        blocked = true;
                        break;
                    }
                }
                if (!blocked) return false;
            }
            return true;
        };

        const visited = new Set();
        let nextOrder = 0;
        const consider = element => {
            if (!element || !(element instanceof Element) || visited.has(element)) return false;
            visited.add(element);
            const tag = element.localName;
            if (tag === "html" || tag === "body" || skipped.has(tag)) return false;
            const style = styleOf(element);
            if (style.display === "none" || style.opacity === "0" ||
                style.contentVisibility === "hidden" || style.visibility !== "visible") return false;
            const rect = visibleRectFor(element);
            if (!rect) return false;
            const role = clean(element.getAttribute("role"), 48);
            const priority = role || meaningful.test(tag) ? 2 : 0;
            const text = priority || buckets[1].length < limit ? textFor(element) : "";
            const bucket = buckets[priority || (text ? 1 : 0)];
            if (bucket.length >= limit) return false;
            if (isFullyOccluded(element, rect)) return false;
            const associatedLabel = element.labels?.[0];
            const label = clean(element.getAttribute("aria-label"), 80) ||
                          clean(element.getAttribute("alt"), 80) ||
                          clean(element.getAttribute("placeholder"), 80) ||
                          (associatedLabel ? textFor(associatedLabel) : "");
            bucket.push({
                element,
                order: nextOrder++,
                tag,
                selector: selectorFor(element),
                role,
                label,
                text,
                rect,
                coveredBy: []
            });
            return true;
        };

        const deadline = performance.now() + 150;

        // Pass 1: viewport-first hit grid (piercing open shadow roots) so visible controls
        // are always grounded even when preceded by thousands of empty nodes.
        if (viewportWidth > 0 && viewportHeight > 0) {
            const cols = 14;
            const rows = 10;
            for (let r = 0; r < rows && buckets[2].length < limit; r++) {
                if (performance.now() >= deadline) break;
                const py = ((r + 0.5) / rows) * viewportHeight;
                for (let c = 0; c < cols && buckets[2].length < limit; c++) {
                    const px = ((c + 0.5) / cols) * viewportWidth;
                    const hits = deepElementsFromPoint(px, py);
                    for (let h = 0; h < Math.min(hits.length, 3); h++) {
                        let cur = hits[h];
                        for (let depth = 0; cur && depth < 5; depth++, cur = composedParent(cur)) {
                            consider(cur);
                        }
                    }
                }
            }
        }

        // Pass 2: fast native interactive control sweep (handles small controls between grid lines).
        if (buckets[2].length < limit) {
            const controlDeadline = Math.max(deadline, performance.now() + 40);
            const controls = document.querySelectorAll(
                "button, a[href], input, select, textarea, label, summary, img, [role]"
            );
            for (let i = 0; i < controls.length && i < 600 && buckets[2].length < limit; i++) {
                if (i % 16 === 0 && performance.now() >= controlDeadline) break;
                const el = controls[i];
                if (visited.has(el)) continue;
                const r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0 || r.left >= viewportWidth || r.top >= viewportHeight ||
                    r.right <= 0 || r.bottom <= 0) continue;
                consider(el);
            }
        }

        // Pass 3: bounded document-order traversal (including slots and shadow roots).
        const pending = [{ element: document.documentElement, siblings: false }];
        for (let steps = 0; pending.length && steps < 2500 && buckets[2].length < limit; steps++) {
            if (steps >= 16 && steps % 4 === 0 && performance.now() >= deadline) break;
            const { element, siblings } = pending.pop();
            if (siblings && element.nextElementSibling) {
                pending.push({ element: element.nextElementSibling, siblings: true });
            }
            const tag = element.localName;
            if (skipped.has(tag)) continue;
            const style = styleOf(element);
            if (style.display === "none" || style.opacity === "0" || style.contentVisibility === "hidden") continue;

            if (element instanceof HTMLSlotElement) {
                const assigned = element.assignedNodes();
                if (assigned.length) {
                    for (let i = Math.min(assigned.length, 2500) - 1; i >= 0; i--) {
                        if (assigned[i] instanceof Element) pending.push({ element: assigned[i], siblings: false });
                    }
                } else if (element.firstElementChild) {
                    pending.push({ element: element.firstElementChild, siblings: true });
                }
            } else {
                const child = (element.shadowRoot ?? element).firstElementChild;
                if (child) pending.push({ element: child, siblings: true });
            }
            consider(element);
        }

        const topHost = node => {
            let cur = node;
            while (cur) {
                const root = cur.getRootNode();
                if (root instanceof ShadowRoot && root.host) cur = root.host;
                else break;
            }
            return cur;
        };
        const compareDOM = (a, b) => {
            if (a.element === b.element) return 0;
            const pos = a.element.compareDocumentPosition(b.element);
            if (pos & Node.DOCUMENT_POSITION_FOLLOWING) return -1;
            if (pos & Node.DOCUMENT_POSITION_PRECEDING) return 1;
            const ha = topHost(a.element);
            const hb = topHost(b.element);
            if (ha !== hb) {
                const hpos = ha.compareDocumentPosition(hb);
                if (hpos & Node.DOCUMENT_POSITION_FOLLOWING) return -1;
                if (hpos & Node.DOCUMENT_POSITION_PRECEDING) return 1;
            }
            return a.order - b.order;
        };

        const selected = buckets.reverse().flat().slice(0, limit).sort(compareDOM);

        // Compute front-to-back stacking evidence for overlapping non-ancestor elements.
        let pairChecks = 0;
        for (let i = 0; i < selected.length && pairChecks < 250; i++) {
            const a = selected[i];
            const ar = a.rect;
            for (let j = i + 1; j < selected.length && pairChecks < 250; j++) {
                const b = selected[j];
                const br = b.rect;
                const ix1 = Math.max(ar.x, br.x);
                const iy1 = Math.max(ar.y, br.y);
                const ix2 = Math.min(ar.x + ar.width, br.x + br.width);
                const iy2 = Math.min(ar.y + ar.height, br.y + br.height);
                if (ix2 <= ix1 || iy2 <= iy1) continue;
                if (composedContains(a.element, b.element) || composedContains(b.element, a.element)) continue;
                pairChecks++;
                const cx = Math.max(0.5, Math.min(viewportWidth - 0.5, (ix1 + ix2) / 2));
                const cy = Math.max(0.5, Math.min(viewportHeight - 0.5, (iy1 + iy2) / 2));
                const stack = deepElementsFromPoint(cx, cy);
                let posA = -1;
                let posB = -1;
                for (let k = 0; k < stack.length; k++) {
                    const hit = stack[k];
                    if (posA === -1 && composedContains(a.element, hit)) posA = k;
                    if (posB === -1 && composedContains(b.element, hit)) posB = k;
                    if (posA !== -1 && posB !== -1) break;
                }
                if (posA !== -1 && (posB === -1 || posA < posB) && isVisiblyBlocking(a.element)) {
                    b.coveredBy.push(i);
                } else if (posB !== -1 && (posA === -1 || posB < posA) && isVisiblyBlocking(b.element)) {
                    a.coveredBy.push(j);
                }
            }
        }

        const elements = selected.map(({ tag, selector, role, label, text, rect, coveredBy }) => ({
            tag, selector, role, label, text, rect,
            ...(coveredBy.length ? { coveredBy } : {})
        }));
        return JSON.stringify({ viewportWidth, viewportHeight, elements });
        """#

    private enum SnapshotError: LocalizedError {
        case unavailable

        var errorDescription: String? { "Snapshot image is unavailable." }
    }
}

private struct LiveWebView: NSViewRepresentable {
    let browser: WebBrowser
    let url: URL
    let webOrigin: WebOriginContext?
    let isolateStorage: Bool
    let onDisplayURLChange: @MainActor (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(browser: browser, webOrigin: webOrigin, onDisplayURLChange: onDisplayURLChange)
    }

    func makeNSView(context: Context) -> WKWebView {
        let coordinator = context.coordinator
        coordinator.webOrigin = webOrigin
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = isolateStorage ? .nonPersistent() : .default()
        let content = configuration.userContentController
        content.add(coordinator, contentWorld: Coordinator.shortcutWorld, name: Coordinator.shortcutName)
        content.addUserScript(WKUserScript(source: Coordinator.shortcuts, injectionTime: .atDocumentStart,
                                          forMainFrameOnly: false, in: Coordinator.shortcutWorld))
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.navigationDelegate = coordinator
        view.uiDelegate = coordinator
        browser.webView = view
        browser.initialURL = url
        browser.requestedURL = url
        browser.currentURL = nil
        browser.failure = nil
        browser.failedURL = nil
        coordinator.observe(view)
        view.load(URLRequest(url: url))
        return view
    }

    func updateNSView(_ view: WKWebView, context: Context) {
        context.coordinator.webOrigin = webOrigin
        guard url != browser.initialURL else { return }
        // WebKit can still report the previous forward's URL until the new page commits.
        context.coordinator.awaitingReplacementCommit = true
        browser.currentURL = nil
        browser.initialURL = url
        browser.requestedURL = url
        browser.failure = nil
        browser.failedURL = nil
        view.load(URLRequest(url: url))
    }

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
        var webOrigin: WebOriginContext?
        var onDisplayURLChange: @MainActor (URL) -> Void
        var awaitingReplacementCommit = false

        init(browser: WebBrowser, webOrigin: WebOriginContext?, onDisplayURLChange: @escaping @MainActor (URL) -> Void) {
            self.browser = browser
            self.webOrigin = webOrigin
            self.onDisplayURLChange = onDisplayURLChange
        }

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
            if !awaitingReplacementCommit {
                browser.currentURL = view.url
                if let url = view.url {
                    onDisplayURLChange(WebPreviewView.displayURL(for: url, webOrigin: webOrigin))
                }
            }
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
                if action.targetFrame?.isMainFrame == true {
                    switch WebPreviewView.navigationDecision(for: url, webOrigin: webOrigin) {
                    case .allow:
                        browser?.requestedURL = url
                        return .allow
                    case let .redirect(rewritten):
                        browser?.requestedURL = rewritten
                        webView.load(URLRequest(url: rewritten))
                        return .cancel
                    case let .block(reason):
                        browser?.failure = reason
                        browser?.failedURL = url
                        return .cancel
                    }
                }
                return .allow
            }
            guard url.absoluteString == "about:blank", let frame = action.targetFrame,
                  !frame.isMainFrame || webView.backForwardList.currentItem == nil else { return .cancel }
            return .allow
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if action.targetFrame == nil, let url = action.request.url, WebBrowser.allowsHTTP(url) {
                switch WebPreviewView.navigationDecision(for: url, webOrigin: webOrigin) {
                case .allow:
                    webView.load(action.request)
                case let .redirect(rewritten):
                    webView.load(URLRequest(url: rewritten))
                case let .block(reason):
                    browser?.failure = reason
                    browser?.failedURL = url
                }
            }
            return nil
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            browser?.failure = nil
            browser?.failedURL = nil
            updateNavigationState()
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            awaitingReplacementCommit = false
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
