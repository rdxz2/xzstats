import AppKit

/// Right-click menu of a top-process row: Quit, Force Quit, Show in Finder.
/// A row groups every process with the same name, so actions apply to the whole group.
final class ProcessMenu: NSObject {
    /// Quitting it logs the user out immediately, and it runs as the user, so permissions do not protect it.
    private static let protected: Set<String> = ["loginwindow"]

    private let willShowAlert: () -> Void
    private var name = ""

    init(willShowAlert: @escaping () -> Void) {
        self.willShowAlert = willShowAlert
    }

    func menu(for name: String) -> NSMenu {
        self.name = name
        let procs = TopProcesses.processes(named: name)
        // Signal 0 only checks permission: false for processes of root and other users.
        let canQuit = !Self.protected.contains(name) && !procs.isEmpty && procs.allSatisfy { kill($0.pid, 0) == 0 }

        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = menu.addItem(withTitle: procs.count > 1 ? "\(name) (\(procs.count) processes)" : name, action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(.separator())
        for (label, action, enabled) in [
            ("Quit", #selector(quit), canQuit),
            ("Force Quit…", #selector(forceQuit), canQuit),
            ("Show in Finder", #selector(reveal), procs.contains { $0.path.hasPrefix("/") }),
        ] {
            let item = menu.addItem(withTitle: label, action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = enabled
        }
        return menu
    }

    // Every action looks the processes up again: the menu may have been open for a while and PIDs get reused.

    @objc private func quit() {
        let procs = TopProcesses.processes(named: name)
        // Apps get a normal quit request, so they can still ask to save changes.
        let apps = procs.compactMap { NSRunningApplication(processIdentifier: $0.pid) }.filter { $0.activationPolicy != .prohibited }
        if !apps.isEmpty {
            for app in apps { app.terminate() }
            return
        }
        guard procs.count <= 1 || confirm("Quit \(procs.count) processes named “\(name)”?", "They may be unrelated to each other.", button: "Quit All") else { return }
        signal(SIGTERM)
    }

    @objc private func forceQuit() {
        let count = TopProcesses.processes(named: name).count
        let target = count > 1 ? "“\(name)” (\(count) processes)" : "“\(name)”"
        guard confirm("Force quit \(target)?", "You will lose any unsaved changes.", button: "Force Quit") else { return }
        signal(SIGKILL)
    }

    @objc private func reveal() {
        guard let path = TopProcesses.processes(named: name).first(where: { $0.path.hasPrefix("/") })?.path else { return }
        // For app bundles show the outermost .app, not the binary inside it.
        let target = path.range(of: ".app/").map { String(path[..<$0.lowerBound]) + ".app" } ?? path
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: target)])
    }

    private func signal(_ sig: Int32) {
        for p in TopProcesses.processes(named: name) { kill(p.pid, sig) }
    }

    private func confirm(_ message: String, _ info: String, button: String) -> Bool {
        willShowAlert()
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: button).hasDestructiveAction = true
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
}
