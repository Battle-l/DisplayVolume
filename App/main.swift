import AppKit
import Darwin

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate

// Handle SIGTERM / SIGINT gracefully so real audio output is always restored
signal(SIGTERM, SIG_IGN)
signal(SIGINT, SIG_IGN)

let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
termSource.setEventHandler {
    delegate.handleTerminationSignal()
    app.terminate(nil)
}
termSource.resume()

let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
intSource.setEventHandler {
    delegate.handleTerminationSignal()
    app.terminate(nil)
}
intSource.resume()

app.run()
