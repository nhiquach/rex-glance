import AppKit
import Foundation
import GlanceCore
@testable import HUDUI
import WebKit

enum DOMGroundingTests {
    private static let url = URL(string: "http://localhost:3000/settings")!

    static func register(_ runner: TestRunner) {
        runner.test("dom grounding", "steering notes round-trip with and without DOM details") {
            let legacy = Data(#"""
                {
                  "id":"00259683-2843-47BF-9950-FB0719796629",
                  "path":"http://localhost:3000/settings",
                  "anchor":{"imagePin":{"x":412,"y":228}},
                  "note":"Align with header"
                }
                """#.utf8)
            let decoder = JSONDecoder()
            let encoder = JSONEncoder()
            var note = try decoder.decode(SteeringNote.self, from: legacy)
            try expectEqual(note.anchor, .imagePin(x: 412, y: 228))
            try expectEqual(note.element, nil)
            try expectEqual(try decoder.decode(SteeringNote.self, from: encoder.encode(note)), note)

            let element = DOMElementInfo(tag: "button", selector: "button.save-btn", role: "button",
                                         label: "Save", text: "Save Changes",
                                         rect: DOMRect(x: 400, y: 200, width: 75, height: 40))
            note.element = element
            try expectEqual(try decoder.decode(DOMElementInfo.self, from: encoder.encode(element)), element)
            try expectEqual(try decoder.decode(SteeringNote.self, from: encoder.encode(note)), note)
        }

        runner.test("dom grounding", "summary uses text, label or role and bounds its caption") {
            try expectEqual(
                DOMElementInfo(tag: "button", selector: "button.save-btn", role: "button",
                               label: "Save", text: " Save\n\"Changes\" ").summary,
                #"button.save-btn "Save 'Changes'""#
            )
            try expectEqual(
                DOMElementInfo(tag: "img", selector: "#logo", role: "img", label: "Company logo", text: " ").summary,
                #"#logo "Company logo""#
            )
            try expectEqual(DOMElementInfo(tag: "div", selector: " ", role: "search").summary, "div role=search")
            let longText = String(repeating: "é", count: 70)
            try expectEqual(DOMElementInfo(tag: "p", selector: "p.caption", text: longText).summary,
                            "p.caption \"\(longText.prefix(47))…\"")
        }

        runner.test("dom grounding", "parser scales fractional CSS rectangles and cleans DOM metadata") {
            let data = Data(#"""
                {"viewportWidth":200,"viewportHeight":120,"elements":[
                  {"tag":"but\u0000ton", "selector":"button.save\n\t\u0000",
                   "role":" \u0007button\t", "label":"Save\n\tchanges\u001b",
                   "text":"\#(String(repeating: "x", count: 90))",
                   "rect":{"x":10.5,"y":22.25,"width":60.75,"height":20.5}},
                  {"tag":"div", "selector":"\#(String(repeating: "a", count: 160))",
                   "rect":{"x":-2.5,"y":0,"width":10,"height":1}},
                  {"tag":"p", "selector":"p", "rect":{"x":0,"y":0,"width":0,"height":10}}
                ]}
                """#.utf8)
            let index = DOMSnapshotIndex.parse(jsonData: data, scaleX: 2, scaleY: 2)
            try expectEqual(index.viewportPixelSize, CGSize(width: 400, height: 240))
            try expectEqual(index.elements.count, 2)
            try expectEqual(index.elements.first, DOMElementInfo(
                tag: "button", selector: "button.save", role: "button", label: "Save changes",
                text: String(repeating: "x", count: 80), rect: .init(x: 21, y: 45, width: 122, height: 41)
            ))
            try expectEqual(index.elements.last?.selector.count, 140)
            try expectEqual(index.elements.last?.rect?.x, -5)
            try expectEqual(DOMSnapshotIndex.parse(jsonData: data, scaleX: 3, scaleY: 2).elements.first?.rect,
                            .init(x: 32, y: 45, width: 182, height: 41))
            try expectEqual(DOMSnapshotIndex.parse(jsonData: Data(), scaleX: 2, scaleY: 2).elements, [])
            try expectEqual(DOMSnapshotIndex.parse(jsonData: data, scaleX: .infinity, scaleY: 2).elements, [])
        }

        runner.test("dom grounding", "pins select the smallest element and break ties toward controls") {
            let container = DOMElementInfo(tag: "div", selector: "#wrapper",
                                           rect: .init(x: 0, y: 0, width: 100, height: 100))
            let button = DOMElementInfo(tag: "button", selector: "#save",
                                        rect: .init(x: 20, y: 30, width: 50, height: 20))
            let sameSize = DOMElementInfo(tag: "span", selector: "#label", rect: button.rect)
            let size = CGSize(width: 120, height: 120)
            let index = DOMSnapshotIndex(elements: [container, button, sameSize], viewportPixelSize: size)
            try expectEqual(index.element(for: .imagePin(x: 25, y: 35)), button)
            try expectEqual(index.element(for: .imagePin(x: 0, y: 0)), container)
            try expectEqual(index.element(for: .imagePin(x: 70, y: 50)), container)
            try expectEqual(index.element(for: .imagePin(x: 110, y: 110)), nil)
            try expectEqual(index.element(for: .file), nil)
            try expectEqual(index.element(for: .lines(start: 1, end: 1, symbol: nil)), nil)
            try expectEqual(index.element(for: .jsonPath("$.settings")), nil)

            let role = DOMElementInfo(tag: "div", selector: "#menu", role: "menu", rect: button.rect)
            let overlapping = DOMSnapshotIndex(elements: [sameSize, button, role], viewportPixelSize: size)
            try expectEqual(overlapping.element(for: .imagePin(x: 25, y: 35)), role)
            let plain = DOMSnapshotIndex(elements: [
                sameSize, DOMElementInfo(tag: "span", selector: "#later", rect: sameSize.rect),
            ], viewportPixelSize: size)
            try expectEqual(plain.element(for: .imagePin(x: 25, y: 35))?.selector, "#later")
        }

        runner.test("dom grounding", "boxes select the element with the highest intersection over union") {
            let elements = [
                DOMElementInfo(tag: "section", selector: "#wrapper",
                               rect: .init(x: 0, y: 0, width: 200, height: 200)),
                DOMElementInfo(tag: "button", selector: "#save",
                               rect: .init(x: 10, y: 20, width: 80, height: 40)),
                DOMElementInfo(tag: "span", selector: "#caption",
                               rect: .init(x: 20, y: 25, width: 25, height: 10)),
                DOMElementInfo(tag: "a", selector: "#help",
                               rect: .init(x: 95, y: 25, width: 40, height: 40)),
            ]
            let index = DOMSnapshotIndex(elements: elements, viewportPixelSize: .init(width: 240, height: 240))
            try expectEqual(index.element(for: .imageBox(x: 8, y: 18, width: 90, height: 45))?.selector, "#save")
            try expectEqual(index.element(for: .imageBox(x: 0, y: 0, width: 200, height: 200))?.selector, "#wrapper")
            try expectEqual(index.element(for: .imageBox(x: 200, y: 0, width: 40, height: 40)), nil)
            try expectEqual(index.element(for: .imageBox(x: 10, y: 20, width: 0, height: 40)), nil)
        }

        runner.test("dom grounding", "formatter adds a single-line element summary before the note and crop") {
            var note = SteeringNote(path: url.absoluteString, anchor: .imagePin(x: 412, y: 228),
                                    note: "  Align with\nheader ")
            let prefix = "Steering notes:\n- http://localhost:3000/settings @(x:412, y:228)"
            let crop = " [crop: /tmp/glance crop.png]"
            try expectEqual(SteeringFormatter.format([note]), prefix + ": Align with header")
            note.cropPath = "/tmp/glance crop.png"
            try expectEqual(SteeringFormatter.format([note]), prefix + ": Align with header" + crop)
            note.element = DOMElementInfo(tag: "", selector: " \n ")
            try expectEqual(SteeringFormatter.format([note]), prefix + ": Align with header" + crop)
            note.element = DOMElementInfo(tag: "button", selector: "form#settings >\n button.save-btn",
                                          text: "Save Changes")
            let grounded = prefix + #" [form#settings > button.save-btn "Save Changes"]: Align with header"#
            try expectEqual(SteeringFormatter.format([note]), grounded + crop)
            note.cropPath = nil
            try expectEqual(SteeringFormatter.format([note]), grounded)

            // Preserve repeated spaces inside CSS attribute selectors and escape bracket/quote/backslash captions.
            let tricky = DOMElementInfo(
                tag: "input",
                selector: "input[name='work  email']",
                text: "closing] [opening \"quote\" \\slash\nnext"
            )
            let trickyNote = SteeringNote(path: url.absoluteString, anchor: .imagePin(x: 10, y: 20),
                                          note: "Check spacing", element: tricky)
            let formattedTricky = SteeringFormatter.format([trickyNote])
            try expectEqual(
                formattedTricky,
                #"Steering notes:\n- http://localhost:3000/settings @(x:10, y:20) [input[name='work  email'] "closing\] \[opening \"quote\" \\slash next"]: Check spacing"#
                    .replacingOccurrences(of: #"\n"#, with: "\n")
            )
            let longTricky = DOMElementInfo(
                tag: "button",
                selector: "button#long",
                text: String(repeating: "a", count: 46) + #"[""#
            )
            try expect(!longTricky.bracketSafeSummary.hasSuffix(#"\…""#),
                       "Clipped caption left dangling escape: \(longTricky.bracketSafeSummary)")
        }

        runner.test("dom grounding", "live WKWebView aligns a Retina PNG with visible light and shadow DOM") {
            try await captureLivePage()
        }

        runner.test("dom grounding", "live WKWebView filters covered and clipped elements, survives 20k spans, and disambiguates selectors") {
            try await captureEdgeCases()
        }
    }

    @MainActor
    private static func captureLivePage() async throws {
        _ = NSApplication.shared
        let viewport = CGRect(x: 0, y: 0, width: 320, height: 200)
        let window = NSWindow(contentRect: viewport, styleMask: .borderless, backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: viewport, configuration: configuration)
        let navigation = ProbeNavigation()
        webView.navigationDelegate = navigation
        window.contentView = webView
        defer { window.contentView = nil }

        webView.loadHTMLString("""
            <!doctype html>
            <style>
              body { margin: 0; }
              #container { padding: 20px; }
              button { display: block; width: 100px; height: 30px; }
              [hidden] { display: none; }
              #offscreen { position: absolute; top: 300px; }
              #transparent { opacity: 0; }
              #host { position: absolute; top: 80px; left: 20px; }
              #fields { position: absolute; top: 130px; left: 20px; }
            </style>
            <div id="container">
              <button id="save" class="save-btn">Save Changes</button>
              <button id="hidden" hidden>Hidden</button>
              <button id="invisible" style="visibility: hidden">Invisible</button>
              <button id="offscreen">Offscreen</button>
              <div id="transparent"><button id="faded">Faded</button></div>
              <div id="host"></div>
              <div id="fields">
                <label for="email-work">Work email</label>
                <input id="email-work" name="work  email">
              </div>
            </div>
            <script>
              document.querySelector("#host").attachShadow({ mode: "open" }).innerHTML =
                '<button id="shadow-save" style="width: 100px; height: 30px">Shadow Save</button>';
              document.querySelectorAll = () => { throw new Error("Page world override"); };
            </script>
            """, baseURL: url)
        let deadline = ContinuousClock.now + .seconds(10)
        while !navigation.finished, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(navigation.finished, "WKWebView did not finish loading the probe")
        let browser = WebBrowser()
        browser.webView = webView
        browser.currentURL = url
        let capture = try await browser.capture()
        let bitmap = try require(NSBitmapImageRep(data: capture.pngData))
        let index = try require(capture.domIndex)
        let width = bitmap.pixelsWide
        let height = bitmap.pixelsHigh
        try expectEqual(index.viewportPixelSize, CGSize(width: width, height: height))
        try expectEqual(width, Int(viewport.width * window.backingScaleFactor))
        try expectEqual(height, Int(viewport.height * window.backingScaleFactor))
        let coordinates = ImageCoordinates(bounds: viewport, pixelWidth: width, pixelHeight: height)
        let savePin = try require(coordinates.pin(at: CGPoint(x: 60, y: 35)))
        let save = try require(index.element(for: savePin))
        try expectEqual(save.selector, "button#save")
        try expectEqual(save.text, "Save Changes")
        let scale = Int(window.backingScaleFactor)
        try expectEqual(save.rect, DOMRect(x: 20 * scale, y: 20 * scale, width: 100 * scale, height: 30 * scale))
        let shadowPin = try require(coordinates.pin(at: CGPoint(x: 60, y: 95)))
        let shadow = try require(index.element(for: shadowPin))
        try expectEqual(shadow.selector, "div#host >>> button#shadow-save")
        try expectEqual(shadow.text, "Shadow Save")
        let input = try require(index.elements.first { $0.tag == "input" })
        try expectEqual(input.selector, "input#email-work")
        try expectEqual(input.label, "Work email")
        for selector in ["button#hidden", "button#invisible", "button#offscreen", "button#faded"] {
            try expect(!index.elements.contains { $0.selector == selector }, "Unexpected capture of \(selector)")
        }

        let session = HUDSession()
        session.present(.init(target: .init(path: url.absoluteString), displayPath: url.absoluteString,
                              resolvedPath: url.absoluteString, kind: .webURL(url), transportUsed: .local))
        session.webSnapshot = .init(pngData: capture.pngData, url: url, viewport: .auto, domIndex: index)
        session.resolveWebElement = { index.element(for: $0) }
        session.begin(savePin)
        try expectEqual(session.queue.draft?.element, save)
        session.queue.draftText = "Align with header"
        session.queue.commit()
        try expectEqual(session.queue.notes.first?.element, save)
    }

    @MainActor
    private static func captureEdgeCases() async throws {
        _ = NSApplication.shared
        let viewport = CGRect(x: 0, y: 0, width: 360, height: 240)
        let window = NSWindow(contentRect: viewport, styleMask: .borderless, backing: .buffered, defer: false)
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let webView = WKWebView(frame: viewport, configuration: configuration)
        let navigation = ProbeNavigation()
        webView.navigationDelegate = navigation
        window.contentView = webView
        defer { window.contentView = nil }

        webView.loadHTMLString("""
            <!doctype html>
            <style>
              body { margin: 0; }
              #back-covered { position: absolute; left: 20px; top: 20px; width: 50px; height: 20px; background: red; z-index: 1; }
              #front-cover { position: absolute; left: 10px; top: 15px; width: 100px; height: 30px; background: blue; z-index: 2; }
              #back-partial { position: absolute; left: 130px; top: 20px; width: 60px; height: 24px; background: green; z-index: 1; }
              #front-partial { position: absolute; left: 160px; top: 15px; width: 80px; height: 34px; background: purple; z-index: 2; }
              #clip-box { position: absolute; left: 260px; top: 20px; width: 2px; height: 2px; overflow: hidden; }
              #clipped-away { position: relative; left: 20px; width: 80px; height: 24px; }
              #clipped-tiny { position: relative; left: 0; top: 0; width: 80px; height: 24px; }
              #nested-card { position: absolute; left: 10px; top: 65px; width: 120px; height: 48px; padding: 10px; background: #eee; }
              #nested-btn { width: 60px; height: 24px; }
              #special-ids { position: absolute; left: 150px; top: 65px; }
              #special-ids button { display: block; width: 80px; height: 22px; }
              #shadows { position: absolute; left: 10px; top: 135px; display: flex; gap: 10px; }
              #after-20k { position: absolute; left: 250px; top: 135px; width: 90px; height: 28px; }
              #double-space-wrap { position: absolute; left: 10px; top: 185px; }
            </style>
            <div id="spam"></div>
            <button id="back-covered">Covered</button>
            <button id="front-cover">Front</button>
            <button id="back-partial">Partial Back</button>
            <button id="front-partial">Partial Front</button>
            <div id="clip-box">
              <button id="clipped-away">Away</button>
            </div>
            <div id="clip-tiny-box" style="position:absolute;left:290px;top:20px;width:2px;height:2px;overflow:hidden;">
              <button id="clipped-tiny">Tiny</button>
            </div>
            <div id="nested-card"><button id="nested-btn">Inside</button></div>
            <div id="special-ids">
              <button id="panel:1">Colon ID</button>
              <button id="123-go">Digit ID</button>
            </div>
            <div id="shadows">
              <div id="host-a"></div>
              <div id="host-b"></div>
            </div>
            <div id="double-space-wrap">
              <input name="work  email" style="width:120px;height:24px;">
            </div>
            <button id="after-20k">Reachable</button>
            <script>
              const spam = document.getElementById("spam");
              const frag = document.createDocumentFragment();
              for (let i = 0; i < 20000; i++) frag.appendChild(document.createElement("span"));
              spam.appendChild(frag);
              document.getElementById("host-a").attachShadow({ mode: "open" }).innerHTML =
                '<button id="same-id" style="width:80px;height:24px;">A</button>';
              document.getElementById("host-b").attachShadow({ mode: "open" }).innerHTML =
                '<button id="same-id" style="width:80px;height:24px;">B</button>';
            </script>
            """, baseURL: url)

        let deadline = ContinuousClock.now + .seconds(10)
        while !navigation.finished, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        try expect(navigation.finished, "WKWebView did not finish loading edge-case probe")

        let browser = WebBrowser()
        browser.webView = webView
        browser.currentURL = url
        let capture = try await browser.capture()
        let bitmap = try require(NSBitmapImageRep(data: capture.pngData))
        let index = try require(capture.domIndex)
        let coords = ImageCoordinates(bounds: viewport, pixelWidth: bitmap.pixelsWide, pixelHeight: bitmap.pixelsHigh)
        let scale = Int(window.backingScaleFactor)

        // 1. Completely covered small button must NOT beat opaque front button.
        let coverPin = try require(coords.pin(at: CGPoint(x: 40, y: 30)))
        try expectEqual(index.element(for: coverPin)?.selector, "button#front-cover")
        try expect(!index.elements.contains { $0.selector == "button#back-covered" },
                   "Fully covered button should not be indexed")

        // 2. Partially covered button loses in the overlap region and wins in its exposed region.
        let overlapPin = try require(coords.pin(at: CGPoint(x: 175, y: 30)))
        try expectEqual(index.element(for: overlapPin)?.selector, "button#front-partial")
        let exposedPin = try require(coords.pin(at: CGPoint(x: 140, y: 30)))
        try expectEqual(index.element(for: exposedPin)?.selector, "button#back-partial")

        // 3. Overflow-clipped elements: fully clipped is absent; 2x2 clipped rect is clamped to 2x2.
        try expect(!index.elements.contains { $0.selector == "button#clipped-away" },
                   "Fully overflow-clipped button should not be indexed")
        if let tiny = index.elements.first(where: { $0.selector == "button#clipped-tiny" }) {
            let rect = try require(tiny.rect)
            try expect(rect.width <= 2 * scale && rect.height <= 2 * scale,
                       "Clipped button rect should be clamped to 2x2 CSS px, got \(rect)")
        }

        // 4. Ordinary nested elements still resolve inner button over outer card.
        let nestedBtnPin = try require(coords.pin(at: CGPoint(x: 35, y: 85)))
        try expectEqual(index.element(for: nestedBtnPin)?.selector, "button#nested-btn")
        let nestedCardPin = try require(coords.pin(at: CGPoint(x: 115, y: 100)))
        try expectEqual(index.element(for: nestedCardPin)?.selector, "div#nested-card")

        // 5. Visible button after 20,000 empty spans is still grounded.
        let after20kPin = try require(coords.pin(at: CGPoint(x: 290, y: 148)))
        try expectEqual(index.element(for: after20kPin)?.selector, "button#after-20k")

        // 6. CSS.escape for colon & leading-digit IDs, preserved double-space name attribute, and dual shadow roots.
        let colonBtn = try require(index.elements.first { $0.text == "Colon ID" })
        try expectEqual(colonBtn.selector, #"button#panel\:1"#)
        let digitBtn = try require(index.elements.first { $0.text == "Digit ID" })
        try expect(digitBtn.selector.hasPrefix("button#") && digitBtn.selector != "button",
                   "Expected escaped leading-digit ID selector, got \(digitBtn.selector)")
        let doubleSpaceInput = try require(index.elements.first { $0.tag == "input" })
        try expectEqual(doubleSpaceInput.selector, "input[name='work  email']")

        let shadowA = try require(index.elements.first { $0.text == "A" })
        let shadowB = try require(index.elements.first { $0.text == "B" })
        try expectEqual(shadowA.selector, "div#host-a >>> button#same-id")
        try expectEqual(shadowB.selector, "div#host-b >>> button#same-id")
    }

    private static func require<T>(_ value: T?, file: StaticString = #filePath, line: UInt = #line) throws -> T {
        guard let value else { throw AssertionFailure(message: "Expected a value", file: file, line: line) }
        return value
    }
}

@MainActor
private final class ProbeNavigation: NSObject, WKNavigationDelegate {
    var finished = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
    }
}
