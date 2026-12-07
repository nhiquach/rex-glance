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
    - Ask for a decision with `glance review Sources/Parser.swift Tests/ParserTests.swift --question "Is this behavior correct?" --wait --json`. Read `decision`, `notes`, and `formattedNotes` from the returned review result. Treat `dismissed` and `timed_out` as unresolved. Use `--timeout SECONDS` to set how long to wait.
    - Focus attention with repeatable `--callout 'Sources/Parser.swift:42-48:warn:Check the fallback'` or `--callout '12:question:Is this label clear?'`. Use the path prefix to apply a callout to one file in a multi-file review.
    - Preview a before/after pair with `glance open --compare before.png after.png`, or use the same pair with `glance review --wait --json`.
    - Inspect waiting agents with `glance inbox --json`. Open the next item with `glance inbox next`.
    - To use MCP, configure the client to launch `glance mcp` over stdio. It exposes `glance_show_preview`, `glance_request_review`, and `glance_inbox_list`.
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
