import AppCore
import Darwin

@main
struct GlanceCLIMain {
    static func main() {
        exit(GlanceCLI.run(Array(CommandLine.arguments.dropFirst())))
    }
}
