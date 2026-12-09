import AppKit

// Command-line checks (--selftest, --render, --probe) run without any UI; otherwise start the menu bar app.
if let code = CLI.run(CommandLine.arguments) {
    Log.flush()
    exit(code)
}
TimbreApp.main()
