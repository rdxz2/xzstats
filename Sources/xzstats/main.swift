import AppKit
import ServiceManagement

// Used by uninstall.sh to remove the login item before deleting the app.
if CommandLine.arguments.contains("--unregister-login") {
    try? SMAppService.mainApp.unregister()
    exit(0)
}

Settings.registerDefaults()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let controller = StatusController()
controller.start()
app.run()
