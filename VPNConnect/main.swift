import Cocoa

// The guard runs as the same binary under a one-shot LaunchAgent. This must be
// the first thing the process does: no NSApplication, no AppDelegate, no run
// loop. A normal launch returns nil and falls through to the app below.
if let guardExit = RemoteRouterGuard.runIfRequested() {
    exit(guardExit)
}

// Explicitly set the application delegate before NSApplicationMain starts the run loop.
// This is required because we don't have a Main.storyboard or MainMenu.xib to wire it up.
// NOTE: Use NSApplication.shared, NOT NSApp — NSApp is an IUO that isn't set until
// NSApplicationMain() runs, so accessing it before that call crashes with a nil unwrap.
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
