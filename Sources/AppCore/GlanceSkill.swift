import Foundation

public enum GlanceSkill {
    public enum Action: String, Equatable {
        case show, setup, remove
    }

    public static let contents = """
    ---
    name: rex-glance
    description: Open local or Rex files in a review HUD, request human decisions and read anchored feedback.
    ---

    # Rex Glance

    Use Glance from Codex, Claude Code, or Antigravity when the user needs to inspect a change or make a review decision. Run the CLI on the Mac running Rex Glance. Use `--server HOST --session SESSION --block BLOCK` when targeting a specific Rex pane. Inside Rex, `REX_BLOCK` supplies the current pane by default.

    - Preview a location with `glance open Sources/Parser.swift:42 --mode diff`. Omit the path to inspect the focused pane.
    - Preview a live dev server with `glance open http://localhost:3000` or capture visual feedback with `glance review --url http://localhost:3000/settings --wait --json`.
    - Compare the working tree against a base ref (covering branch commits and uncommitted edits) with `glance open --base main` or `glance review --base main --question "Ready to merge?" --wait --json`.
    - Ask for a decision with `glance review Sources/Parser.swift Tests/ParserTests.swift --question "Is this behavior correct?" --wait --json`. Read `decision`, `notes`, and `formattedNotes` from the returned review result. Treat `dismissed` and `timed_out` as unresolved. Use `--timeout SECONDS` to set how long to wait.
    - Reuse `--idempotency-key KEY` when retrying the same review request. A review submitted without `--wait` returns a review ID. Check its receipt with `glance review status <ID>` or `glance review status --idempotency-key KEY`. Add `--wait` to wait for the decision or `--json` to read the receipt as JSON.
    - After addressing review comments, submit a follow-up delta review with `glance review --base main --parent <review-id> --wait --json`. In MCP, pass the prior review UUID as `parent_review_id` to `glance_request_review`.
    - When a receipt includes `result.reviewedManifest`, compare its `scopePaths` and the digests in `viewedArtifacts` against the current files before applying the approval to later edits. Request a follow-up review if the scope or digests have changed.
    - Focus attention with repeatable `--callout 'Sources/Parser.swift:42-48:warn:Check the fallback'` or `--callout '12:question:Is this label clear?'`. Use the path prefix to apply a callout to one file in a multi-file review.
    - Preview a before/after pair with `glance open --compare before.png after.png`, or use the same pair with `glance review --wait --json`.
    - From a remote Linux/macOS host with a forwarded socket (`./scripts/glance-tunnel.sh <host> --install-remote` on Mac, `export GLANCE_SERVER=<host>` on the remote host), run `glance-remote open src/app.ts`, `glance-remote review --base main --question "Ready to merge?" --wait --json`, or `glance-remote inbox`.
    - For origin-aware remote dev-server previews, run `glance-remote open http://localhost:3000` or `glance-remote review http://localhost:3000 --wait` on the remote host. Glance manages a Mac loopback SSH `-L` forward per (host, port), displays a remote host badge, keeps notes and crops tied to the originating remote host, and cleans up forwards automatically.
    - Inspect waiting agents with `glance inbox --json`. Open the next item with `glance inbox next`.
    - To use MCP, configure the client to launch `glance mcp` over stdio. It exposes `glance_show_preview` and `glance_request_review` (both accepting optional `base` and `pwd` arguments), plus `glance_inbox_list`.
    - Pass `idempotency_key` to `glance_request_review` for retries. Use `glance_review_status` with `review_id` or `idempotency_key` to retrieve the receipt.
    """ + "\n"

    static func run(_ action: Action, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws {
        let file = home.appendingPathComponent(".gemini/config/skills/rex-glance/SKILL.md")
        switch action {
        case .show:
            print(contents, terminator: "")
        case .setup:
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: file, atomically: true, encoding: .utf8)
            print(file.path)
        case .remove:
            do {
                try FileManager.default.removeItem(at: file)
            } catch let error as CocoaError where error.code == .fileNoSuchFile || error.code == .fileReadNoSuchFile {
                return
            }
        }
    }
}
