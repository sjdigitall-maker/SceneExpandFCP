import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Metadata stored alongside each AI-expanded background plate.
public struct ExpandedPlateRecord: Codable, Identifiable, Sendable {
    public let id: String
    public let createdAt: Date
    public let backend: OutpaintBackend
    public let prompt: String
    public let seed: UInt64
    public let canvasWidth: Int
    public let canvasHeight: Int
    /// Normalized active video rectangle inside the full canvas [0..1] in top-left UV coordinates.
    public let activeRectNorm: NormalizedRect
    /// Mean RGB of the reference frame's border strips at generation time (linear [0..1]).
    public let referenceBorderRGB: [Float]

    public struct NormalizedRect: Codable, Sendable, Equatable {
        public var minX: Float
        public var minY: Float
        public var maxX: Float
        public var maxY: Float

        public static let full = NormalizedRect(minX: 0, minY: 0, maxX: 1, maxY: 1)
    }
}

/// Manages disk & memory caching of AI-expanded plates inside the shared App Group container.
/// Final Cut Pro stores only the tiny `plateID` string in the effect parameters, keeping FCP
/// libraries lightweight and fast while persisting plates across restarts.
public final class PlateCache: @unchecked Sendable {
    public static let shared = PlateCache()

    private let lock = NSLock()
    private var memoryImageCache: [String: CGImage] = [:]
    private var memoryRecordCache: [String: ExpandedPlateRecord] = [:]

    private init() {}

    public var cacheDirectory: URL {
        let base: URL
        if let groupURL = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: SceneExpandConstants.appGroupID
        ) {
            base = groupURL
        } else {
            base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
                .appendingPathComponent("SceneExpandFCP", isDirectory: true)
        }
        let dir = base.appendingPathComponent(SceneExpandConstants.cacheFolderName, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    public func imageURL(for id: String) -> URL {
        cacheDirectory.appendingPathComponent("\(id).png")
    }

    public func metadataURL(for id: String) -> URL {
        cacheDirectory.appendingPathComponent("\(id).json")
    }

    public func save(image: CGImage, record: ExpandedPlateRecord) throws {
        let pngURL = imageURL(for: record.id)
        guard let dest = CGImageDestinationCreateWithURL(
            pngURL as CFURL,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw NSError(domain: "SceneExpand.PlateCache", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "Failed to create PNG image destination."
            ])
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "SceneExpand.PlateCache", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "Failed to write expanded plate PNG."
            ])
        }

        let metaData = try JSONEncoder().encode(record)
        try metaData.write(to: metadataURL(for: record.id), options: .atomic)

        lock.lock()
        memoryImageCache[record.id] = image
        memoryRecordCache[record.id] = record
        lock.unlock()
    }

    public func loadImage(for id: String) -> CGImage? {
        guard !id.isEmpty else { return nil }
        lock.lock()
        if let cached = memoryImageCache[id] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let url = imageURL(for: id)
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
            return nil
        }

        lock.lock()
        memoryImageCache[id] = cgImage
        lock.unlock()
        return cgImage
    }

    public func loadRecord(for id: String) -> ExpandedPlateRecord? {
        guard !id.isEmpty else { return nil }
        lock.lock()
        if let cached = memoryRecordCache[id] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        guard let data = try? Data(contentsOf: metadataURL(for: id)),
              let record = try? JSONDecoder().decode(ExpandedPlateRecord.self, from: data) else {
            return nil
        }

        lock.lock()
        memoryRecordCache[id] = record
        lock.unlock()
        return record
    }

    public func listRecords() -> [ExpandedPlateRecord] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ) else { return [] }

        return files
            .filter { $0.pathExtension == "json" }
            .compactMap { url in
                guard let data = try? Data(contentsOf: url) else { return nil }
                return try? JSONDecoder().decode(ExpandedPlateRecord.self, from: data)
            }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func delete(id: String) {
        try? FileManager.default.removeItem(at: imageURL(for: id))
        try? FileManager.default.removeItem(at: metadataURL(for: id))
        lock.lock()
        memoryImageCache.removeValue(forKey: id)
        memoryRecordCache.removeValue(forKey: id)
        lock.unlock()
    }

    public func clearAll() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: nil
        ) else { return }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
        lock.lock()
        memoryImageCache.removeAll()
        memoryRecordCache.removeAll()
        lock.unlock()
    }

    public func totalDiskUsageBytes() -> UInt64 {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else { return 0 }
        return files.reduce(0) { sum, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return sum + UInt64(size)
        }
    }
}
