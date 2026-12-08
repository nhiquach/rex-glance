import Foundation
import GlanceCore
@testable import HUDUI

enum RemoteWebHUDTests {
    private static let hostA = "devbox-a.example.test"
    private static let hostB = "devbox-b.example.test"
    private static let page = "http://localhost:3000"
    private static let suite = "remote web HUD"

    static func register(_ runner: TestRunner) {
        runner.test(suite, "display URLs restore the original authority and keep the navigation location") {
            for (host, loaded, expected) in [
                ("localhost", "http://127.0.0.1:54321/settings?tab=2#top", "http://localhost:3000/settings?tab=2#top"),
                ("127.0.0.1", "http://localhost:54321/foo", "http://127.0.0.1:3000/foo"),
                ("[::1]", "http://127.0.0.1:54321/a%2Fb?q=a%20b#top", "http://[::1]:3000/a%2Fb?q=a%20b#top"),
                ("[::1]", "http://[::1]:54321/foo", "http://[::1]:3000/foo"),
            ] {
                let origin = try makeOrigin(remoteHost: host)
                try expectEqual(origin.displayURL(for: require(URL(string: loaded))).absoluteString, expected)
            }
        }

        runner.test(suite, "load URLs use the forwarded authority and unrelated URLs pass through") {
            for host in ["localhost", "127.0.0.1", "[::1]"] {
                let origin = try makeOrigin(remoteHost: host)
                let route = try require(URL(string: "http://\(host):3000/settings?tab=2#top"))
                try expectEqual(origin.loadURL(for: route).absoluteString, "http://127.0.0.1:54321/settings?tab=2#top")
                let unrelated = [
                    "https://auth.example.test/callback",
                    "http://auth.example.test:3000/callback",
                    "http://auth.example.test:54321/callback",
                    "http://127.0.0.1:9999/other",
                    "https://localhost:3000/other",
                    "https://localhost:54321/other",
                ]
                for value in unrelated {
                    let url = try require(URL(string: value))
                    try expectEqual(origin.loadURL(for: url), url)
                    try expectEqual(origin.displayURL(for: url), url)
                }
            }
        }

        runner.test(suite, "parser identifies loopback hosts, effective ports, and remote servers") {
            for host in ["localhost", "127.0.0.1", "127.0.0.42", "::1", "[::1]", "0.0.0.0", "app.localhost"] {
                try expect(GlanceURLParser.isLoopbackHost(host), "Expected loopback host: \(host)")
            }
            for host in ["example.com", "192.168.1.10", "127.0.0.999"] {
                try expect(!GlanceURLParser.isLoopbackHost(host), "Unexpected loopback host: \(host)")
            }
            for (raw, port) in [
                ("http://localhost:3000/", 3000),
                ("http://localhost/", 80),
                ("https://localhost/", 443),
                ("https://[::1]:8443/", 8443),
            ] {
                try expectEqual(GlanceURLParser.effectivePort(for: require(URL(string: raw))), port)
            }
            for server in [nil, "", "  \n", "local", " localhost ", "LOCALHOST"] {
                try expect(!GlanceURLParser.isRemoteServer(server), "Unexpected remote server: \(server ?? "nil")")
            }
            try expect(GlanceURLParser.isRemoteServer(hostB))
        }

        runner.test(suite, "controller binds, replaces, and clears the active session's reconnect callback") { @MainActor in
            let controller = HUDWindowController()
            let presenter: any HUDPresenting = controller
            var calls = [String]()
            presenter.onReconnectWebForward = { calls.append("initial") }
            let session = controller.reviewSession(for: ReviewContext(reviewID: UUID()))
            session.onReconnectWebForward?()

            presenter.onReconnectWebForward = { calls.append("replacement") }
            session.onReconnectWebForward?()
            presenter.onReconnectWebForward = nil

            try expectEqual(calls, ["initial", "replacement"])
            try expect(session.onReconnectWebForward == nil)
        }

        runner.test(suite, "reconnect refreshes the forwarded URL and preserves the active review") { @MainActor in
            let controller = HUDWindowController()
            let review = ReviewContext(reviewID: UUID(), question: "Review the settings page", actions: [.requestChanges])
            let session = controller.reviewSession(for: review)
            let origin = try makeOrigin()
            let before = makeDocument(origin: origin, candidates: [candidate(hostA), candidate(hostB)])
            session.present(before)
            let viewID = session.activeViewID

            let navigated = try require(URL(string: "http://127.0.0.1:54321/settings?tab=2#top"))
            let snapshotURL = WebPreviewView.displayURL(for: navigated, webOrigin: origin)
            let pixels = Data([1, 2, 3])
            let button = DOMElementInfo(tag: "button", selector: "#save", rect: DOMRect(x: 0, y: 0, width: 50, height: 30))
            let index = DOMSnapshotIndex(elements: [button], viewportPixelSize: CGSize(width: 100, height: 100))
            session.webSnapshot = WebSnapshot(pngData: pixels, url: snapshotURL, viewport: .desktop, domIndex: index)
            session.webAnnotating = true
            session.resolveWebElement = { index.element(for: $0) }
            session.begin(.imagePin(x: 10, y: 10))
            session.queue.draftText = "Align the save button"
            session.queue.commit()
            session.begin(.imageBox(x: 0, y: 0, width: 55, height: 35))
            session.queue.draftText = "Open draft"
            let draft = session.exportParkedDraft()
            let note = try require(draft.notes.first)

            let renewed = try makeOrigin(localPort: 54322)
            controller.updateReloadResult(makeDocument(origin: renewed))

            try expectEqual(session.review, review)
            try expectEqual(session.document?.webOrigin, renewed)
            try expectEqual(session.document?.kind, before.kind)
            try expectEqual(session.document?.webOrigin?.forwardedURL.absoluteString, "http://127.0.0.1:54322")
            try expectEqual(session.candidates, before.candidates)
            try expectEqual(session.activeViewID, viewID)
            try expectEqual(session.webSnapshot?.url.absoluteString, "http://localhost:3000/settings?tab=2#top")
            try expectEqual(session.webSnapshot?.pngData, pixels)
            try expectEqual(session.webSnapshot?.viewport, .desktop)
            try expectEqual(session.webSnapshot?.domIndex, index)
            try expect(session.webAnnotating)
            try expectEqual(session.exportParkedDraft(), draft)
            try expectEqual(note.path, snapshotURL.absoluteString)
            try expectEqual(note.element, button)
            let steering = SteeringFormatter.format(session.queue.notes)
            try expect(steering.contains("http://localhost:3000/settings?tab=2#top"))
            try expect(!steering.contains("54321"))
        }

        runner.test(suite, "candidate strip and switcher distinguish identical URLs on different hosts") { @MainActor in
            let session = HUDSession()
            let candidates = [candidate(hostA), candidate(hostB)]
            session.present(makeDocument(origin: try makeOrigin(), candidates: candidates))
            let labels = ["\(hostA) · localhost:3000/", "\(hostB) · localhost:3000/"]
            try expectEqual(candidates.map { session.candidateLabel($0) }, labels)
            try expectEqual(session.quickSwitcherItems.map(\.title), labels)
            try expectEqual(session.activeViewID, "candidate:0:\(page)")

            session.onSelect = { _ in }
            session.selectCandidate(1)
            let second = try makeOrigin(originHost: hostB, localPort: 54322)
            session.present(makeDocument(origin: second, candidates: candidates))
            try expectEqual(session.activeViewID, "candidate:1:\(page)")
            try expectEqual(session.document?.webOrigin, second)
        }

        runner.test(suite, "candidate labels also distinguish servers when paths differ but host and port match") { @MainActor in
            let session = HUDSession()
            let paths = [
                candidate(hostA, path: "http://LOCALHOST:3000/settings"),
                candidate(hostB, path: "http://localhost:3000/profile"),
                candidate("local", path: "http://localhost:3000/help"),
                candidate(hostB, path: "http://localhost:4000/settings"),
            ]
            session.present(makeDocument(origin: try makeOrigin(), candidates: paths))
            try expectEqual(paths.map { session.candidateLabel($0) }, [
                "\(hostA) · LOCALHOST:3000/settings",
                "\(hostB) · localhost:3000/profile",
                "localhost:3000/help",
                "localhost:4000/settings",
            ])
        }

        runner.test(suite, "preview display mapping preserves the remote route and leaves other URLs alone") { @MainActor in
            let origin = try makeOrigin()
            let forwarded = try require(URL(string: "http://127.0.0.1:54321/settings?tab=2#top"))
            let external = try require(URL(string: "https://auth.example.test/callback"))
            try expectEqual(WebPreviewView.displayURL(for: forwarded, webOrigin: origin).absoluteString,
                            "http://localhost:3000/settings?tab=2#top")
            try expectEqual(WebPreviewView.displayURL(for: external, webOrigin: origin), external)
            try expectEqual(WebPreviewView.displayURL(for: forwarded, webOrigin: nil), forwarded)
        }

        runner.test("remote web HUD", "navigation policy rewrites remote-origin redirects and blocks local port escapes") {
            let origin = try makeOrigin(originHost: hostB, remoteHost: "localhost", localPort: 54321)
            let sameForward = try require(URL(string: "http://127.0.0.1:54321/settings?tab=2"))
            try expectEqual(WebPreviewView.navigationDecision(for: sameForward, webOrigin: origin), .allow)

            let originRedirect = try require(URL(string: "http://localhost:3000/login?next=%2Fapp"))
            let expectedRewritten = try require(URL(string: "http://127.0.0.1:54321/login?next=%2Fapp"))
            try expectEqual(WebPreviewView.navigationDecision(for: originRedirect, webOrigin: origin), .redirect(expectedRewritten))

            let macEscape = try require(URL(string: "http://127.0.0.1:8080/local-secret"))
            if case let .block(reason) = WebPreviewView.navigationDecision(for: macEscape, webOrigin: origin) {
                try expect(reason.contains(hostB))
            } else {
                throw AssertionFailure(message: "Expected local escape to be blocked", file: #filePath, line: #line)
            }

            let stalePort = try require(URL(string: "http://127.0.0.1:54000/old"))
            if case .block = WebPreviewView.navigationDecision(for: stalePort, webOrigin: origin) {
                // Expected
            } else {
                throw AssertionFailure(message: "Expected obsolete forward port to be blocked", file: #filePath, line: #line)
            }

            let external = try require(URL(string: "https://oauth.example.test/authorize"))
            try expectEqual(WebPreviewView.navigationDecision(for: external, webOrigin: origin), .allow)
        }

        runner.test("remote web HUD", "reconnect increments generation and preserves navigated display route") {
            try await MainActor.run {
                let session = HUDSession()
                let first = try makeOrigin(originHost: hostB, remoteHost: "localhost", localPort: 54321)
                let doc = makeDocument(origin: first)
                session.present(doc)
                session.webLastDisplayURL = try require(URL(string: "http://localhost:3000/settings?tab=2"))
                let initialGen = session.webReconnectGeneration

                let second = try makeOrigin(originHost: hostB, remoteHost: "localhost", localPort: 54322)
                var updated = doc
                updated.webOrigin = second
                session.applyReloadedDocument(updated)
                try expectEqual(session.webReconnectGeneration, initialGen + 1)
                try expectEqual(session.webLastDisplayURL?.absoluteString, "http://localhost:3000/settings?tab=2")
                try expectEqual(
                    second.loadURL(for: try require(session.webLastDisplayURL)).absoluteString,
                    "http://127.0.0.1:54322/settings?tab=2"
                )
            }
        }
    }

    private static func makeOrigin(
        originHost: String = hostA,
        remoteHost: String = "localhost",
        localPort: Int = 54321
    ) throws -> WebOriginContext {
        WebOriginContext(
            originHost: originHost,
            originalURL: try require(URL(string: "http://\(remoteHost):3000")),
            forwardedURL: try require(URL(string: "http://127.0.0.1:\(localPort)")),
            localPort: localPort,
            remoteHost: remoteHost,
            remotePort: 3000
        )
    }

    private static func candidate(_ server: String, path: String = page) -> ExtractedCandidate {
        ExtractedCandidate(rawPath: path, resolvedPath: path, sourceHint: server)
    }

    private static func makeDocument(origin: WebOriginContext, candidates: [ExtractedCandidate] = []) -> LoadedDocument {
        let path = origin.originalURL.absoluteString
        return LoadedDocument(
            target: GlanceTarget(server: origin.originHost, path: path, mode: .web),
            displayPath: path,
            resolvedPath: path,
            kind: .webURL(origin.originalURL),
            candidates: candidates,
            webOrigin: origin,
            transportUsed: .local
        )
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }
}
