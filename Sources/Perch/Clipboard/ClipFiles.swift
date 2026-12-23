import AppKit
import CryptoKit
import ImageIO

/// Everything the clipboard history keeps on disk. All of it is owner-only and
/// all of it is touched from one serial queue, so a big image or a long
/// history never holds up the interface.
final class ClipFiles {
    let dir: URL
    let queue = DispatchQueue(label: "perch.clipboard.files", qos: .utility)
    private let fm = FileManager.default

    private var storeURL: URL { dir.appendingPathComponent("clipboard.json") }
    private var imagesDir: URL { dir.appendingPathComponent("images", isDirectory: true) }
    private var richDir: URL { dir.appendingPathComponent("rich", isDirectory: true) }

    init(dir: URL) {
        self.dir = dir
        for d in [dir, imagesDir, richDir] {
            try? fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: d.path)
        }
        // Images written before permissions were enforced may still be 0644.
        for d in [imagesDir, richDir] {
            for file in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] {
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: d.appendingPathComponent(file).path)
            }
        }
    }

    // MARK: - History file

    /// Skips an entry it cannot read instead of failing the whole array.
    private struct Lossy: Decodable {
        let item: ClipItem?
        init(from decoder: Decoder) throws { item = try? ClipItem(from: decoder) }
    }

    /// Pure, self-tested. Nil only when the data is not a list at all.
    static func decode(_ data: Data) -> (items: [ClipItem], skipped: Int)? {
        guard let raw = try? JSONDecoder().decode([Lossy].self, from: data) else { return nil }
        let items = raw.compactMap(\.item)
            // Drop image entries whose file name this store would never write.
            .filter { $0.kind != .image || $0.imageFile.map { isValidName($0, "png") } == true }
        return (items, raw.count - items.count)
    }

    func load() -> [ClipItem] {
        guard let data = try? Data(contentsOf: storeURL) else { return [] }
        let decoded = Self.decode(data)
        if decoded == nil || decoded!.skipped > 0 {
            // The next save replaces the file. Keep what could not be read, so
            // a downgrade or a damaged write never costs the whole history.
            let backup = dir.appendingPathComponent("clipboard-unreadable.json")
            try? fm.removeItem(at: backup)
            try? fm.copyItem(at: storeURL, to: backup)
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
        }
        let items = decoded?.items ?? []
        if decoded?.skipped == 0 { sweep(keeping: items) }
        return items
    }

    func write(_ items: [ClipItem]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        writePrivately(data, to: storeURL)
    }

    /// Removes files no entry points at, left by a crash between two writes.
    private func sweep(keeping items: [ClipItem]) {
        let used = Set(items.compactMap(\.imageFile) + items.compactMap(\.richFile))
        for (d, ext) in [(imagesDir, "png"), (richDir, "plist")] {
            for f in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where Self.isValidName(f, ext) && !used.contains(f) {
                unlinkFile(d.appendingPathComponent(f))
            }
        }
    }

    // MARK: - Payloads

    /// Only names this store writes itself (a hash and its extension) are used,
    /// so a tampered history file can't point a read or a delete elsewhere.
    static func isValidName(_ name: String, _ ext: String) -> Bool {
        guard name.hasSuffix("." + ext) else { return false }
        let hex = name.dropLast(ext.count + 1)
        return hex.count == 24 && hex.allSatisfy { $0.isASCII && $0.isHexDigit && !$0.isUppercase }
    }

    func imageURL(_ item: ClipItem) -> URL? {
        guard let f = item.imageFile, Self.isValidName(f, "png") else { return nil }
        return imagesDir.appendingPathComponent(f)
    }

    /// Saves a copied image as PNG and describes it. A PNG is stored as it
    /// came; anything else is converted.
    func storeImage(_ data: Data, isPNG: Bool) -> ClipItem? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int
        else { return nil }
        let hash = Self.digest(data)
        let url = imagesDir.appendingPathComponent("\(hash).png")
        if !fm.fileExists(atPath: url.path) {
            let png = isPNG ? data : NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:])
            guard let png, writePrivately(png, to: url) else { return nil }
        }
        return ClipItem(kind: .image, text: "Image", imageFile: "\(hash).png", date: Date(), hash: hash,
                        pixelWidth: w, pixelHeight: h)
    }

    func storeRich(_ formats: [String: Data], hash: String) -> String? {
        guard !formats.isEmpty,
              let data = try? PropertyListSerialization.data(fromPropertyList: formats, format: .binary, options: 0)
        else { return nil }
        let name = "\(hash).plist"
        return writePrivately(data, to: richDir.appendingPathComponent(name)) ? name : nil
    }

    func rich(_ item: ClipItem) -> [String: Data] {
        guard let f = item.richFile, Self.isValidName(f, "plist"),
              let data = try? Data(contentsOf: richDir.appendingPathComponent(f)),
              let formats = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Data]
        else { return [:] }
        return formats.filter { ClipCapture.richTypes.contains($0.key) }
    }

    func removePayloads(of items: [ClipItem], unlessUsedBy kept: [ClipItem]) {
        let used = Set(kept.compactMap(\.imageFile) + kept.compactMap(\.richFile))
        for item in items {
            if let url = imageURL(item), !used.contains(url.lastPathComponent) { unlinkFile(url) }
            if let f = item.richFile, Self.isValidName(f, "plist"), !used.contains(f) {
                unlinkFile(richDir.appendingPathComponent(f))
            }
        }
    }

    /// One regular file, never a directory tree or through a link.
    private func unlinkFile(_ url: URL) {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return }
        unlink(url.path)
    }

    @discardableResult
    private func writePrivately(_ data: Data, to url: URL) -> Bool {
        do { try data.write(to: url, options: .atomic) } catch {
            NSLog("Perch: clipboard history could not be written: \(error.localizedDescription)")
            return false
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return true
    }

    static func digest(_ s: String) -> String { digest(Data(s.utf8)) }
    static func digest(_ d: Data) -> String {
        SHA256.hash(data: d).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Thumbnails

    private let thumbs: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.totalCostLimit = 48 << 20
        return c
    }()

    func cachedThumbnail(_ item: ClipItem, side: Int) -> NSImage? {
        item.imageFile.flatMap { thumbs.object(forKey: "\($0)@\(side)" as NSString) }
    }

    /// Decodes at the size it will be drawn, off the main thread.
    func thumbnail(_ item: ClipItem, side: Int) async -> NSImage? {
        if let hit = cachedThumbnail(item, side: side) { return hit }
        guard let url = imageURL(item) else { return nil }
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { [thumbs] in
                let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                               kCGImageSourceCreateThumbnailWithTransform: true,
                               kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
                guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, options)
                else { done.resume(returning: nil); return }
                let image = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
                thumbs.setObject(image, forKey: "\(url.lastPathComponent)@\(side)" as NSString,
                                 cost: cg.bytesPerRow * cg.height)
                done.resume(returning: image)
            }
        }
    }
}
