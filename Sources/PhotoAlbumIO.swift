import AVFoundation
import CryptoKit
import Foundation
import Photos
import os.log
import UIKit
import UniformTypeIdentifiers

/// Temporary originals are confined to one import/export, with device-unlock file protection.
final class PhotoAlbumStaging {
    let directory: URL
    private let manager = FileManager.default
    private static let preparation = NSLock()
    private static var preparedRoots = Set<String>()

    static func recoverAbandoned(in storageRoot: URL) throws {
        preparation.lock()
        defer { preparation.unlock() }
        let manager = FileManager.default
        let root = storageRoot.appendingPathComponent("AlbumStaging", isDirectory: true)
        let parent = try root.deletingLastPathComponent().resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard parent.isDirectory == true, parent.isSymbolicLink == false else { throw MediaError193.unavailable }
        if !manager.fileExists(atPath: root.path) {
            try manager.createDirectory(at: root, withIntermediateDirectories: false,
                                        attributes: [.protectionKey: FileProtectionType.complete])
        }
        let info = try root.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw MediaError193.unavailable }
        if !Self.preparedRoots.contains(root.path) {
            var excluded = root, properties = URLResourceValues()
            properties.isExcludedFromBackup = true
            try excluded.setResourceValues(properties)
            // Only random per-transfer directories under AlbumStaging are abandoned at app startup.
            let owned = try manager.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            for url in owned {
                guard let uuid = UUID(uuidString: url.lastPathComponent),
                      uuid.uuidString.lowercased() == url.lastPathComponent,
                      let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      values.isDirectory == true, values.isSymbolicLink == false else { continue }
                try? manager.removeItem(at: url)
            }
            Self.preparedRoots.insert(root.path)
        }
    }

    init(storage: SecureStorage) throws {
        try Self.recoverAbandoned(in: storage.root)
        directory = storage.root.appendingPathComponent("AlbumStaging", isDirectory: true)
            .appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        try manager.createDirectory(at: directory, withIntermediateDirectories: false,
                                    attributes: [.protectionKey: FileProtectionType.complete])
    }

    func requireSpace(_ bytes: Int64) throws {
        let attributes = try manager.attributesOfFileSystem(forPath: directory.path)
        guard let amount = attributes[.systemFreeSize] as? NSNumber,
              bytes <= amount.int64Value - 128 * 1024 * 1024 else { throw MediaError193.tooLarge }
    }

    func write(_ resource: PhotoSyncLibrary.Resource) throws -> (URL, FileHandle) {
        let ext = UTType(resource.uti)?.preferredFilenameExtension ?? (resource.filename as NSString).pathExtension
        let name = UUID().uuidString.lowercased()
        let safe = !ext.isEmpty && ext.utf8.count <= 12 && ext.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
        }
        let url = directory.appendingPathComponent(safe ? name + "." + ext : name)
        guard manager.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete])
              else { throw MediaError193.unavailable }
        return (url, try FileHandle(forWritingTo: url))
    }

    func cleanup() { try? manager.removeItem(at: directory) }
    deinit { cleanup() }
}

final class PhotoAlbumSource: MobileAlbumTransfer.Source {
    fileprivate struct Row {
        let asset: PHAsset
        let manifest: MobileAlbumManifest
        let original: PhotoSyncLibrary.Item?
        var reclaimed = false
        var needsHistoryReview = false
    }
    private let library: PhotoSyncLibrary
    private let storage: SecureStorage
    private let lease: Int
    private let allowICloud: Bool
    fileprivate let rows: [Row]
    private let eligible: [Row]
    private var outgoing: [Row]
    private var blocked = Set<String>()
    private let byID: [String: Row]
    private var cursor = 0
    private var export: (id: String, zone: PhotoAlbumStaging, urls: [URL])?
    private(set) var confirmed = Set<String>()
    private(set) var unavailable: Int
    var count: Int { outgoing.count }

    func previewLocalIdentifier(_ id: String) -> String? { byID[id]?.asset.localIdentifier }

    private final class ThumbnailReply {
        private let lock = NSLock()
        private var result: CheckedContinuation<Data?, Never>?

        init(_ result: CheckedContinuation<Data?, Never>) { self.result = result }

        @discardableResult
        func finish(_ value: Data?) -> Bool {
            lock.lock()
            let current = result
            result = nil
            lock.unlock()
            current?.resume(returning: value)
            return current != nil
        }
    }

    func previewThumbnail(_ id: String) async -> Data? {
        guard let asset = byID[id]?.asset,
              (try? storage.validateResourceLease193(lease)) != nil else { return nil }
        let jpeg: Data? = await withCheckedContinuation { result in
            let options = PHImageRequestOptions()
            options.deliveryMode = .fastFormat
            options.resizeMode = .exact
            options.isNetworkAccessAllowed = false
            let reply = ThumbnailReply(result)
            let manager = PHImageManager.default()
            let request = manager.requestImage(for: asset, targetSize: CGSize(width: 128, height: 128),
                                               contentMode: .aspectFill, options: options) { image, _ in
                reply.finish(image?.jpegData(compressionQuality: 0.44))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(450)) {
                if reply.finish(nil) { manager.cancelImageRequest(request) }
            }
        }
        guard (try? storage.validateResourceLease193(lease)) != nil else { return nil }
        return jpeg
    }

    func applyDeletionFilter(_ markers: Set<String>) {
        guard markers != blocked else { return }
        blocked = markers
        outgoing = eligible.filter { !markers.contains($0.manifest.deletionFingerprint) }
        rewindForReconnect()
    }

    func deletionCandidates(_ markers: Set<String>) -> [MobileAlbumTransfer.PreviewItem] {
        let matches = rows.filter { markers.contains($0.manifest.deletionFingerprint) }
        return Dictionary(grouping: matches, by: { $0.manifest.deletionFingerprint }).values.compactMap { group in
            guard group.count == 1, let row = group.first else { return nil }
            return .init(manifest: row.manifest, category: .delete, localIdentifier: row.asset.localIdentifier)
        }.sorted { $0.manifest.id < $1.manifest.id }
    }

    func deleteReviewed(_ candidates: [MobileAlbumTransfer.PreviewItem]) async throws -> Int {
        var checked: [PHAsset] = []
        let byIdentifier = Dictionary(uniqueKeysWithValues: rows.map { ($0.asset.localIdentifier, $0) })
        for candidate in candidates {
            try Task.checkCancellation()
            guard let identifier = candidate.localIdentifier,
                  let row = byIdentifier[identifier], row.manifest.id == candidate.manifest.id,
                  let current = try library.select([identifier], lease: lease).visible.first,
                  NativeAssetRevision.same(row.asset, current) else { continue }
            let currentManifest: MobileAlbumManifest?
            if row.manifest.layout == .motion {
                currentManifest = try XiaomiOriginalArchive(storage: storage, lease: lease).original(for: current)
            } else if let currentProof = try? await library.read(current, lease: lease, allowICloud: allowICloud,
                                                                   cameraOriginalForAndroid: true) {
                currentManifest = try MobileAlbumManifest(id: row.manifest.id, item: currentProof)
            } else {
                currentManifest = nil
            }
            if currentManifest?.deletionFingerprint == candidate.manifest.deletionFingerprint { checked.append(current) }
        }
        return try await library.deleteSystemOriginals(checked, lease: lease).count
    }


    var historyReviewItems: [MobileAlbumTransfer.PreviewItem] {
        rows.compactMap { row in
            guard row.reclaimed || row.needsHistoryReview else { return nil }
            let reason = row.reclaimed ? "本机已释放原始实况归档。" : "找到历史导入记录，需要核对原件对应关系。"
            return .init(manifest: row.manifest, category: .review, localIdentifier: row.asset.localIdentifier, reason: reason)
        }
    }

    func addHistory(to totals: inout MobileAlbumTransfer.PreviewTotals,
                    matching remote: MobileAlbumTransfer.PreviewTotals) -> [String: Set<String>] {
        let peerOriginals = Set(remote.details.map { $0.manifest.transferKey })
        var verified: [String: Set<String>] = [:]
        for item in historyReviewItems {
            guard let identifier = item.localIdentifier, peerOriginals.contains(item.manifest.transferKey),
                  !blocked.contains(item.manifest.deletionFingerprint) else {
                totals.details.append(item)
                continue
            }
            totals.deferred -= 1
            totals.duplicates += 1
            totals.details.append(.init(manifest: item.manifest, category: .matched,
                                       localIdentifier: identifier, reason: "对方当前原件与已验证的历史记录一致。"))
            verified[identifier, default: []].insert(item.manifest.deletionFingerprint)
        }
        return verified
    }

    var reclaimedCount: Int { rows.lazy.filter(\.reclaimed).count }
    var historyReviewCount: Int { rows.count - eligible.count - reclaimedCount }
    var originalBytes: Int64? { outgoing.reduce(0) { $0 + $1.manifest.byteCount } }

    private init(storage: SecureStorage, library: PhotoSyncLibrary, lease: Int, allowICloud: Bool, rows: [Row], unavailable: Int) {
        self.storage = storage
        self.library = library
        self.lease = lease
        self.allowICloud = allowICloud
        self.rows = rows
        let available = rows.filter { !$0.reclaimed && !$0.needsHistoryReview }
        self.eligible = available
        self.outgoing = available
        self.byID = Dictionary(available.map { ($0.manifest.id, $0) }, uniquingKeysWith: { first, _ in first })
        self.unavailable = unavailable + rows.count - available.count
    }

    static func wireIdentifier(namespace: String, localIdentifier: String) -> String {
        String(AppleSyncTransport.hash("album-original|\(namespace)|\(localIdentifier)").prefix(32))
    }

    private static let preparationDiagnosticKey = "album-original-read-diagnostic"
    static var preparationDiagnostic: String? { UserDefaults.standard.string(forKey: preparationDiagnosticKey) }

    static func prepare(storage: SecureStorage, selected: PhotoSyncLibrary.Selection, namespace: String,
                        allowICloud: Bool, lease: Int, reusing prior: PhotoAlbumSource? = nil, gentle: Bool = false,
                        progress: (Int, Int) -> Void) async throws -> PhotoAlbumSource {
        let library = PhotoSyncLibrary(storage: storage)
        let archive = XiaomiOriginalArchive(storage: storage, lease: lease)
        var unavailable = selected.unavailable.count
        var identifiers = Set<String>()
        let assets = selected.visible.filter { identifiers.insert($0.localIdentifier).inserted }
        let previous = Dictionary((prior?.rows ?? []).map { ($0.asset.localIdentifier, $0) }, uniquingKeysWith: { first, _ in first })
        let needsImportHistory = assets.contains { $0.mediaSubtypes.contains(.photoLive) && previous[$0.localIdentifier] == nil }
        let historyIndex = needsImportHistory ? try library.previouslyImportedLivePhotos(lease: lease) : .init()
        var ordered = [Row?](repeating: nil, count: assets.count)
        var failures: [String: Int] = [:]
        try await withThrowingTaskGroup(of: (Int, Row?, String?).self) { workers in
            @Sendable func inspect(_ offset: Int) async throws -> (Int, Row?, String?) {
                try Task.checkCancellation()
                try storage.validateResourceLease193(lease)
                if gentle { try await GalleryWorkBudget.waitForAnalysisWindow() }
                let asset = assets[offset]
                do {
                    let id = wireIdentifier(namespace: namespace, localIdentifier: asset.localIdentifier)
                    if let row = previous[asset.localIdentifier], NativeAssetRevision.same(row.asset, asset) {
                        let original = row.manifest
                        let manifest = try MobileAlbumManifest(id: id, layout: original.layout, captureMillis: original.captureMillis,
                            location: original.location, favorite: original.favorite, resources: original.resources,
                            embeddedMotion: original.embeddedMotion)
                        return (offset, Row(asset: asset, manifest: manifest, original: row.original, reclaimed: row.reclaimed, needsHistoryReview: row.needsHistoryReview), nil)
                    }
                    if let related = try archive.original(for: asset) {
                        let archived = try MobileAlbumManifest(id: id, layout: .motion, captureMillis: related.captureMillis,
                            location: related.location, favorite: related.favorite, resources: related.resources,
                            embeddedMotion: related.embeddedMotion)
                        let reclaimed = try archive.released(archived.resources[0])
                        if reclaimed || (try? archive.verify(archived.resources[0])) != nil {
                            return (offset, Row(asset: asset, manifest: archived, original: nil, reclaimed: reclaimed), nil)
                        }
                    }
                    let original = try await library.read(asset, lease: lease, allowICloud: allowICloud,
                                                          cameraOriginalForAndroid: true)
                    let linked = original.live ? try archive.linkedOriginal(for: asset) : nil
                    if let linked,
                       historyIndex.verifiedByIdentifier[asset.localIdentifier]?.contains(original.byteIdentity) == true {
                        // Photos can change an asset revision after a metadata edit. A complete
                        // verified native pair identifies it even when the revision no longer does.
                        let manifest = try MobileAlbumManifest(id: id, layout: linked.layout, captureMillis: linked.captureMillis,
                            location: linked.location, favorite: linked.favorite, resources: linked.resources,
                            embeddedMotion: linked.embeddedMotion)
                        let released = try archive.released(manifest.resources[0])
                        return (offset, Row(asset: asset, manifest: manifest, original: original,
                                            reclaimed: released, needsHistoryReview: !released), nil)
                    }
                    let history = historyIndex.identifiers.contains(asset.localIdentifier)
                        || (original.live && historyIndex.byteIdentities.contains(original.byteIdentity))
                        || previous[asset.localIdentifier]?.needsHistoryReview == true
                    return (offset, Row(asset: asset, manifest: try MobileAlbumManifest(id: id, item: original),
                                        original: original, needsHistoryReview: linked != nil || history), nil)
                } catch {
                    try Task.checkCancellation()
                    try storage.validateResourceLease193(lease)
                    let kind = asset.mediaSubtypes.contains(.photoLive) ? "live" : asset.mediaType == .image ? "still" : "video"
                    let nsError = error as NSError
                    let reason: String
                    if let mediaError = error as? MediaError193 { reason = String(describing: mediaError) }
                    else if nsError.domain == PHPhotosErrorDomain { reason = "photos-\(nsError.code)" }
                    else { reason = "other" }
                    return (offset, nil, "\(kind):\(reason)")
                }
            }
            var next = min(gentle ? 1 : allowICloud ? 2 : 3, assets.count), checked = 0
            for offset in 0..<next { workers.addTask { try await inspect(offset) } }
            while let (offset, row, failure) = try await workers.next() {
                ordered[offset] = row
                if row == nil { unavailable += 1 }
                if let failure { failures[failure, default: 0] += 1 }
                if next < assets.count {
                    let offset = next
                    next += 1
                    workers.addTask { try await inspect(offset) }
                }
                checked += 1
                if checked == 1 || checked == assets.count || checked % 20 == 0 { progress(checked, assets.count) }
            }
        }
        if !gentle, !failures.isEmpty {
            let summary = failures.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
            let diagnostic = "iOS " + Release.version + " | album.original-read | " + summary
            UserDefaults.standard.set(diagnostic, forKey: preparationDiagnosticKey)
            CrashReports209.shared.recordAlbumSync(.originalRead)
            os_log("Album originals unavailable: %{public}@", log: OSLog(subsystem: "com.nocturne.vault", category: "AlbumSync"),
                   type: .error, summary)
        }
        let rows = ordered.compactMap { $0 }
        return PhotoAlbumSource(storage: storage, library: library, lease: lease, allowICloud: allowICloud, rows: rows, unavailable: unavailable)
    }

    func rewindForReconnect() {
        cursor = 0
        export = nil
        confirmed.removeAll(keepingCapacity: true)
    }

    func nextPage() async throws -> MobileAlbumManifest.Page? {
        try storage.validateResourceLease193(lease)
        if cursor >= outgoing.count { return nil }
        let start = cursor
        let maximum = min(start + MobileAlbumManifest.pageLimit, outgoing.count)
        // A RAW or edited asset can carry many resource headers. Size these pages by both entries and encoded bytes.
        var assets: [MobileAlbumManifest] = [], encodedBytes = 128
        while cursor < maximum {
            let item = outgoing[cursor].manifest
            let bytes = try JSONEncoder().encode(item).count + 1
            guard bytes < 700_000 else { throw MediaError193.tooLarge }
            if !assets.isEmpty && encodedBytes + bytes > 700_000 { break }
            assets.append(item); cursor += 1; encodedBytes += bytes
        }
        return MobileAlbumManifest.Page(schema: MobileAlbumManifest.schema, id: UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""),
                                        assets: assets)
    }

    func open(_ asset: MobileAlbumManifest, part: Int) async throws -> FileHandle {
        try storage.validateResourceLease193(lease)
        guard let row = byID[asset.id], row.manifest.key == asset.key,
              row.manifest.resources.indices.contains(part) else { throw MediaError193.changed }
        if export?.id != asset.id {
            export = nil
            let zone = try PhotoAlbumStaging(storage: storage)
            try zone.requireSpace(asset.resources.reduce(0) { $0 + $1.bytes })
            var urls: [URL] = [], files: [FileHandle] = []
            defer { files.forEach { try? $0.close() } }
            for resource in asset.resources {
                let (url, handle) = try zone.write(resource)
                urls.append(url); files.append(handle)
            }
            if asset.layout == .motion {
                let archive = XiaomiOriginalArchive(storage: storage, lease: lease)
                guard let current = try library.select([row.asset.localIdentifier], lease: lease).visible.first,
                      NativeAssetRevision.same(row.asset, current),
                      let before = try archive.original(for: current), before.key == asset.key
                      else { throw MediaError193.changed }
                try archive.extract(asset.resources[0], to: files[0])
            } else {
                let handles = files
                let read = try await library.read(row.asset, lease: lease, allowICloud: allowICloud,
                                                  cameraOriginalForAndroid: true) { index, data in
                    guard handles.indices.contains(index) else { throw MediaError193.changed }
                    try handles[index].write(contentsOf: data)
                }
                let verified = try MobileAlbumManifest(id: asset.id, item: read)
                guard verified.resources == asset.resources, verified.captureMillis == asset.captureMillis,
                      verified.location == asset.location, verified.favorite == asset.favorite
                      else { throw MediaError193.changed }
                for file in files { try file.synchronize() }
            }
            export = (asset.id, zone, urls)
        }
        guard let export = export else { throw MediaError193.unavailable }
        return try FileHandle(forReadingFrom: export.urls[part])
    }

    func acknowledged(_ page: MobileAlbumManifest.Page, items: [String]) async throws {
        try storage.validateResourceLease193(lease)
        var proofs: [String: Set<String>] = [:]
        for id in items {
            if let row = byID[id] {
                proofs[row.asset.localIdentifier, default: []].insert(row.manifest.deletionFingerprint)
            }
        }
        try storage.recordSharedAlbumChanges(proofs, lease: lease)
        confirmed.formUnion(items)
        export = nil
    }
}

/// Hints for previously verified Photos originals, scoped to this ordinary library.
private final class KnownAlbumOriginals {
    private typealias Bucket = [String: [String]]
    private let storage: SecureStorage
    private let lease: Int
    private var loaded: [String: Bucket] = [:]
    private var pending: [String: [String: String]] = [:]

    init(storage: SecureStorage, lease: Int) {
        self.storage = storage
        self.lease = lease
    }

    private func key(_ asset: MobileAlbumManifest) -> (bucket: String, digest: String) {
        let digest = AppleSyncTransport.hash(asset.key)
        return (AppleSyncTransport.hash("ordinary-original-index/1/" + String(digest.prefix(2))), digest)
    }

    func candidates(_ asset: MobileAlbumManifest) throws -> [String] {
        let entry = key(asset)
        if loaded[entry.bucket] == nil {
            let data = try storage.albumSyncRecord(entry.bucket, lease: lease)
            loaded[entry.bucket] = try data.map { try JSONDecoder().decode(Bucket.self, from: $0) } ?? [:]
        }
        return loaded[entry.bucket]?[entry.digest] ?? []
    }

    func remember(_ asset: MobileAlbumManifest, identifier: String) {
        guard !identifier.isEmpty, identifier.utf8.count <= 256 else { return }
        let entry = key(asset)
        guard loaded[entry.bucket]?[entry.digest]?.first != identifier else { return }
        pending[entry.bucket, default: [:]][entry.digest] = identifier
    }

    func flush() {
        for (bucket, changes) in pending {
            do {
                try storage.updateAlbumSyncRecord(bucket, lease: lease) { data in
                    var items = try data.map { try JSONDecoder().decode(Bucket.self, from: $0) } ?? [:]
                    for (digest, identifier) in changes {
                        guard items[digest] != nil || items.count < 512 else { continue }
                        var identifiers = items[digest] ?? []
                        identifiers.removeAll { $0 == identifier }
                        identifiers.insert(identifier, at: 0)
                        items[digest] = Array(identifiers.prefix(3))
                    }
                    loaded[bucket] = items
                    return try JSONEncoder().encode(items)
                }
                pending.removeValue(forKey: bucket)
            } catch {
                // This index is optional. The per-source import receipt was written before the asset was accepted.
                loaded.removeValue(forKey: bucket)
            }
        }
    }
}

final class PhotoAlbumTarget: MobileAlbumTransfer.Target {
    private let library: PhotoSyncLibrary
    private let storage: SecureStorage
    private let albumID: String
    private var destinationAlbumID: String? { albumID == PhotoSyncLibrary.Album.all.identifier ? nil : albumID }
    private let peer: String
    private let lease: Int
    private let archive: XiaomiOriginalArchive
    private var index = MobileAlbumManifest.ExactIndex()
    private let knownOriginals: KnownAlbumOriginals
    private let allowICloud: Bool
    private var prepared: PhotoAlbumSource?
    private let progress: (Int, Int) -> Void
    private var originalAssets: [String: PHAsset] = [:]
    private var verifiedOriginals: [String: PhotoSyncLibrary.VerifiedRead] = [:]
    private var staged: (id: String, zone: PhotoAlbumStaging, urls: [URL])?
    private var confirmed = Set<String>()
    private var deferred = Set<String>()
    private var importedInSession = Set<String>()
    private(set) var imported = 0
    private(set) var reused = 0
    private(set) var unavailable = 0
    private(set) var metadataConflicts = 0
    private(set) var localUnverified = 0
    private(set) var pendingIssues: [String: String] = [:]
    private(set) var undated = 0
    private(set) var total = 0

    init(storage: SecureStorage, albumID: String, peer: String, lease: Int,
         allowICloud: Bool = false, prepared: PhotoAlbumSource? = nil, progress: @escaping (Int, Int) -> Void = { _, _ in }) {
        self.storage = storage
        self.library = PhotoSyncLibrary(storage: storage)
        self.albumID = albumID
        self.peer = peer
        self.lease = lease
        self.archive = XiaomiOriginalArchive(storage: storage, lease: lease)
        self.knownOriginals = KnownAlbumOriginals(storage: storage, lease: lease)
        self.allowICloud = allowICloud
        self.prepared = prepared
        self.progress = progress
    }

    func start(count: Int, unavailable: Int) async throws {
        self.unavailable = unavailable
        total = count + unavailable
        imported = 0
        reused = 0
        metadataConflicts = 0
        localUnverified = 0
        undated = 0
        pendingIssues.removeAll(keepingCapacity: true)
        guard count > 0 else { return }
        let selected = try library.albumContents(albumID, lease: lease)
        let known = try await PhotoAlbumSource.prepare(storage: storage, selected: selected,
            namespace: "received-album/" + albumID, allowICloud: allowICloud, lease: lease,
            reusing: prepared, progress: progress)
        prepared = known
        index = MobileAlbumManifest.ExactIndex()
        originalAssets.removeAll(keepingCapacity: true)
        verifiedOriginals.removeAll(keepingCapacity: true)
        localUnverified = known.unavailable - known.reclaimedCount - known.historyReviewCount
        for row in known.rows {
            index.add(row.manifest, localID: row.asset.localIdentifier, metadata: try metadataKey(row.manifest))
            originalAssets[row.asset.localIdentifier] = row.asset
            if let original = row.original {
                verifiedOriginals[row.asset.localIdentifier] = PhotoSyncLibrary.VerifiedRead(revision: row.asset, item: original)
            }
        }
    }

    // Preview never calls receive(), links an archive, or changes the Photos library.
    func preview(_ page: MobileAlbumManifest.Page) throws -> MobileAlbumTransfer.PreviewSelection {
        try preview(page, using: index)
    }

    func preview(_ page: MobileAlbumManifest.Page, using originals: MobileAlbumManifest.ExactIndex)
        throws -> MobileAlbumTransfer.PreviewSelection {
        try storage.validateResourceLease193(lease)
        var pending: [String] = []
        var duplicates: [String] = []
        var deferred: [String] = []
        var localIdentifiers: [String: String] = [:]
        var reasons: [String: String] = [:]
        for item in page.assets {
            try Task.checkCancellation()
            let receipt = try library.receipt(peer: peer, remoteID: item.id, lease: lease)
            if receipt?.state == .confirmedDeleted {
                deferred.append(item.id)
                reasons[item.id] = "本机曾确认删除，继续保留删除状态。"
            } else if let local = originals.representative(item) {
                duplicates.append(item.id)
                localIdentifiers[item.id] = local
            } else if let receipt {
                if try matchesReceipt(item, receipt: receipt) {
                    duplicates.append(item.id)
                    localIdentifiers[item.id] = receipt.identifier
                } else {
                    deferred.append(item.id)
                    localIdentifiers[item.id] = receipt.identifier
                    reasons[item.id] = "历史回执与当前相册原件需要进一步核对。"
                }
            } else if item.captureMillis == nil {
                deferred.append(item.id)
                reasons[item.id] = "缺少可信的拍摄日期。"
            } else if item.layout != .motion,
                      !PHAssetCreationRequest.supportsAssetResourceTypes(item.resources.map { NSNumber(value: $0.role) }) {
                deferred.append(item.id)
                reasons[item.id] = "系统相册暂不支持这组原件资源。"
            } else {
                pending.append(item.id)
            }
        }
        return .init(pending: pending, duplicates: duplicates.count, deferred: deferred.count,
                     duplicateIDs: duplicates, deferredIDs: deferred, localIdentifiers: localIdentifiers, reasons: reasons)
    }

    private func matchesReceipt(_ manifest: MobileAlbumManifest, receipt: PhotoSyncLibrary.ImportReceipt) throws -> Bool {
        guard receipt.state != .confirmedDeleted, let actual = verifiedOriginals[receipt.identifier]?.item else { return false }
        if manifest.layout == .motion {
            guard actual.live, actual.byteIdentity == receipt.item.byteIdentity else { return false }
            return try archive.relation(peer: peer, peerItem: manifest.id)?.transferKey == manifest.transferKey
        }
        return try MobileAlbumManifest(id: manifest.id, item: actual).key == manifest.key
    }

    func plan(_ page: MobileAlbumManifest.Page) async throws -> [String] {
        confirmed.removeAll(keepingCapacity: true)
        deferred.removeAll(keepingCapacity: true)
        var wanted: [String] = []
        var scheduled: [String: String] = [:]
        for manifest in page.assets {
            try Task.checkCancellation()
            let receipt = try library.receipt(peer: peer, remoteID: manifest.id, lease: lease)
            if receipt?.state == .confirmedDeleted {
                deferItem(manifest, reason: "以前已确认删除")
                continue
            }
            if manifest.captureMillis == nil {
                undated += 1
                deferItem(manifest, reason: "缺少可信拍摄日期")
                continue
            }
            if let receipt {
                do {
                    let native: PhotoSyncLibrary.Item
                    if manifest.layout == .motion {
                        guard let original = try archive.relation(peer: peer, peerItem: manifest.id),
                              original.key == manifest.key, original.embeddedMotion == manifest.embeddedMotion
                              else { throw MediaError193.changed }
                        if !(try matchesReceipt(manifest, receipt: receipt)) {
                            guard let current = try library.select([receipt.identifier], lease: lease).visible.first,
                                  try archive.original(for: current)?.transferKey == manifest.transferKey
                                  else { throw MediaError193.changed }
                        }
                        native = receipt.item
                    } else {
                        native = try manifest.nativeItem()
                    }
                    _ = try await library.receive(native, files: [], protectedDirectory: storage.root, albumID: destinationAlbumID,
                                                  peer: peer, remoteID: manifest.id, lease: lease,
                                                  proof: verifiedOriginals[receipt.identifier])
                    let assets = try library.select([receipt.identifier], lease: lease).visible
                    if let asset = assets.first {
                        if manifest.layout == .motion { try archive.link(manifest, to: asset) }
                        index.add(manifest, localID: asset.localIdentifier, metadata: try metadataKey(manifest))
                        originalAssets[asset.localIdentifier] = asset
                        knownOriginals.remember(manifest, identifier: asset.localIdentifier)
                    }
                    confirmed.insert(manifest.id)
                    if importedInSession.contains(manifest.id) { imported += 1 }
                    else { reused += 1 }
                } catch is PhotoSyncLibrary.CreatedButUnverified {
                    try Task.checkCancellation()
                    try storage.validateResourceLease193(lease)
                    CrashReports209.shared.recordAlbumSync(.photosReadBack)
                    deferItem(manifest, reason: "照片已写入，系统回读尚未通过")
                } catch MediaError193.changed {
                    deferItem(manifest, reason: "原件指纹与旧回执不符")
                }
                continue
            }
            let metadata = try metadataKey(manifest)
            if let id = index.match(manifest, metadata: metadata), let match = originalAssets[id] {
                do {
                    try await reuse(match, manifest: manifest)
                    continue
                } catch MediaError193.verification {
                    // The original was checked but Photos could not confirm an equivalent placement.
                }
            }
            if index.containsOriginal(manifest) {
                if destinationAlbumID == nil { confirmMetadataDifference(manifest) }
                else { deferItem(manifest, reason: "原件已存在，专辑位置或信息不同") }
                continue
            }
            if try await reuseKnownOriginal(manifest, metadata: metadata) {
                continue
            }
            if manifest.layout == .motion, try await restoreArchivedMotion(manifest) {
                continue
            }
            if manifest.layout != .motion,
               !PHAssetCreationRequest.supportsAssetResourceTypes(manifest.resources.map { NSNumber(value: $0.role) }) {
                deferItem(manifest)
                continue
            }
            if let placement = scheduled[manifest.transferKey] {
                if placement != metadata { deferItem(manifest, reason: "同批原件的拍摄信息不同") }
            } else {
                scheduled[manifest.transferKey] = metadata
                wanted.append(manifest.id)
            }
        }
        return wanted
    }

    private func confirmMetadataDifference(_ asset: MobileAlbumManifest) {
        if confirmed.insert(asset.id).inserted {
            metadataConflicts += 1
            reused += 1
        }
    }

    private func deferItem(_ asset: MobileAlbumManifest, reason: String = "系统无法读取或写入原件") {
        if deferred.insert(asset.id).inserted { unavailable += 1 }
        if pendingIssues.count < 100 {
            let date = asset.captureMillis.map {
                Date(timeIntervalSince1970: Double($0) / 1_000).formatted(date: .numeric, time: .shortened)
            } ?? "日期未知"
            pendingIssues[asset.id] = "\(date) · \(asset.layout.rawValue) · \(asset.id.prefix(8)) · \(reason)"
        }
    }

    private func reuseKnownOriginal(_ manifest: MobileAlbumManifest, metadata: String) async throws -> Bool {
        let candidates = try knownOriginals.candidates(manifest)
        guard !candidates.isEmpty else { return false }
        let selection = try library.select(Set(candidates), lease: lease)
        var conflict = false
        var unverified = selection.limited && !selection.unavailable.isEmpty
        for candidate in selection.visible {
            try Task.checkCancellation()
            do {
                if manifest.layout == .motion {
                    guard let original = try archive.original(for: candidate), original.key == manifest.key else { continue }
                    guard try metadataKey(original) == metadata else { conflict = true; continue }
                } else {
                    let item = try await library.read(candidate, lease: lease, allowICloud: allowICloud)
                    let local = try MobileAlbumManifest(id: manifest.id, item: item)
                    guard local.key == manifest.key else { continue }
                    guard try metadataKey(local) == metadata else { conflict = true; continue }
                    verifiedOriginals[candidate.localIdentifier] = PhotoSyncLibrary.VerifiedRead(revision: candidate, item: item)
                }
                try await reuse(candidate, manifest: manifest)
                index.add(manifest, localID: candidate.localIdentifier, metadata: metadata)
                originalAssets[candidate.localIdentifier] = candidate
                return true
            } catch {
                try Task.checkCancellation()
                try storage.validateResourceLease193(lease)
                unverified = true
            }
        }
        if conflict {
            if destinationAlbumID == nil { confirmMetadataDifference(manifest) }
            else { deferItem(manifest, reason: "原件已存在，专辑位置或信息不同") }
        }
        else if unverified { deferItem(manifest, reason: "本机候选原件暂不可读") }
        return conflict || unverified
    }

    private func restoreArchivedMotion(_ asset: MobileAlbumManifest) async throws -> Bool {
        guard let original = try archive.relation(peer: peer, peerItem: asset.id) else { return false }
        guard original.key == asset.key, try metadataKey(original) == metadataKey(asset) else {
            deferItem(asset, reason: "旧同步归档与对方当前原件不同")
            return true
        }
        if try archive.released(asset.resources[0]) { return false }
        // The protected original was already committed before a previous Photos import.
        // Restore its verified bytes locally so a retry only repeats the conversion.
        let zone = try PhotoAlbumStaging(storage: storage)
        try zone.requireSpace(asset.byteCount * 4)
        let (url, output) = try zone.write(asset.resources[0])
        do {
            defer { try? output.close() }
            try archive.extract(asset.resources[0], to: output)
        }
        defer { withExtendedLifetime(zone) {} }
        do {
            try await publish(asset, urls: [url], zone: zone)
        } catch is MobileAlbumTransfer.Unavailable {
            // The original is archived. A declined native import must not claim a Photos receipt.
        }
        return true
    }

    func stage(_ asset: MobileAlbumManifest, part: Int) async throws -> FileHandle {
        try storage.validateResourceLease193(lease)
        guard asset.resources.indices.contains(part) else { throw MediaError193.malformed }
        if part == 0 {
            guard staged == nil else { throw MediaError193.changed }
            let zone = try PhotoAlbumStaging(storage: storage)
            try zone.requireSpace(asset.resources.reduce(0) { $0 + $1.bytes } * (asset.layout == .motion ? 5 : 2))
            staged = (asset.id, zone, [])
        }
        guard let value = staged, value.id == asset.id, value.urls.count == part else { throw MediaError193.changed }
        let (url, output) = try value.zone.write(asset.resources[part])
        staged?.urls.append(url)
        return output
    }

    func commit(_ asset: MobileAlbumManifest) async throws {
        guard let value = staged, value.id == asset.id, value.urls.count == asset.resources.count
              else { throw MediaError193.changed }
        defer { staged = nil }
        if asset.layout == .motion {
            try archive.preserve(value.urls[0], resource: asset.resources[0])
            try archive.remember(asset, peer: peer)
        }
        try await publish(asset, urls: value.urls, zone: value.zone)
    }

    private func publish(_ asset: MobileAlbumManifest, urls: [URL], zone: PhotoAlbumStaging) async throws {
        let native: PhotoSyncLibrary.Item
        let files: [URL]
        if asset.layout == .motion {
            do {
                let converted = try await XiaomiLivePhoto.make(asset, from: urls[0], in: zone.directory)
                native = converted.item; files = converted.files
            } catch MediaError193.unavailable {
                deferItem(asset); throw MobileAlbumTransfer.Unavailable()
            } catch MediaError193.verification {
                deferItem(asset); throw MobileAlbumTransfer.Unavailable()
            } catch MediaError193.malformed {
                deferItem(asset); throw MobileAlbumTransfer.Unavailable()
            } catch let error as NSError where error.domain == AVFoundationErrorDomain {
                try Task.checkCancellation()
                deferItem(asset); throw MobileAlbumTransfer.Unavailable()
            }
        } else {
            native = try asset.nativeItem(); files = urls
        }
        let identifier: String
        do {
            identifier = try await library.receive(native, files: files, protectedDirectory: zone.directory,
                                                   albumID: destinationAlbumID, peer: peer, remoteID: asset.id, lease: lease)
        } catch is PhotoSyncLibrary.CreatedButUnverified {
            try Task.checkCancellation()
            try storage.validateResourceLease193(lease)
            CrashReports209.shared.recordAlbumSync(.photosReadBack)
            deferItem(asset); throw MobileAlbumTransfer.Unavailable()
        } catch let error as PHPhotosError where [.invalidResource, .missingResource, .changeNotSupported, .requestNotSupportedForAsset].contains(error.code) {
            try Task.checkCancellation()
            try storage.validateResourceLease193(lease)
            deferItem(asset); throw MobileAlbumTransfer.Unavailable()
        }
        confirmed.insert(asset.id)
        importedInSession.insert(asset.id)
        imported += 1
        if let item = try library.select([identifier], lease: lease).visible.first {
            if asset.layout == .motion { try archive.link(asset, to: item) }
            knownOriginals.remember(asset, identifier: identifier)
            index.add(asset, localID: identifier, metadata: try metadataKey(asset))
            originalAssets[identifier] = item
        }
    }

    private func reuse(_ asset: PHAsset, manifest: MobileAlbumManifest) async throws {
        let native: PhotoSyncLibrary.Item
        if manifest.layout == .motion {
            guard let original = try archive.original(for: asset), original.key == manifest.key,
                  original.captureMillis == manifest.captureMillis, original.favorite == manifest.favorite,
                  original.location == manifest.location, original.embeddedMotion == manifest.embeddedMotion
                  else { throw MediaError193.verification }
            if !(try archive.released(manifest.resources[0])) { try archive.verify(manifest.resources[0]) }
            try archive.remember(manifest, peer: peer)
            native = try await library.read(asset, lease: lease)
        } else {
            native = try manifest.nativeItem()
        }
        try await library.useExisting(asset, item: native, peer: peer, remoteID: manifest.id, albumID: destinationAlbumID, lease: lease,
                                      proof: verifiedOriginals[asset.localIdentifier])
        knownOriginals.remember(manifest, identifier: asset.localIdentifier)
        confirmed.insert(manifest.id)
        reused += 1
    }

    private func metadataKey(_ asset: MobileAlbumManifest) throws -> String {
        struct Metadata: Codable {
            let date: Int64?
            let location: PhotoSyncLibrary.Location?
            let favorite: Bool
            let motion: MobileAlbumManifest.EmbeddedMotion?
        }
        let options = JSONEncoder()
        options.outputFormatting = [.sortedKeys]
        let plain = try options.encode(Metadata(date: asset.captureMillis, location: asset.location,
                                                favorite: asset.favorite, motion: asset.embeddedMotion))
        return AppleSyncTransport.hash(String(decoding: plain, as: UTF8.self))
    }

    func finish(_ page: MobileAlbumManifest.Page) async throws -> [String] {
        for manifest in page.assets where !confirmed.contains(manifest.id) && !deferred.contains(manifest.id) {
            if let match = index.match(manifest, metadata: try metadataKey(manifest)), let asset = originalAssets[match],
               try library.receipt(peer: peer, remoteID: manifest.id, lease: lease) == nil {
                do { try await reuse(asset, manifest: manifest) }
                catch MediaError193.verification { deferItem(manifest) }
            }
        }
        var proofs: [String: Set<String>] = [:]
        var imports = Set<String>()
        for manifest in page.assets where confirmed.contains(manifest.id) {
            let receipt = try library.receipt(peer: peer, remoteID: manifest.id, lease: lease)
            if let identifier = receipt?.identifier ?? index.representative(manifest) {
                proofs[identifier, default: []].insert(manifest.deletionFingerprint)
                if receipt?.state == .verified { imports.insert(identifier) }
            }
        }
        try storage.recordSharedAlbumChanges(proofs, received: imports, lease: lease)
        knownOriginals.flush()
        return confirmed.sorted()
    }

    func abort() async {
        staged = nil
        knownOriginals.flush()
    }
}

/// Exact matches use native original resources. Thumbnail fingerprints only produce suggestions.
enum PhotoAlbumDuplicates {
    enum Mode {
        case exact, similar

        var title: String {
            switch self {
            case .exact: return "重复项目"
            case .similar: return "相似项目"
            }
        }
    }

    struct Fingerprint {
        let tone: UInt64
        let edge: UInt64
        let average: Int

        init(tone: UInt64, edge: UInt64, average: Int) {
            self.tone = tone; self.edge = edge; self.average = average
        }

        init(_ pixels: [UInt8]) {
            let mean = pixels.reduce(0) { $0 + Int($1) } / pixels.count
            var levels: UInt64 = 0, slopes: UInt64 = 0
            for row in 0..<8 {
                for column in 0..<8 {
                    let pixel = row * 9 + column
                    let bit = UInt64(1) << (row * 8 + column)
                    if Int(pixels[pixel]) > mean { levels |= bit }
                    if pixels[pixel] > pixels[pixel + 1] { slopes |= bit }
                }
            }
            self.init(tone: levels, edge: slopes, average: mean)
        }
    }

    struct Entry {
        let index: Int
        let raw: String?
        let footprint: Fingerprint?
        let video: Bool
        let aspect: Double
        let duration: Double
    }

    struct Group: Codable {
        let exact: Bool
        let members: [Int]
        let video: Bool
    }

    struct Results: Codable {
        let groups: [Group]
        let unavailable: Int
        let approximateIncomplete: Bool
    }

    static func groups(_ entries: [Entry], unavailable: Int,
                       progress: (Int, Int) -> Void = { _, _ in }) throws -> Results {
        var exact: [String: [Entry]] = [:], representatives: [Entry] = []
        for entry in entries {
            try Task.checkCancellation()
            if let raw = entry.raw { exact[raw, default: []].append(entry) }
            else { representatives.append(entry) }
        }
        var output: [Group] = []
        for bucket in exact.values {
            if bucket.count > 1 {
                output.append(Group(exact: true, members: bucket.map(\.index), video: bucket[0].video))
            }
            if let representative = bucket.first(where: { $0.footprint != nil }) ?? bucket.first {
                representatives.append(representative)
            }
        }
        representatives.sort { $0.index < $1.index }
        progress(0, representatives.count)

        // Seven bands guarantee a candidate for any tone hash within six differing bits.
        var bands: [Int: [Int]] = [:], candidates: [[Entry]] = []
        var incomplete = false, comparisons = 0
        for (offset, entry) in representatives.enumerated() {
            try Task.checkCancellation()
            if offset > 0 && offset % 32 == 0 { progress(offset, representatives.count) }
            guard let hash = entry.footprint else { incomplete = true; continue }
            let keys = (0..<7).map { band -> Int in
                let bits = band == 6 ? 10 : 9
                return (entry.video ? 8192 : 0) + (band << 10) + Int((hash.tone >> (band * 9)) & UInt64((1 << bits) - 1))
            }
            var possible = Set<Int>()
            for key in keys {
                for group in bands[key, default: []] { possible.insert(group) }
            }
            let ordered = possible.sorted()
            if ordered.count > 512 { incomplete = true }
            var match: Int?
            for index in ordered.prefix(512) {
                if candidates[index].count >= 128 { incomplete = true; continue }
                var close = true
                for member in candidates[index] {
                    comparisons += 1
                    if !similar(entry, member) { close = false; break }
                }
                if comparisons >= 2_000_000 { incomplete = true; break }
                if close { match = index; break }
            }
            if comparisons >= 2_000_000 { break }
            if let match = match { candidates[match].append(entry); continue }
            let identifier = candidates.count
            candidates.append([entry])
            for key in keys {
                if bands[key, default: []].count < 512 { bands[key, default: []].append(identifier) }
                else { incomplete = true }
            }
        }
        progress(representatives.count, representatives.count)
        for candidate in candidates where candidate.count > 1 {
            output.append(Group(exact: false, members: candidate.map(\.index), video: candidate[0].video))
        }
        output.sort {
            if $0.exact != $1.exact { return $0.exact }
            return ($0.members.first ?? 0) < ($1.members.first ?? 0)
        }
        return Results(groups: output, unavailable: unavailable, approximateIncomplete: incomplete)
    }

    private static func similar(_ first: Entry, _ second: Entry) -> Bool {
        guard let a = first.footprint, let b = second.footprint, first.video == second.video,
              first.aspect.isFinite, second.aspect.isFinite, first.aspect > 0, second.aspect > 0
              else { return false }
        let ratio = first.aspect / second.aspect
        guard ratio >= 0.965, ratio <= 1.036, abs(a.average - b.average) <= 24,
              (a.tone ^ b.tone).nonzeroBitCount <= 6, (a.edge ^ b.edge).nonzeroBitCount <= 8
              else { return false }
        return !first.video || similarVideoDuration(first.duration, second.duration)
    }

    static func similarVideoDuration(_ first: Double, _ second: Double) -> Bool {
        let a = (first * 1_000).rounded(.toNearestOrEven)
        let b = (second * 1_000).rounded(.toNearestOrEven)
        guard a.isFinite, b.isFinite, a > 0, b > 0 else { return false }
        return abs(a - b) <= max(120, min(a, b) * 0.005)
    }

    typealias Report = (assets: [PHAsset], result: Results, unreadable: [Int], visualUnavailable: [Int])

    private static let currentVideoDurationRule = 1

    static func compatibleSavedGroups(_ groups: [Group], videoDurationRule: Int?) -> [Group] {
        guard videoDurationRule != currentVideoDurationRule else { return groups }
        return groups.filter { $0.exact || !$0.video }
    }

    private struct SavedReview: Codable {
        var videoDurationRule: Int? = nil
        var memberRevisions: [Int: String]? = nil
        let stamp: Data
        let result: Results
        let unreadable: [Int]
        let visualUnavailable: [Int]
        var savedAt: Date? = nil

        func matches(_ stamp: Data, count: Int) -> Bool {
            self.stamp == stamp && result.groups.allSatisfy { group in
                group.members.count >= 2 && group.members.allSatisfy { (0..<count).contains($0) }
            } && (unreadable + visualUnavailable).allSatisfy { (0..<count).contains($0) }
        }
    }

    private static func assetRevision(_ asset: PHAsset) -> String {
        let modified = asset.modificationDate?.timeIntervalSinceReferenceDate
        let created = asset.creationDate?.timeIntervalSinceReferenceDate
        let identity = "\(asset.localIdentifier.utf8.count):\(asset.localIdentifier)|\(modified ?? -1)|\(created ?? -1)"
        let media = "\(asset.mediaType.rawValue)|\(asset.mediaSubtypes.rawValue)|\(asset.pixelWidth)|\(asset.pixelHeight)|\(asset.duration)"
        return "\(identity)|\(media)\n"
    }

    private static func revision(_ selection: PhotoSyncLibrary.Selection) throws -> Data {
        var digest = SHA256()
        digest.update(data: Data((selection.limited ? "limited\n" : "full\n").utf8))
        for asset in selection.visible {
            try Task.checkCancellation()
            digest.update(data: Data(assetRevision(asset).utf8))
        }
        return Data(digest.finalize())
    }

    private static func reviewKey(_ albumID: String) -> String {
        AppleSyncTransport.hash("duplicate-review/v2/" + albumID)
    }

    private static func readSavedReview(storage: SecureStorage, albumID: String, lease: Int) -> SavedReview? {
        let key = reviewKey(albumID)
        let payload = (try? storage.albumSyncRecord(key, lease: lease, duplicateReview: true)) ??
                      (try? storage.albumSyncRecord(key, lease: lease))
        guard let payload, let decoded = try? (payload as NSData).decompressed(using: .lzfse) as Data else { return nil }
        return try? JSONDecoder().decode(SavedReview.self, from: decoded)
    }

    static func savedReview(storage: SecureStorage, albumID: String, lease: Int) throws -> Report? {
        guard let saved = readSavedReview(storage: storage, albumID: albumID, lease: lease) else { return nil }
        let selection = try PhotoSyncLibrary(storage: storage).albumContents(albumID, lease: lease)
        try storage.validateResourceLease193(lease)
        return try validatedReport(saved, selection: selection, stamp: revision(selection))
    }

    private static func validatedReport(_ saved: SavedReview, selection: PhotoSyncLibrary.Selection, stamp: Data) throws -> Report? {
        let assets = selection.visible
        let compatible = compatibleSavedGroups(saved.result.groups, videoDurationRule: saved.videoDurationRule)
        let incomplete = saved.result.approximateIncomplete || compatible.count != saved.result.groups.count
        if saved.matches(stamp, count: assets.count) {
            return (assets, Results(groups: compatible, unavailable: saved.result.unavailable,
                                    approximateIncomplete: incomplete), saved.unreadable, saved.visualUnavailable)
        }
        guard let revisions = saved.memberRevisions else { return nil }
        let current = Dictionary(uniqueKeysWithValues: try assets.enumerated().map { index, asset in
            try Task.checkCancellation()
            return (assetRevision(asset), index)
        })
        let indexes = revisions.compactMapValues { current[$0] }
        let groups = remapSavedGroups(compatible, indexes: indexes)
        guard !groups.isEmpty else { return nil }
        let unreadable = saved.unreadable.compactMap { indexes[$0] }
        let unavailable = saved.visualUnavailable.compactMap { indexes[$0] }
        return (assets, Results(groups: groups, unavailable: unreadable.count,
                                approximateIncomplete: incomplete), unreadable, unavailable)
    }

    static func remapSavedGroups(_ groups: [Group], indexes: [Int: Int]) -> [Group] {
        groups.compactMap { group in
            let members = group.members.compactMap { indexes[$0] }
            // Review modified similar groups again before presenting a refreshed result.
            guard members.count >= 2, group.exact || members.count == group.members.count else { return nil }
            return Group(exact: group.exact, members: members, video: group.video)
        }
    }

    static func scan(storage: SecureStorage, albumID: String, lease: Int, reuseSaved: Bool = true,
                     gentle: Bool = false, progress: (String, Int, Int) -> Void) async throws -> Report {
        let library = PhotoSyncLibrary(storage: storage)
        if gentle { try await GalleryWorkBudget.waitForAnalysisWindow() }
        progress("读取相册清单", 0, 0)
        let selected = try library.albumContents(albumID, lease: lease)
        progress("核对上次检查记录", 0, 0)
        let stamp = try revision(selected)
        let key = reviewKey(albumID)
        let previous = readSavedReview(storage: storage, albumID: albumID, lease: lease)
        if reuseSaved,
           let saved = previous,
           saved.videoDurationRule == currentVideoDurationRule,
           saved.matches(stamp, count: selected.visible.count),
           (saved.unreadable.isEmpty && saved.visualUnavailable.isEmpty && !saved.result.approximateIncomplete) ||
           (saved.savedAt.map { Date().timeIntervalSince($0) < 24 * 60 * 60 } ?? false) {
            try storage.validateResourceLease193(lease)
            try Task.checkCancellation()
            if saved.memberRevisions == nil {
                var upgraded = saved
                upgraded.memberRevisions = reviewMemberRevisions(saved, assets: selected.visible)
                try? saveReview(upgraded, storage: storage, key: key, lease: lease)
            }
            return (selected.visible, saved.result, saved.unreadable, saved.visualUnavailable)
        }
        let assetCount = selected.visible.count
        let originalsPhase = "核验原片"
        progress(originalsPhase, 0, assetCount)
        let source = try await PhotoAlbumSource.prepare(storage: storage, selected: selected,
                namespace: "review/" + albumID, allowICloud: false, lease: lease, gentle: gentle) { done, total in
            progress(originalsPhase, done, total)
        }
        let assets = selected.visible
        let byIdentifier = Dictionary(source.rows.map { ($0.asset.localIdentifier, $0.manifest.key) }, uniquingKeysWith: { first, _ in first })
        let raw = assets.map { byIdentifier[$0.localIdentifier] }
        let work = visualWorkItems(raw)
        let images = PHImageManager.default()
        progress("提取预览指纹", 0, assetCount)
        let entries = try await withThrowingTaskGroup(of: [Entry].self) { workers in
            @Sendable func make(_ indexes: [Int]) async throws -> [Entry] {
                var representativeFound = false
                var entries: [Entry] = []
                entries.reserveCapacity(indexes.count)
                for index in indexes {
                    try Task.checkCancellation()
                    try storage.validateResourceLease193(lease)
                    let asset = assets[index]
                    if gentle { try await GalleryWorkBudget.waitForAnalysisWindow() }
                    let footprint = representativeFound ? nil : await thumbnail(asset, images: images)
                    if footprint != nil { representativeFound = true }
                    entries.append(Entry(index: index, raw: raw[index], footprint: footprint,
                        video: asset.mediaType == .video, aspect: Double(asset.pixelWidth) / Double(max(1, asset.pixelHeight)),
                        duration: asset.duration))
                }
                return entries
            }
            var next = min(gentle ? 1 : 3, work.count), reported = 0, entries: [Entry] = []
            for index in 0..<next { workers.addTask { try await make(work[index]) } }
            while let batch = try await workers.next() {
                entries.append(contentsOf: batch)
                if next < work.count {
                    let index = next
                    next += 1
                    workers.addTask { try await make(work[index]) }
                }
                if reported == 0 || entries.count == assets.count || entries.count >= reported + 32 {
                    reported = entries.count
                    progress("提取预览指纹", entries.count, assets.count)
                }
            }
            return entries.sorted { $0.index < $1.index }
        }
        if gentle { try await GalleryWorkBudget.waitForAnalysisWindow() }
        let scanned = try groups(entries, unavailable: source.unavailable) { done, total in
            progress("比较相似指纹", done, total)
        }
        let visualUnavailable = work.compactMap { batch -> Int? in
            guard !batch.contains(where: { entries[$0].footprint != nil }) else { return nil }
            return batch.first
        }
        let unreadable = entries.filter { $0.raw == nil }.map(\.index)
        let result: Results
        if let previous, scanned.approximateIncomplete || !unreadable.isEmpty,
           let saved = try validatedReport(previous, selection: selected, stamp: stamp) {
            result = Results(groups: retainVerifiedGroups(scanned.groups, previous: saved.result.groups,
                                                          unreadable: Set(unreadable), similarIncomplete: scanned.approximateIncomplete),
                             unavailable: scanned.unavailable, approximateIncomplete: scanned.approximateIncomplete)
        } else {
            result = scanned
        }
        try Task.checkCancellation()
        progress("保存检查结果", 0, 0)
        let current = try library.albumContents(albumID, lease: lease)
        guard try revision(current) == stamp else { throw MediaError193.changed }
        var report = SavedReview(videoDurationRule: currentVideoDurationRule, stamp: stamp, result: result, unreadable: unreadable,
                                 visualUnavailable: visualUnavailable, savedAt: Date())
        report.memberRevisions = reviewMemberRevisions(report, assets: assets)
        try saveReview(report, storage: storage, key: key, lease: lease)
        return (assets, result, unreadable, visualUnavailable)
    }

    static func retainVerifiedGroups(_ scanned: [Group], previous: [Group],
                                     unreadable: Set<Int>, similarIncomplete: Bool) -> [Group] {
        var exact = Set(scanned.filter(\.exact).flatMap(\.members))
        var similar = Set(scanned.filter { !$0.exact }.flatMap(\.members))
        var groups = scanned
        for group in previous {
            if group.exact {
                guard !unreadable.isDisjoint(with: group.members), exact.isDisjoint(with: group.members) else { continue }
                exact.formUnion(group.members)
            } else {
                guard similarIncomplete, similar.isDisjoint(with: group.members) else { continue }
                similar.formUnion(group.members)
            }
            groups.append(group)
        }
        return groups.sorted {
            if $0.exact != $1.exact { return $0.exact }
            return ($0.members.first ?? 0) < ($1.members.first ?? 0)
        }
    }

    private static func reviewMemberRevisions(_ review: SavedReview, assets: [PHAsset]) -> [Int: String] {
        let references = Set(review.result.groups.flatMap(\.members) + review.unreadable + review.visualUnavailable)
        return Dictionary(uniqueKeysWithValues: references.map { ($0, assetRevision(assets[$0])) })
    }

    private static func saveReview(_ review: SavedReview, storage: SecureStorage, key: String, lease: Int) throws {
        let encoder = JSONEncoder()
        var compressed = try (encoder.encode(review) as NSData).compressed(using: .lzfse) as Data
        if compressed.count >= 4 * 1024 * 1024 - 1024 {
            // Preserve the compact same-revision report for very large libraries.
            var compact = review
            compact.memberRevisions = nil
            compressed = try (encoder.encode(compact) as NSData).compressed(using: .lzfse) as Data
        }
        try storage.writeAlbumSyncRecord(compressed, name: key, lease: lease, duplicateReview: true)
    }

    static func visualWorkItems(_ originals: [String?]) -> [[Int]] {
        var byOriginal: [String: Int] = [:]
        var batches: [[Int]] = []
        for (index, original) in originals.enumerated() {
            if let original, let batch = byOriginal[original] {
                batches[batch].append(index)
            } else {
                if let original { byOriginal[original] = batches.count }
                batches.append([index])
            }
        }
        return batches
    }

    private static func thumbnail(_ asset: PHAsset, images: PHImageManager) async -> Fingerprint? {
        await withCheckedContinuation { complete in
            DispatchQueue.global(qos: .utility).async {
                let request = PHImageRequestOptions()
                request.isSynchronous = true
                request.isNetworkAccessAllowed = false
                request.deliveryMode = .fastFormat
                request.resizeMode = .fast
                let result: Fingerprint? = autoreleasepool {
                    var fingerprint: Fingerprint?
                    images.requestImage(for: asset, targetSize: CGSize(width: 64, height: 64), contentMode: .aspectFit, options: request) { image, _ in
                    guard let source = image?.cgImage else { return }
                    var luma = Array(repeating: UInt8(0), count: 72)
                    let drawn = luma.withUnsafeMutableBytes { bytes -> Bool in
                        guard let canvas = CGContext(data: bytes.baseAddress, width: 9, height: 8, bitsPerComponent: 8,
                                                      bytesPerRow: 9, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)
                              else { return false }
                        canvas.interpolationQuality = .medium
                        canvas.draw(source, in: CGRect(x: 0, y: 0, width: 9, height: 8))
                        return true
                    }
                    if drawn { fingerprint = Fingerprint(luma) }
                    }
                    return fingerprint
                }
                complete.resume(returning: result)
            }
        }
    }
}
