import AppKit

// Before AppDelegate exists: its stored properties build controllers and
// stores that may create the data folder, which would hide a fresh install.
let firstRunOutcome = FirstRunPolicy.prepare()

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
