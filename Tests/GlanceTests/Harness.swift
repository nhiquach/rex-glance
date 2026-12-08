import Darwin
import Foundation

struct AssertionFailure: Error, CustomStringConvertible {
    let message: String
    let file: StaticString
    let line: UInt
    var description: String { "\(file):\(line): \(message)" }
}

func expect(_ condition: @autoclosure () -> Bool, _ message: String = "Expectation failed", file: StaticString = #filePath, line: UInt = #line) throws {
    if !condition() {
        throw AssertionFailure(message: message, file: file, line: line)
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: StaticString = #filePath, line: UInt = #line) throws {
    if actual != expected {
        let prefix = message.isEmpty ? "" : "\(message): "
        throw AssertionFailure(message: "\(prefix)expected \(expected), got \(actual)", file: file, line: line)
    }
}

struct TestCase: Sendable {
    let suite: String
    let name: String
    let body: @Sendable () async throws -> Void
}

final class TestRunner {
    private(set) var cases: [TestCase] = []

    func test(_ suite: String, _ name: String, _ body: @escaping @Sendable () async throws -> Void) {
        cases.append(TestCase(suite: suite, name: name, body: body))
    }

    func run(filter: String?) async -> Int32 {
        let selected = cases.filter { tc in
            guard let filter, !filter.isEmpty else { return true }
            let full = "\(tc.suite)/\(tc.name)".lowercased()
            return full.contains(filter.lowercased())
        }
        var passed = 0
        var failed = 0
        for tc in selected {
            do {
                try await tc.body()
                print("PASS  \(tc.suite)/\(tc.name)")
                passed += 1
            } catch {
                fputs("FAIL  \(tc.suite)/\(tc.name): \(error)\n", stderr)
                failed += 1
            }
        }
        print("\nSummary: \(passed) passed, \(failed) failed (total \(selected.count))")
        return failed == 0 ? 0 : 1
    }
}

@main
struct GlanceTestsMain {
    static func main() async {
        setbuf(stdout, nil)
        var filter: String?
        let args = CommandLine.arguments
        if let idx = args.firstIndex(of: "--filter"), idx + 1 < args.count {
            filter = args[idx + 1]
        }
        let runner = TestRunner()
        CoreTransportTests.register(runner)
        HUDUITests.register(runner)
        AppCLIRexTests.register(runner)
        WebPreviewTests.register(runner)
        SettingsTests.register(runner)
        DiffViewTests.register(runner)
        DOMGroundingTests.register(runner)
        InboxLifecycleTests.register(runner)
        DeliveryAndJumpTests.register(runner)
        SearchSwitcherTests.register(runner)
        JournalReceiptTests.register(runner)
        ReceiptClientTests.register(runner)
        DeltaReviewTests.register(runner)
        DeltaHUDTests.register(runner)
        DeltaClientTests.register(runner)
        RemoteForwardTests.register(runner)
        RemoteWebHUDTests.register(runner)
        RemoteWebClientTests.register(runner)
        let code = await runner.run(filter: filter)
        exit(code)
    }
}
