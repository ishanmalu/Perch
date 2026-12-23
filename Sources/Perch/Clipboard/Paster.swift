import AppKit

/// Presses ⌘V in the app the user came from.
enum Paster {
    private static var explained = false

    /// Hands focus back to `app`, then pastes what is on the clipboard. Waits
    /// for the app to really be in front: a fixed delay is either slow or
    /// sends the keystroke somewhere else.
    static func paste(into app: NSRunningApplication?) {
        app?.activate()
        guard Prefs.shared.clipboardPasteOnPick else { return }
        guard let app else { Notifier.show("Copied", "Press ⌘V to paste.", duration: 1.5); return }
        guard AX.isTrusted(prompt: false) else { explainCopyOnly(); return }
        whenFront(app, tries: 40)
    }

    private static func whenFront(_ app: NSRunningApplication, tries: Int) {
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier {
            // One more beat: being in front comes just before taking keys.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { sendCommandV() }
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.02) { whenFront(app, tries: tries - 1) }
        } else {
            // Never type into whichever app happens to be there instead.
            Notifier.show("Copied", "Press ⌘V to paste.", duration: 1.5)
        }
    }

    private static func explainCopyOnly() {
        guard !explained else { Notifier.show("Copied", "Press ⌘V to paste.", duration: 1.5); return }
        explained = true
        Notifier.show("Copied. Press ⌘V to paste",
                      "Perch can paste for you once it is allowed under \(SystemSettings.controlPermission).",
                      duration: 6,
                      action: .init(title: "Open System Settings") {
                          SystemSettings.openPrivacy(SystemSettings.controlPane)
                      })
    }

    static func sendCommandV() {
        let src = CGEventSource(stateID: .combinedSessionState)
        // The key that types V differs by layout; on Dvorak it is not where
        // it is on QWERTY.
        let key = CGKeyCode(KeyNames.code(for: "v") ?? 0x09)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
            e?.flags = .maskCommand
            e?.post(tap: .cgAnnotatedSessionEventTap)
        }
    }
}

/// Pastes several clips one at a time: each ⌘V gives the next one.
///
/// Useful for filling in a form. It listens for ⌘V only while a queue is
/// running, and stops when the queue is empty, when something else is copied,
/// or after five minutes.
final class PasteQueue {
    static let shared = PasteQueue()

    private var waiting: [ClipItem] = []
    private var total = 0
    private var monitor: Any?
    private var timeout: DispatchWorkItem?

    var isRunning: Bool { monitor != nil }

    func start(_ items: [ClipItem], returningTo app: NSRunningApplication?) {
        stop()
        guard let first = items.first else { return }
        guard AX.isTrusted(prompt: false) else {
            let (title, body) = AX.accessibilityMessage(feature: "Pasting one at a time needs to notice ⌘V.")
            Notifier.needsPermission(title, body, pane: SystemSettings.controlPane)
            return
        }
        waiting = Array(items.dropFirst())
        total = items.count
        ClipboardStore.shared.copy([first])
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] e in
            guard !e.isARepeat, e.modifierFlags.intersection([.command, .control, .option]) == .command,
                  e.charactersIgnoringModifiers?.lowercased() == "v" else { return }
            // The app reads the clipboard after it gets the key, so the next
            // clip has to wait for it.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self?.advance() }
        }
        let work = DispatchWorkItem { [weak self] in self?.stop() }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 300, execute: work)
        app?.activate()
        Notifier.show("Ready to paste \(total) clips", "Each ⌘V pastes the next one.", duration: 3)
    }

    private func advance() {
        guard isRunning else { return }
        guard ClipboardStore.shared.isCurrent else { stop(); return }
        guard !waiting.isEmpty else {
            stop()
            Notifier.show("All \(total) clips pasted", duration: 1.5)
            return
        }
        ClipboardStore.shared.copy([waiting.removeFirst()])
        Notifier.show("\(total - waiting.count) of \(total) ready", duration: 1.2)
    }

    /// Something else was copied, so the user has moved on.
    func clipboardChanged() { if isRunning { stop() } }

    func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        timeout?.cancel(); timeout = nil
        waiting = []
    }
}
