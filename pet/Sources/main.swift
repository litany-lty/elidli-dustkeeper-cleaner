import AppKit

if Array(CommandLine.arguments.dropFirst())==["--resource"] {exit(LeaseWire.run())}
let app = NSApplication.shared
let delegate: NSApplicationDelegate = {
    if Array(CommandLine.arguments.dropFirst())==["--anonymous-review"] { return AnonymousReviewDelegate() }
    if CommandLine.arguments.contains("--demo") { return PresentationDelegate() }
    return AppDelegate()
}()
app.delegate = delegate
app.setActivationPolicy(.accessory)
EditingCommands.install(in: app)
app.run()
