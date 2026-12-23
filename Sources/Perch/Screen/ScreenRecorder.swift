import AppKit
import AVFoundation
import ScreenCaptureKit
import ImageIO
import UniformTypeIdentifiers

/// Records a region of the screen to an MP4, or a GIF for pasting into
/// chats and pull requests.
///
/// Started from the screenshot overlay (R, then drag). While it runs, the
/// menu bar icon turns into a red dot with the elapsed time; clicking it, or
/// the screenshot shortcut, stops it. GIFs are made from the MP4 afterwards
/// at 12 fps and at most 960 pt wide, which keeps them small enough to share.
@MainActor
final class ScreenRecorder: NSObject, ObservableObject, SCStreamOutput, SCStreamDelegate {
    static let shared = ScreenRecorder()

    enum Format: String, CaseIterable, Identifiable { case mp4, gif; var id: String { rawValue } }

    @Published private(set) var isRecording = false
    @Published private(set) var startedAt: Date?
    /// Stopped, but the file is still being written or turned into a GIF.
    @Published private(set) var isFinishing = false

    /// Quitting now would lose a recording. `stop(completion:)` calls back
    /// once it's safe, whichever of the two it is.
    var isBusy: Bool { isRecording || isFinishing }

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var sessionStarted = false
    private var isStarting = false
    private var lastFrame: CMSampleBuffer?
    private var whenFinished: [() -> Void] = []
    private var outputURL: URL?
    private var format: Format = .mp4
    private var frameBox: RegionFrame?

    var elapsedLabel: String? {
        guard isRecording, let startedAt else { return nil }
        let s = Int(Date().timeIntervalSince(startedAt))
        return String(format: "%d:%02d", s / 60, s % 60)
    }

    /// `rect` in global top-left coordinates, as the overlay reports it.
    func start(rect: CGRect, format: Format) {
        guard !isRecording, !isStarting else { return }
        guard !isFinishing else {
            Notifier.show("Still saving the last recording", "Try again in a moment.", duration: 2)
            return
        }
        self.format = format
        isStarting = true
        Task { await begin(rect); isStarting = false }
    }

    /// `completion` runs once the file is written, GIF conversion included —
    /// quitting waits on it, or the MP4 is left without its index and won't
    /// play. Also fine to call while an earlier stop is still finishing.
    func stop(completion: (() -> Void)? = nil) {
        guard isBusy else { completion?(); return }
        if let completion { whenFinished.append(completion) }
        if isRecording { wrapUp() }
    }

    private func wrapUp() {
        isRecording = false
        isFinishing = true
        frameBox?.close(); frameBox = nil
        let stream = self.stream
        self.stream = nil
        endOnLastFrame()
        Task {
            try? await stream?.stopCapture()
            await finish()
            isFinishing = false
            let waiting = whenFinished
            whenFinished = []
            waiting.forEach { $0() }
        }
    }

    /// The stream only sends a frame when something changes, so a recording
    /// that ends on a still screen would be cut short at the last change.
    /// Repeating that frame at the current time keeps the full length.
    private func endOnLastFrame() {
        defer { lastFrame = nil }
        guard let last = lastFrame, let writer, let input, writer.status == .writing else { return }
        var end = last.presentationTimeStamp
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        if now > end, input.isReadyForMoreMediaData,
           let copy = try? CMSampleBuffer(copying: last, withNewTiming: [
               CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: now, decodeTimeStamp: .invalid)]),
           input.append(copy) {
            end = now
        }
        // Frames still in the queue belong after this point; ignore them.
        self.input = nil
        guard writer.status == .writing else { return }
        writer.endSession(atSourceTime: end)
        input.markAsFinished()
    }

    /// Capture can end without us: the display is unplugged, the Mac sleeps,
    /// or permission is revoked. Save what was recorded instead of leaving the
    /// red dot counting forever over a file that never gets written.
    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            guard self.isRecording, stream === self.stream else { return }
            Notifier.show("Recording stopped", error.localizedDescription, duration: 3)
            self.stream = nil   // already stopped
            self.wrapUp()
        }
    }

    private func begin(_ rect: CGRect) async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let primaryH = NSScreen.screens.first?.frame.height ?? 0
            guard let display = Screenshot.display(for: rect, in: content),
                  let screen = NSScreen.screens.first(where: { $0.displayID == display.displayID }) else { return }
            let scale = screen.backingScaleFactor
            let local = rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
                .intersection(CGRect(origin: .zero, size: display.frame.size))
            guard local.width >= 8, local.height >= 8 else {
                Notifier.show("That region is too small to record", duration: 2)
                return
            }

            // Show the region being recorded, in AppKit coordinates. Both this
            // and the message go up before the filter is made, so it can leave
            // them out of the video.
            frameBox = RegionFrame(rect: NSRect(x: rect.minX, y: primaryH - rect.maxY,
                                                width: rect.width, height: rect.height))
            Notifier.show("Recording", "Click the red dot in the menu bar to stop.", duration: 2)
            try await Task.sleep(nanoseconds: 60_000_000)
            let now = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let filter = SCContentFilter(display: display, excludingWindows: Screenshot.chrome(in: now))
            let cfg = SCStreamConfiguration()
            cfg.sourceRect = local
            // Even dimensions: H.264 refuses odd ones.
            cfg.width = Int(local.width * scale) & ~1
            cfg.height = Int(local.height * scale) & ~1
            cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30)
            cfg.showsCursor = true
            cfg.queueDepth = 6

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("perch-recording-\(UUID().uuidString).mp4")
            let w = try AVAssetWriter(outputURL: url, fileType: .mp4)
            let hevc = Self.needsHEVC(width: cfg.width, height: cfg.height)
            let i = AVAssetWriterInput(mediaType: .video, outputSettings: [
                AVVideoCodecKey: hevc ? AVVideoCodecType.hevc : .h264,
                AVVideoWidthKey: cfg.width, AVVideoHeightKey: cfg.height,
                AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: cfg.width * cfg.height * (hevc ? 3 : 6)],
            ])
            i.expectsMediaDataInRealTime = true
            w.add(i)
            guard w.startWriting() else { throw w.error ?? CocoaError(.fileWriteUnknown) }

            let s = SCStream(filter: filter, configuration: cfg, delegate: self)
            try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: .main)
            writer = w; input = i; outputURL = url; sessionStarted = false; lastFrame = nil
            stream = s
            try await s.startCapture()
            isRecording = true
            startedAt = Date()
        } catch {
            frameBox?.close(); frameBox = nil
            writer?.cancelWriting(); writer = nil; input = nil; stream = nil; lastFrame = nil
            Notifier.needsPermission("Couldn't start recording",
                                     "Perch needs Screen Recording access in System Settings.",
                                     pane: "Privacy_ScreenCapture")
        }
    }

    nonisolated func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sb.isValid else { return }
        // Only complete frames carry pixels; idle/blank ones are skipped.
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let raw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: raw) == .complete else { return }
        MainActor.assumeIsolated {
            guard let writer, let input else { return }
            if !sessionStarted {
                writer.startSession(atSourceTime: sb.presentationTimeStamp)
                sessionStarted = true
            }
            guard input.isReadyForMoreMediaData else { return }
            if input.append(sb) {
                lastFrame = sb
            } else if isRecording {
                // Full disk, or a size the encoder won't take. Say so now, not
                // after someone has recorded for ten more minutes.
                wrapUp()
            }
        }
    }

    /// Pure, self-tested. The H.264 encoder stops at 4096 × 2304, which a
    /// full-screen region on a 5K or 6K display goes past.
    nonisolated static func needsHEVC(width: Int, height: Int) -> Bool { width > 4096 || height > 2304 }

    private func finish() async {
        guard let writer, let url = outputURL else { return }
        // A writer that has already failed throws an exception if told to finish.
        if writer.status == .writing {
            input?.markAsFinished()
            if sessionStarted { await writer.finishWriting() } else { writer.cancelWriting() }
        }
        self.writer = nil; self.input = nil; startedAt = nil
        guard writer.status == .completed, sessionStarted else {
            Notifier.show("Recording failed", writer.error?.localizedDescription ?? "No frames were captured.")
            return
        }
        let folder = Screenshot.saveFolder()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = folder.appendingPathComponent("Perch Recording \(f.string(from: Date()))")

        if format == .gif {
            Notifier.show("Making the GIF…", nil, duration: 2)
            let gifURL = base.appendingPathExtension("gif")
            if await Self.makeGIF(from: url, to: gifURL) {
                try? FileManager.default.removeItem(at: url)
                reveal(gifURL)
            } else {
                // The video is the only copy, so it's kept in place of the GIF.
                try? FileManager.default.removeItem(at: gifURL)
                saveVideo(url, to: base, title: "GIF conversion failed, saved the video instead")
            }
        } else {
            saveVideo(url, to: base, title: "Recording saved")
        }
    }

    private func saveVideo(_ url: URL, to base: URL, title: String) {
        let dest = base.appendingPathExtension("mp4")
        do {
            try FileManager.default.moveItem(at: url, to: dest)
            reveal(dest, title: title)
        } catch {
            // Still in the temporary folder; show it rather than lose it.
            NSWorkspace.shared.activateFileViewerSelecting([url])
            Notifier.show("Couldn't save to \(base.deletingLastPathComponent().lastPathComponent)",
                          "\(error.localizedDescription) The recording is selected in Finder; move it somewhere safe.",
                          duration: 8)
        }
    }

    private func reveal(_ url: URL, title: String = "Recording saved") {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([url as NSURL])
        NSWorkspace.shared.activateFileViewerSelecting([url])
        Notifier.show(title, "Copied to the clipboard, ready to paste.", duration: 3)
    }

    /// Samples the video at 12 fps, scaled to ≤ 960 px wide, into a looping GIF.
    /// Off the main actor: encoding takes seconds and would freeze the app.
    nonisolated static func makeGIF(from video: URL, to out: URL, fps: Double = 12, maxWidth: CGFloat = 960) async -> Bool {
        let asset = AVURLAsset(url: video)
        guard let duration = try? await asset.load(.duration), duration.seconds > 0 else { return false }
        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: maxWidth, height: maxWidth * 4)
        gen.requestedTimeToleranceBefore = .zero
        gen.requestedTimeToleranceAfter = CMTime(value: 1, timescale: 60)

        let count = max(1, Int(duration.seconds * fps))
        guard let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.gif.identifier as CFString, count, nil)
        else { return false }
        CGImageDestinationSetProperties(dest, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        let frameProps = [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 1 / fps]] as CFDictionary
        for n in 0..<count {
            let t = CMTime(seconds: Double(n) / fps, preferredTimescale: 600)
            if let img = try? await gen.image(at: t).image {
                CGImageDestinationAddImage(dest, img, frameProps)
            }
        }
        return CGImageDestinationFinalize(dest)
    }
}

/// A thin red outline around the region being recorded, outside it so it
/// never ends up in the video.
@MainActor
private final class RegionFrame {
    private let window: NSWindow

    init(rect: NSRect) {
        let pad: CGFloat = 3
        window = NSWindow(contentRect: rect.insetBy(dx: -pad, dy: -pad), styleMask: .borderless,
                          backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .statusBar
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.sharingType = .none
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let v = NSView()
        v.wantsLayer = true
        v.layer?.borderColor = NSColor.systemRed.withAlphaComponent(0.85).cgColor
        v.layer?.borderWidth = 2
        v.layer?.cornerRadius = 4
        window.contentView = v
        window.orderFrontRegardless()
    }

    func close() { window.orderOut(nil) }
}
