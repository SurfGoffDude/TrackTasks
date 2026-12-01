import AppKit
import ImageIO
import TrackTasksCore
import UniformTypeIdentifiers

/// Copies of attached files: `chats/<folder-key>/files/<id>/`. Shared by the chats of the folder, because a branch
/// keeps the messages of its source. Works with the disk: off the main thread.
enum ChatAttachments {
    enum Source: Sendable {
        case file(URL)
        /// From the pasteboard.
        case image(Data)

        var name: String {
            switch self {
            case .file(let u): u.lastPathComponent
            case .image: "Картинка"
            }
        }
    }

    struct Refusal: Error, LocalizedError {
        var errorDescription: String?
        init(_ s: String) { errorDescription = s }
    }

    private static let sentName = ".tracktasks-image"
    private static let maxSide = 2000
    /// More isn't decoded: such a picture goes as a file.
    private static let maxPixels = 100_000_000

    static func dir(for cwd: URL, in root: URL) -> URL {
        ChatHistory.dir(for: cwd, in: root).appendingPathComponent("files", isDirectory: true)
    }

    static func url(_ a: ChatAttachment, cwd: URL, in root: URL) -> URL {
        folder(a.id, cwd, root).appendingPathComponent(a.name)
    }

    static func imageURL(_ a: ChatAttachment, cwd: URL, in root: URL) -> URL? {
        a.image.map { folder(a.id, cwd, root).appendingPathComponent($0) }
    }

    private static func folder(_ id: UUID, _ cwd: URL, _ root: URL) -> URL {
        dir(for: cwd, in: root).appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: Adding

    static func add(_ source: Source, cwd: URL, in root: URL) throws -> ChatAttachment {
        var a = ChatAttachment(name: ChatAttachment.safeName(source.name))
        let d = folder(a.id, cwd, root), fm = FileManager.default
        do {
            switch source {
            case .file(let given):
                let file = given.resolvingSymlinksInPath()
                try check(file, a.name)
                try makeDir(d)
                let copy = d.appendingPathComponent(a.name)
                do { try fm.copyItem(at: file, to: copy) } catch { throw Refusal("«\(a.name)» не читается.") }
                // The copy must be deletable, whatever the original was.
                try? fm.setAttributes([.immutable: false], ofItemAtPath: copy.path)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            case .image(let data):
                guard let png = ChatAttachment.mediaType(data) == "image/png" ? data : encode(data, .png, side: nil) else {
                    throw Refusal("Картинка из буфера не читается.")
                }
                guard png.count <= ChatAttachment.maxBytes else { throw tooBig(a.name) }
                a.name += ".png"
                try makeDir(d)
                try png.write(to: d.appendingPathComponent(a.name))
            }
            a.image = try prepare(d, a.name)
            return a
        } catch {
            try? fm.removeItem(at: d)
            throw error as? Refusal ?? Refusal("Не удалось сохранить «\(a.name)»: \(error.localizedDescription)")
        }
    }

    private static func makeDir(_ d: URL) throws {
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
    }

    private static func check(_ file: URL, _ name: String) throws {
        guard let v = try? file.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey]) else {
            throw Refusal("«\(name)» не читается.")
        }
        if v.isDirectory == true { throw Refusal("«\(name)» — папка: прикрепить можно только файлы.") }
        guard v.isRegularFile == true, FileManager.default.isReadableFile(atPath: file.path) else {
            throw Refusal("«\(name)» не читается.")
        }
        if (v.fileSize ?? 0) > ChatAttachment.maxBytes { throw tooBig(name) }
    }

    private static func tooBig(_ name: String) -> Refusal {
        Refusal("«\(name)» слишком большой: предел — \(ChatAttachment.maxBytes >> 20) МБ.")
    }

    /// Name of the file to send as an image: the copy itself, or a reduced or converted one. nil: not a picture.
    private static func prepare(_ d: URL, _ name: String) throws -> String? {
        let file = d.appendingPathComponent(name)
        // PDF and SVG are pictures too for the system, but not for Claude.
        guard let s = CGImageSourceCreateWithURL(file as CFURL, nil), CGImageSourceGetCount(s) > 0,
              let type = CGImageSourceGetType(s).flatMap({ UTType($0 as String) }), type.conforms(to: .image),
              !type.conforms(to: .svg),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= maxPixels / h, let data = try? Data(contentsOf: file) else { return nil }
        // A damaged picture would fail the whole request.
        guard CGImageSourceCreateImageAtIndex(s, 0, nil) != nil, CGImageSourceGetStatusAtIndex(s, 0) == .statusComplete else { return nil }
        if ChatAttachment.mediaType(data) != nil, data.count <= ChatAttachment.maxImageBytes, max(w, h) <= maxSide { return name }
        // PNG keeps text sharp and the transparency, JPEG is for what doesn't fit.
        for (t, side) in [(UTType.png, maxSide), (.jpeg, maxSide), (.jpeg, 1000)] {
            guard let out = encode(data, t, side: side) else { return nil }
            if out.count <= ChatAttachment.maxImageBytes {
                try out.write(to: d.appendingPathComponent(sentName))
                return sentName
            }
        }
        return nil
    }

    /// `side`: the longer one is reduced to it.
    private static func encode(_ data: Data, _ type: UTType, side: Int?) -> Data? {
        guard let s = CGImageSourceCreateWithData(data as CFData, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(s, 0, nil) as? [CFString: Any],
              let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= maxPixels / h,
              let image = CGImageSourceCreateThumbnailAtIndex(s, 0, options(min(side ?? .max, max(w, h)))) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    private static func options(_ side: Int) -> CFDictionary {
        [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
         kCGImageSourceThumbnailMaxPixelSize: side] as CFDictionary
    }

    static func thumbnail(_ file: URL, side: Int) -> CGImage? {
        CGImageSourceCreateWithURL(file as CFURL, nil).flatMap { CGImageSourceCreateThumbnailAtIndex($0, 0, options(side)) }
    }

    // MARK: Removing

    static func remove(_ ids: Set<UUID>, cwd: URL, in root: URL) {
        for id in ids { try? FileManager.default.removeItem(at: folder(id, cwd, root)) }
    }

    /// Copies no saved chat refers to: files of a message never sent before the app quit. The recent ones may still
    /// be in a field.
    static func sweep(cwd: URL, in root: URL, olderThan age: TimeInterval = 24 * 3600) {
        struct Chat: Decodable {
            struct Message: Decodable { var attachments: [ChatAttachment]? }
            var messages: [Message]
        }
        let fm = FileManager.default, files = dir(for: cwd, in: root)
        guard let dirs = try? fm.contentsOfDirectory(at: files, includingPropertiesForKeys: [.creationDateKey]), !dirs.isEmpty,
              let chats = try? fm.contentsOfDirectory(at: ChatHistory.dir(for: cwd, in: root), includingPropertiesForKeys: nil) else { return }
        var used: Set<UUID> = []
        for f in chats where f.pathExtension == "json" {
            // An unreadable chat may refer to anything.
            guard let d = try? Data(contentsOf: f), let c = try? JSONDecoder().decode(Chat.self, from: d) else { return }
            used.formUnion(c.messages.flatMap { $0.attachments ?? [] }.map(\.id))
        }
        for d in dirs {
            guard let id = UUID(uuidString: d.lastPathComponent), !used.contains(id),
                  let made = try? d.resourceValues(forKeys: [.creationDateKey]).creationDate, -made.timeIntervalSinceNow > age else { continue }
            try? fm.removeItem(at: d)
        }
    }

    // MARK: Pasteboard

    /// `text`: the pasteboard's text goes before its picture (an ordinary paste).
    static func sources(_ pb: NSPasteboard, text: Bool) -> [Source] {
        let files = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !files.isEmpty { return files.map { .file($0) } }
        if text, pb.availableType(from: [.string]) != nil { return [] }
        return (pb.data(forType: .png) ?? pb.data(forType: .tiff)).map { [.image($0)] } ?? []
    }
}
