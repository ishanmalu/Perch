import AppKit
import ScreenCaptureKit
import ApplicationServices

/// Captures live previews of other apps' windows for the thumbnail switcher.
///
/// Thumbnails need Screen Recording permission — there is no way around it, and
/// AltTab has the same requirement. Everything degrades to large app icons when
/// permission is absent, so the switcher stays usable either way.
final class WindowThumbnails: ObservableObject {
    static let shared = WindowThumbnails()

    /// Keyed by CGWindowID.
    @Published private(set) var images: [CGWindowID: NSImage] = [:]

    private var cache: [CGWindowID: (image: NSImage, at: Date)] = [:]
    private var inFlight: Set<CGWindowID> = []

    /// Screen Recording is granted. Checked without prompting.
    var isAuthorized: Bool { CGPreflightScreenCaptureAccess() }

    /// Asks macOS for Screen Recording.
    ///
    /// The system prompt only ever appears once per app identity — after that
    /// the call silently does nothing — so if permission is still missing a
    /// moment later, open the settings pane instead of leaving the user with a
    /// button that appears to do nothing.
    func requestAuthorization() {
        guard !isAuthorized else { return }
        CGRequestScreenCaptureAccess()

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, !self.isAuthorized else { return }
            Notifier.show("Add Perch to Screen Recording",
                          "Live window previews need it. Switch Perch on in the list, then reopen the switcher.",
                          duration: 7)
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                NSWorkspace.shared.open(url)
            }
        }
    }

    func image(for id: CGWindowID) -> NSImage? { images[id] }

    /// Captures the given windows, newest requests first. Cached briefly so
    /// re-opening the switcher is instant.
    func capture(_ ids: [CGWindowID]) {
        guard isAuthorized else { return }
        evictStale()

        var needed: [CGWindowID] = []
        for id in ids {
            if let hit = cache[id] {
                images[id] = hit.image
            } else if inFlight.insert(id).inserted {
                needed.append(id)
            }
        }
        guard !needed.isEmpty else { return }

        Task { @MainActor [weak self] in
            // One enumeration for the whole batch: it lists every window on
            // the system, so asking again per thumbnail is the slow part.
            // onScreenWindowsOnly would drop anything on another Space, which
            // is exactly the window you are most likely reaching for.
            let content = try? await SCShareableContent.excludingDesktopWindows(
                false, onScreenWindowsOnly: false)
            let windows = Dictionary((content?.windows ?? []).map { ($0.windowID, $0) },
                                     uniquingKeysWith: { first, _ in first })
            for id in needed {
                guard let window = windows[id] else { self?.inFlight.remove(id); continue }
                Task { @MainActor [weak self] in
                    let shot = await Self.screenshot(of: window)
                    guard let self else { return }
                    self.inFlight.remove(id)
                    guard let shot else { return }
                    self.cache[id] = (shot, Date())
                    self.images[id] = shot
                }
            }
        }
    }

    func clear() {
        images.removeAll()
        // Keep `cache` briefly — it is what makes a re-open feel instant —
        // then let go of it, or every window ever previewed stays in memory.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.cacheLife + 1) { [weak self] in
            self?.evictStale()
        }
    }

    /// How long a preview counts as current.
    private static let cacheLife: TimeInterval = 4

    private func evictStale() {
        let fresh = Date().addingTimeInterval(-Self.cacheLife)
        cache = cache.filter { $0.value.at > fresh }
    }

    private static func screenshot(of window: SCWindow) async -> NSImage? {
        do {
            let filter = SCContentFilter(desktopIndependentWindow: window)

            let config = SCStreamConfiguration()
            // Cap the long edge; a full-resolution grab of a 6K window is waste.
            let scale = min(1, 480 / max(window.frame.width, window.frame.height))
            config.width = max(1, Int(window.frame.width * scale * 2))
            config.height = max(1, Int(window.frame.height * scale * 2))
            config.showsCursor = false
            config.scalesToFit = true

            let cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter, configuration: config)
            return NSImage(cgImage: cgImage,
                           size: NSSize(width: cgImage.width / 2, height: cgImage.height / 2))
        } catch {
            return nil
        }
    }
}

extension AXWindow {
    /// The CGWindowID behind this Accessibility element.
    ///
    /// AX exposes no public way to get one. When the private lookup is missing,
    /// this matches the element against the window server's list by owning
    /// process, title, and frame.
    func windowID() -> CGWindowID? {
        if let id = AX.windowID(of: element) { return id }

        // Not .optionOnScreenOnly: that hides windows on other Spaces, which
        // would leave exactly those entries without a preview.
        guard let infoList = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }

        var candidates: [(id: CGWindowID, title: String, frame: CGRect?)] = []
        for info in infoList {
            guard (info[kCGWindowOwnerPID as String] as? pid_t) == pid,
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let number = info[kCGWindowNumber as String] as? CGWindowID
            else { continue }

            let bounds = (info[kCGWindowBounds as String] as? [String: CGFloat])
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            candidates.append((number, info[kCGWindowName as String] as? String ?? "", bounds))
        }
        return Self.bestMatch(candidates, title: title, frame: frame)
    }

    /// Pure, self-tested. Two maximised windows of one app share a frame, so a
    /// frame match alone isn't enough when a title can settle it. Titles are
    /// blank without Screen Recording, and frames can lag a moving window, so
    /// each is still a fallback on its own.
    static func bestMatch(_ candidates: [(id: CGWindowID, title: String, frame: CGRect?)],
                          title: String, frame: CGRect?) -> CGWindowID? {
        let sameFrame = candidates.filter { c in
            guard let a = c.frame, let b = frame else { return false }
            return a.isClose(to: b, within: 2)
        }
        func titled(_ list: [(id: CGWindowID, title: String, frame: CGRect?)]) -> CGWindowID? {
            title.isEmpty ? nil : list.first { $0.title == title }?.id
        }
        return titled(sameFrame) ?? sameFrame.first?.id ?? titled(candidates)
    }

    /// Closes the window through its close button, as clicking it would.
    @discardableResult
    func close() -> Bool {
        guard let button = AX.copyValue(element, kAXCloseButtonAttribute),
              CFGetTypeID(button) == AXUIElementGetTypeID() else { return false }
        return AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString) == .success
    }

    @discardableResult
    func minimize() -> Bool {
        AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString,
                                     kCFBooleanTrue) == .success
    }
}

extension CGRect {
    /// Equal give or take a few points, since apps round and clamp what they're given.
    func isClose(to other: CGRect, within tolerance: CGFloat) -> Bool {
        abs(minX - other.minX) < tolerance && abs(minY - other.minY) < tolerance
            && abs(width - other.width) < tolerance && abs(height - other.height) < tolerance
    }
}
