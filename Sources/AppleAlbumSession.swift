import UIKit
import Photos
import Network
import ImageIO
import Darwin
import BackgroundTasks

@MainActor
enum InterruptedAlbumSync {
    private static let key = AppleSyncTransport.hash("interrupted-mobile-album-sync-v1")
    private struct Record: Codable { let peer: String? }

    static func peer(in storage: SecureStorage) -> String? {
        guard let lease = try? storage.resourceLease193(),
              let data = try? storage.albumSyncRecord(key, lease: lease),
              let value = try? JSONDecoder().decode(Record.self, from: data) else { return nil }
        return value.peer
    }

    static func save(_ peer: String?, in storage: SecureStorage, lease: Int) throws {
        try storage.writeAlbumSyncRecord(JSONEncoder().encode(Record(peer: peer)), name: key, lease: lease)
    }
}

@MainActor
enum AlbumSyncBackground {
    static let identifier = "com.nocturne.gallery.album-sync"
    private static var current: AlbumSyncBackgroundLease?

    static func register() {
        if #available(iOS 26.0, *) {
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { raw in
                guard let continued = raw as? BGContinuedProcessingTask else { raw.setTaskCompleted(success: false); return }
                MainActor.assumeIsolated {
                    if let current = Self.current { current.attach(continued) }
                    else { continued.setTaskCompleted(success: false) }
                }
            }
        }
    }

    static func begin(expired: @escaping () -> Void) -> AlbumSyncBackgroundLease {
        let lease = AlbumSyncBackgroundLease(expired: expired)
        current = lease
        lease.begin()
        if #available(iOS 26.0, *) {
            let request = BGContinuedProcessingTaskRequest(identifier: identifier,
                title: Strings.text("相册同步", "Photo sync", "写真同期", "相簿同步"),
                subtitle: Strings.text("正在同步原件", "Syncing originals", "原本を同期中", "正在同步原件"))
            request.strategy = .fail
            try? BGTaskScheduler.shared.submit(request)
        }
        return lease
    }

    static func end(_ lease: AlbumSyncBackgroundLease, succeeded: Bool) {
        if current === lease {
            current = nil
            if #available(iOS 26.0, *) { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
        }
        lease.end(succeeded: succeeded)
    }
}

@MainActor
final class AlbumSyncBackgroundLease {
    private var token: UIBackgroundTaskIdentifier = .invalid
    private var continued: BGTask?
    private let expired: () -> Void

    init(expired: @escaping () -> Void) { self.expired = expired }

    func begin() {
        token = UIApplication.shared.beginBackgroundTask(withName: "Photo library sync") { [weak self] in
            DispatchQueue.main.async { self?.expired(); self?.end(succeeded: false) }
        }
    }

    @available(iOS 26.0, *)
    func attach(_ task: BGContinuedProcessingTask) {
        continued = task
        task.progress.totalUnitCount = 1_000
        task.expirationHandler = { [weak self] in
            DispatchQueue.main.async { self?.expired(); self?.end(succeeded: false) }
        }
        endShortTask()
    }

    func progress(_ value: Float) {
        if #available(iOS 26.0, *), let task = continued as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = max(task.progress.completedUnitCount, Int64(value * 990))
        }
    }

    func end(succeeded: Bool) {
        endShortTask()
        continued?.setTaskCompleted(success: succeeded)
        continued = nil
    }

    private func endShortTask() {
        if token != .invalid { UIApplication.shared.endBackgroundTask(token); token = .invalid }
    }
}

struct AppleAlbumTransferMetrics {
    let done: Int64
    let total: Int64
    let inventory: Int64?
    let bytesPerSecond: Int64?
    let secondsRemaining: Int?

    init?(done: Int64, total: Int64, rate: Double, inventory: Int64?) {
        let limit: Int64 = 1 << 50
        guard total > 0, total <= limit, done >= 0, done <= total else { return nil }
        self.done = done
        self.total = total
        self.inventory = inventory.flatMap { (total...limit).contains($0) ? $0 : nil }
        if done > 0, done < total, rate.isFinite, rate >= 1 {
            bytesPerSecond = Int64(min(rate, 1_000_000_000_000))
            secondsRemaining = Int(ceil(min(3_599_999, Double(total - done) / rate)))
        } else {
            bytesPerSecond = nil
            secondsRemaining = nil
        }
    }

    static func manifestFraction(checked: Int, total: Int) -> Float? {
        guard total > 0, (0...total).contains(checked) else { return nil }
        return Float(checked) / Float(total)
    }

    func cumulative(previous: Int64, approved: Int64) -> (done: Int64, total: Int64) {
        let limit = approved > 0 ? approved : total
        return (min(limit, max(previous, done)), limit)
    }

    var fraction: Float { Float(Double(done) / Double(total)) }
}

/// The user opens a single, foreground session and selects the ordinary albums before any originals are read.
private struct AppleAlbumSession {
    struct Settings: Codable {
        let id: String
        let pin: String
        var peer: StoredPeer?
        var peers: [StoredPeer]?

        var trustedPeers: [StoredPeer] {
            var values = peers ?? []
            if let peer = peer, peer.trusted, !values.contains(where: { $0.id == peer.id }) {
                values.append(peer)
            }
            return values.filter { $0.trusted }
        }

        mutating func remember(_ value: StoredPeer) {
            peers = trustedPeers.filter { $0.id != value.id } + [value]
            peer = value
        }
    }
    struct StoredPeer: Codable {
        let id: String
        let name: String
        let pin: String
        let key: Data
        let address: String
        let trusted: Bool

        init(_ peer: AppleSyncTransport.Peer, trusted: Bool) {
            id = peer.identity.id
            name = peer.identity.name
            pin = peer.identity.pin
            key = peer.key
            address = peer.address
            self.trusted = trusted
        }

        func connect(address current: String) throws -> AppleSyncTransport.Peer {
            guard trusted, key.count == 32 else { throw AppleSyncTransport.Failure.authentication }
            let identity = try AppleSyncTransport.Identity(id: id, name: name, pin: pin)
            return AppleSyncTransport.Peer(identity: identity, key: key, address: current)
        }
    }

    struct TransferFailure: Error {
        let stage: String
        let cause: Error
        var reason: String {
            switch cause {
            case AppleSyncTransport.Failure.timeout: return "对端响应超时"
            case AppleSyncTransport.Failure.closed: return "对端或网络关闭了连接"
            case NWError.posix(.ECONNRESET): return "连接被对端或网络重置（54）"
            case let AppleSyncTransport.Failure.receiver(code):
                switch code {
                case "album-error-space1": return "Android 没有足够空间暂存当前原件"
                case "album-error-storage1": return "Android 无法创建原件暂存文件"
                case "album-error-verify1": return "Android 未能核验收到的原件或回执"
                case "album-error-access1": return "Android 同步授权已撤销或图库已锁定"
                case "album-error-plan1": return "Android 图库在确认后发生变化，请重新核对"
                case "album-error-catalog1": return "Android 无法准备或核对接收目录"
                case "album-error-payload1": return "Android 接收原件数据或写入暂存区失败"
                case "album-error-publish1": return "Android 无法将已核验的原件写入系统相册"
                case "album-error-receipt1": return "Android 无法提交这一批的保存回执"
                default: return "Android 接收或写入原件失败"
                }
            case AppleSyncTransport.Failure.malformed, MediaError193.changed, MediaError193.verification:
                return "报文、原件或回执未通过核验"
            case MediaError193.unavailable: return "相册或原件不可用"
            case is PhotoSyncLibrary.CreatedButUnverified: return "系统已写入项目，但原件尚未通过复核"
            default: return "操作未完成（错误码 \((cause as NSError).code)）"
            }
        }
    }

    enum Direction: Equatable { case sending, receiving }

    struct TransferStatus {
        let message: String
        var metrics: AppleAlbumTransferMetrics? = nil
        var inventory: Int64? = nil
        var itemProgress: Float? = nil
        var direction: Direction? = nil
        var preparation: Int? = nil
        var approvedSend: Int64? = nil
        var approvedReceive: Int64? = nil
        var restarting = false
    }

    let storage: SecureStorage
    let lease: Int

    private var key: String { AppleSyncTransport.hash("mobile-album-credentials-v1") }

    func settings() throws -> Settings {
        if let data = try storage.albumSyncRecord(key, lease: lease) {
            return try JSONDecoder().decode(Settings.self, from: data)
        }
        let pin = AppleSyncTransport.hex(try AuthenticatedCipher.random(32))
        let value = Settings(id: Self.identifier(), pin: pin)
        try save(value)
        return value
    }

    func save(_ value: Settings) throws {
        try storage.writeAlbumSyncRecord(JSONEncoder().encode(value), name: key, lease: lease)
    }

    @MainActor func local(_ settings: Settings) throws -> AppleSyncTransport.Identity {
        try AppleSyncTransport.Identity(id: settings.id, name: UIDevice.current.model, pin: settings.pin)
    }

    static func identifier() -> String { UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "") }

    static func verify(peer: AppleSyncTransport.Peer, local: AppleSyncTransport.Identity,
                       confirmedScope: Bool) async throws {
        let channel = try await AppleSyncTransport.authenticate(peer, local: local)
        do {
            if confirmedScope {
                let context = ["job": identifier(), "epoch": identifier(), "scope": "ordinary195"]
                var request = control("scope195", context)
                request["platform"] = "ios"
                request["operation"] = "album-connect1"
                try await channel.sendObject(1, request)
                let ready = try await channel.receiveObject(1)
                try checkContext(ready, context)
                if ready["op"] as? String == "scope-denied200" {
                    throw AppleSyncTransport.Failure.rejected("mode173")
                }
                if ready["op"] as? String == "scope-busy195" {
                    throw AppleSyncTransport.Failure.rejected("busy")
                }
                guard ready["op"] as? String == "scope-ready195", ready["platform"] as? String == "android",
                      ready["operation"] as? String == "album-connect1" else { throw MediaError193.verification }
                try await channel.sendObject(1, control("scope-done195", context))
                let done = try await channel.receiveObject(1)
                try checkContext(done, context)
                guard done["op"] as? String == "scope-done195" else { throw MediaError193.verification }
            }
        } catch {
            await channel.close()
            throw error
        }
        await channel.close()
    }

    func transfer(peer: AppleSyncTransport.Peer, local: AppleSyncTransport.Identity, album: PhotoSyncLibrary.Album,
                  sendTo androidTarget: String?, receiveFrom androidSource: String?, receiveAllAndroid: Bool = false, allowICloud: Bool,
                  approvePreview: @escaping (AppleSyncPreviewReport) async -> Bool,
                  progress: @escaping (TransferStatus) -> Void) async throws -> String {
        guard !(receiveAllAndroid && androidSource != nil), androidTarget != nil || androidSource != nil || receiveAllAndroid else { throw MediaError193.malformed }
        guard album.identifier != PhotoSyncLibrary.Album.recent.identifier || (androidSource == nil && !receiveAllAndroid) else { throw MediaError193.unavailable }
        let catalog = TransferCatalog()
        let delays: [UInt64] = [0, 1, 2, 4, 8]
        var previousFailure: TransferFailure?
        for (index, delay) in delays.enumerated() {
            try Task.checkCancellation()
            try storage.validateResourceLease193(lease)
            if delay > 0 {
                let reason = previousFailure.map { "\($0.stage)：\($0.reason)" } ?? "连接中断"
                progress(TransferStatus(message: "\(reason)。正在重连（\(index)/\(delays.count - 1)），已保存的原件会先核对。"))
                try await Task.sleep(nanoseconds: delay * 1_000_000_000)
                catalog.source?.rewindForReconnect()
            }
            do {
                return try await transferPass(peer: peer, local: local, catalog: catalog,
                    album: album, allowICloud: allowICloud,
                    androidTarget: androidTarget, androidSource: androidSource, receiveAllAndroid: receiveAllAndroid,
                    resuming: index > 0, approvePreview: approvePreview, progress: progress)
            } catch {
                try Task.checkCancellation()
                previousFailure = error as? TransferFailure
                guard index < delays.count - 1, Self.canReconnect(error) || (index > 0 && Self.isBusy(error)) else { throw error }
            }
        }
        throw AppleSyncTransport.Failure.timeout
    }

    fileprivate static func canReconnect(_ error: Error) -> Bool {
        AppleSyncTransport.retryableConnectionLoss((error as? TransferFailure)?.cause ?? error)
    }

    private static func isBusy(_ error: Error) -> Bool {
        if case AppleSyncTransport.Failure.rejected("busy") = error { return true }
        return false
    }

    private static func previewReport(_ outgoing: MobileAlbumTransfer.PreviewTotals, _ incoming: MobileAlbumTransfer.PreviewTotals,
                                      _ upload: Int64, _ download: Int64) -> String {
        func duration(_ seconds: Int64) -> String {
            seconds < 60 ? "\(seconds) 秒" : "约 \((seconds + 59) / 60) 分钟"
        }
        func row(_ label: String, _ totals: MobileAlbumTransfer.PreviewTotals, _ rate: Int64) -> String {
            let size = ByteCountFormatter.string(fromByteCount: totals.bytes, countStyle: .file)
            let time = duration((totals.bytes + rate - 1) / rate)
            return "【\(label)】待传 \(totals.pending) 项 · \(size) · \(time)\n完全重复 \(totals.duplicates) 项，待核实 \(totals.deferred) 项"
        }
        let total = (outgoing.bytes + upload - 1) / upload + (incoming.bytes + download - 1) / download
        return row("发送", outgoing, upload) + "\n\n" + row("接收", incoming, download)
            + "\n\n预计传输共 \(duration(total))。按测试包测速，不含 iCloud 下载或系统相册写入。"
    }

    private final class TransferCatalog {
        var source: PhotoAlbumSource?
        var target: PhotoAlbumTarget?
    }

    private func transferPass(peer: AppleSyncTransport.Peer, local: AppleSyncTransport.Identity,
                              catalog: TransferCatalog, album: PhotoSyncLibrary.Album, allowICloud: Bool,
                              androidTarget: String?, androidSource: String?, receiveAllAndroid: Bool,
                              resuming: Bool, approvePreview: @escaping (AppleSyncPreviewReport) async -> Bool,
                              progress: @escaping (TransferStatus) -> Void,
                              archiveAudit: XiaomiOriginalArchive.AndroidAudit? = nil) async throws -> String {
        try Task.checkCancellation()
        try storage.validateResourceLease193(lease)
        progress(TransferStatus(message: "等待 Android 确认相册范围…", restarting: resuming))
        let channel: AppleSyncTransport.Channel
        do { channel = try await AppleSyncTransport.authenticate(peer, local: local, resuming: resuming) }
        catch {
            if Self.canReconnect(error) { throw TransferFailure(stage: "建立已配对连接", cause: error) }
            throw error
        }
        var stage = "等待 Android 确认同步"
        do {
            let job = Self.identifier(), epoch = Self.identifier()
            var request: [String: Any] = ["job": job, "epoch": epoch, "scope": "ordinary195"]
            request["op"] = "scope195"; request["platform"] = "ios"; request["operation"] = "album1"
            request["resourceReady1"] = true
            request["albumPreview1"] = true
            request["albumIndexProgress1"] = true
            let canExchangeDeletions = archiveAudit == nil && androidTarget != nil && receiveAllAndroid && album.identifier == PhotoSyncLibrary.Album.all.identifier
            if canExchangeDeletions {
                request["albumDeletion1"] = true
                request["albumDeletionLegacy1"] = true
            }
            if let androidTarget = androidTarget { request["upload"] = androidTarget }
            if receiveAllAndroid { request["downloadScope"] = "allOrdinary199" }
            else if let androidSource = androidSource { request["download"] = androidSource }
            try await channel.sendObject(1, request)
            let ready = try await channel.receiveObject(1)
            let context: [String: String] = ["job": job, "epoch": epoch, "scope": "ordinary195"]
            try Self.checkContext(ready, context)
            switch ready["op"] as? String {
            case "scope-busy195": throw AppleSyncTransport.Failure.rejected("busy")
            case "scope-denied200":
                if let reason = ready["operation"] as? String, ["mode173", "consent173", "album-preview-required"].contains(reason) {
                    throw AppleSyncTransport.Failure.rejected(reason)
                }
                throw AppleSyncTransport.Failure.declined
            default:
                guard ready["op"] as? String == "scope-ready195", ready["operation"] as? String == "album1",
                      ready["platform"] as? String == "android" else { throw MediaError193.verification }
            }
            if receiveAllAndroid && (ready["downloadScope"] as? String) != "allOrdinary199" { throw AppleSyncTransport.Failure.rejected("android-all-version") }
            guard ready["albumPreview1"] as? Bool == true else {
                throw AppleSyncTransport.Failure.rejected("album-preview-required")
            }
            try await channel.sendObject(1, Self.control("scope-commit195", context))
            let indexProgress: ((String, Int, Int) -> Void)? = (ready["albumIndexProgress1"] as? Bool == true) ? { stage, done, total in
                // Older peers report only local candidate counts here. The manifest
                // callbacks alone own the outgoing cursor, including partial pages.
                guard stage == "hash" else { return }
                let action = "Android 正在生成原件指纹"
                progress(TransferStatus(message: "\(action) · 已查 \(done)/\(total) · 剩余 \(max(0, total - done))", itemProgress: Self.itemProgress(done, total), preparation: 2))
            } : nil
            await channel.beginOrdinaryAlbumTransfer(indexProgress: indexProgress)
            if androidTarget != nil && catalog.source == nil {
                stage = "读取及核对 iOS 原件"
                let library = PhotoSyncLibrary(storage: storage)
                let selected = try library.albumContents(album.identifier, lease: lease)
                progress(TransferStatus(message: "正在检查 \(selected.visible.count) 项原始资源…", itemProgress: 0, preparation: 0))
                catalog.source = try await MobileAlbumTransfer.withWaiting(channel) {
                    try await PhotoAlbumSource.prepare(storage: storage, selected: selected,
                        namespace: "android-peer/" + peer.identity.id, allowICloud: allowICloud, lease: lease) { done, total in
                        progress(TransferStatus(message: "核验原片 \(done)/\(total)", itemProgress: Self.itemProgress(done, total), preparation: 0))
                    }
                }
            }
            if archiveAudit == nil && catalog.target == nil && (androidSource != nil || receiveAllAndroid) {
                catalog.target = PhotoAlbumTarget(storage: storage, albumID: album.identifier, peer: peer.identity.id,
                    lease: lease, allowICloud: allowICloud, prepared: catalog.source) { done, total in
                    progress(TransferStatus(message: "核对本机相册原件 \(done)/\(total)", itemProgress: Self.itemProgress(done, total), preparation: 2))
                }
            }
            let exchangeDeletions = canExchangeDeletions && (ready["albumDeletion1"] as? Bool == true)
            var remoteDeletions = Set<String>()
            var localRemovals: [MobileAlbumTransfer.PreviewItem] = []
            if exchangeDeletions, let source = catalog.source {
                stage = "核对相册删除记录"
                let own = try await MobileAlbumTransfer.withWaiting(channel) {
                    var known = try storage.sharedAlbumDeletionMarkers(lease: lease)
                    known.formUnion(try PhotoSyncLibrary(storage: storage).priorConfirmedDeletionFingerprints(lease: lease))
                    return known
                }
                try await MobileAlbumTransfer.sendDeletionMarkers(own, over: channel)
                remoteDeletions = try await MobileAlbumTransfer.receiveDeletionMarkers(over: channel)
                if ready["albumDeletionLegacy1"] as? Bool == true {
                    let unresolved = try storage.albumDeletionsWithoutFingerprints(lease: lease)
                    let previousIDs = Set(unresolved.map {
                        PhotoAlbumSource.wireIdentifier(namespace: "android-peer/" + peer.identity.id, localIdentifier: $0)
                    })
                    try await MobileAlbumTransfer.sendDeletionMarkers(previousIDs, over: channel)
                    let theirIDs = try await MobileAlbumTransfer.receiveDeletionMarkers(over: channel, tokenLength: 32)
                    let resolved = try await MobileAlbumTransfer.withWaiting(channel) {
                        try PhotoSyncLibrary(storage: storage).resolvePriorSharedDeletionIDs(theirIDs, peer: peer.identity.id, lease: lease)
                    }
                    try await MobileAlbumTransfer.sendDeletionMarkers(resolved, over: channel)
                    let otherResolved = try await MobileAlbumTransfer.receiveDeletionMarkers(over: channel)
                    remoteDeletions.formUnion(resolved)
                    remoteDeletions.formUnion(otherResolved)
                }
                let blocked = own.union(remoteDeletions)
                guard blocked.count <= 100_000 else { throw MediaError193.tooLarge }
                localRemovals = source.deletionCandidates(remoteDeletions)
                source.applyDeletionFilter(blocked)
            }
            stage = "双向核对重复原件"
            progress(TransferStatus(message: "正在交换原件指纹、核对已同步与重复内容…"))
            var outbound = MobileAlbumTransfer.PreviewTotals(), inbound = MobileAlbumTransfer.PreviewTotals()
            if let source = catalog.source {
                outbound = try await MobileAlbumTransfer.previewSend(source, channel: channel) { done, active, total in
                    progress(TransferStatus(message: "核对发送项目 · 已查 \(done)/\(total) 项 · 正在核对 \(active) 项", itemProgress: Self.itemProgress(done, total), preparation: 1))
                }
                source.rewindForReconnect()
            }
            if let archiveAudit {
                _ = try await MobileAlbumTransfer.previewReceive(channel: channel, start: { _, _ in },
                    choose: archiveAudit.compare) { done, active, total in
                    progress(TransferStatus(message: "正在比对归档指纹 · \(done)/\(total)", itemProgress: Self.itemProgress(done, total)))
                }
            } else if let target = catalog.target {
                inbound = try await MobileAlbumTransfer.previewReceive(target, channel: channel) { done, active, total in
                    progress(TransferStatus(message: "核对接收项目 · 已查 \(done)/\(total) 项 · 正在核对 \(active) 项", itemProgress: Self.itemProgress(done, total), preparation: 2))
                }
            }
            let verifiedHistory: [String: Set<String>]
            if archiveAudit == nil, let source = catalog.source {
                verifiedHistory = source.addHistory(to: &outbound, matching: inbound)
            } else {
                verifiedHistory = [:]
            }
            await channel.endAlbumIndexProgress()
            stage = "双向线路测速"
            progress(TransferStatus(message: "正在用测试包测量双向传输速度…", preparation: 3))
            let sample = 512 * 1024
            let started = DispatchTime.now().uptimeNanoseconds
            try await channel.send(4, Data(repeating: 0, count: sample))
            let echoed = try await channel.receiveObject(6)
            guard echoed["op"] as? String == "album-probe-ok1" else { throw MediaError193.malformed }
            let elapsed = max(1_000_000, DispatchTime.now().uptimeNanoseconds - started)
            let outgoingRate = max(1, Int64(Double(sample) * 1_000_000_000 / Double(elapsed)))
            let down = try await channel.receiveFrame()
            guard down.kind == 4, down.data.count == sample else { throw MediaError193.malformed }
            try await channel.sendObject(6, ["op": "album-probe-ok1"])
            let result = try await channel.receiveObject(6)
            guard result["op"] as? String == "album-probe-rate1",
                  let incomingRate = result["rate"] as? Int64, (1...524_288_000).contains(incomingRate)
                  else { throw MediaError193.malformed }
            if archiveAudit != nil {
                stage = "等待 Android 结束仅核验会话"
                progress(TransferStatus(message: "指纹核验已完成。若 Android 显示传输确认，请点击取消。"))
                try await channel.sendObject(1, ["op": "album-preview-rate1", "rate": outgoingRate])
                try await channel.sendObject(1, ["op": "album-preview-confirm1", "approved": false])
                let reply = try await channel.receiveObject(2)
                guard reply["op"] as? String == "album-preview-confirm1", reply["approved"] as? Bool == false
                      else { throw MediaError193.verification }
                await channel.close()
                return ""
            }
            stage = "等待双方确认同步报告"
            let summary = Self.previewReport(outbound, inbound, outgoingRate, incomingRate)
            let report = AppleSyncPreviewReport(summary: summary, outgoing: outbound, incoming: inbound, source: catalog.source, deletions: localRemovals)
            try await channel.sendObject(1, ["op": "album-preview-rate1", "rate": outgoingRate])
            progress(TransferStatus(message: summary, preparation: 4))
            let approved = try await MobileAlbumTransfer.withWaiting(channel) { await approvePreview(report) }
            try Task.checkCancellation()
            try await channel.sendObject(1, ["op": "album-preview-confirm1", "approved": approved])
            let confirmation = try await channel.receiveObject(2)
            guard confirmation["op"] as? String == "album-preview-confirm1" else { throw MediaError193.malformed }
            guard approved, confirmation["approved"] as? Bool == true else { throw AppleSyncTransport.Failure.declined }
            progress(TransferStatus(message: "双方已确认传输", approvedSend: outbound.bytes, approvedReceive: inbound.bytes))
            try storage.recordSharedAlbumChanges(verifiedHistory, lease: lease)
            var details: [String] = []
            if exchangeDeletions, let source = catalog.source {
                stage = "处理双方确认的相册删除"
                try storage.recordSharedAlbumChanges(deletions: remoteDeletions, lease: lease)
                let deleted = try await MobileAlbumTransfer.withWaiting(channel) {
                    do { return try await source.deleteReviewed(localRemovals) }
                    catch {
                        try Task.checkCancellation()
                        try storage.validateResourceLease193(lease)
                        return 0
                    }
                }
                try await channel.sendObject(6, ["op": "album-deletion-done1"])
                let other = try await channel.receiveObject(6)
                guard other["op"] as? String == "album-deletion-done1" else { throw MediaError193.malformed }
                if !localRemovals.isEmpty {
                    details.append("本机已删除 \(deleted) 项，仍待确认或核验 \(localRemovals.count - deleted) 项。")
                }
            }
            if let source = catalog.source {
                stage = "发送：核对 Android 是否已有原件"
                progress(TransferStatus(message: "正在发送 \(source.count) 项…"))
                var inventory: Int64?
                try await MobileAlbumTransfer.send(source, channel: channel, resourceReady: ready["resourceReady1"] as? Bool == true, approval: outbound, onInventory: {
                    inventory = $0
                    progress(TransferStatus(message: "正在与 Android 核对原件…", inventory: inventory, direction: .sending))
                }, onPayload: { done, total, rate in
                    stage = done == total ? "发送：等待 Android 写入及回执" : "发送 iOS 原件"
                    progress(Self.payloadLabel(done, total: total, rate: rate, inventory: inventory, direction: .sending))
                }) { done, total in
                    progress(TransferStatus(message: "Android 已核对 \(done)/\(total) 项",
                                            inventory: inventory, itemProgress: Self.itemProgress(done, total), direction: .sending))
                }

                let confirmed = source.confirmed.count + verifiedHistory.count
                details.append("Android 确认已存在或成功保存 \(confirmed) 项；待处理 \(source.count + source.unavailable - confirmed) 项。")
                let unreadable = source.unavailable - source.reclaimedCount - source.historyReviewCount
                let remainingHistory = source.historyReviewItems.count - verifiedHistory.count
                if remainingHistory > 0 { details.append("有 \(remainingHistory) 项历史实况仍待核验，已暂停回传。") }
                if unreadable > 0 { details.append("本机有 \(unreadable) 项原件暂不可读，未发送。") }
            }
            if let target = catalog.target {
                stage = "接收：核对、下载或写入 iOS 相册"
                let writing = try storage.beginAlbumPhotosWrite(lease: lease)
                defer { storage.finishAlbumPhotosWrite(writing) }
                progress(TransferStatus(message: "正在接收 Android 相册…"))
                var inventory: Int64?
                try await MobileAlbumTransfer.receive(target, channel: channel, approval: inbound, onInventory: {
                    inventory = $0
                    progress(TransferStatus(message: "正在核对相册中的原件…", inventory: inventory, direction: .receiving))
                }, onPayload: { done, total, rate in
                    stage = done == total ? "接收：写入及核验 iOS 系统相册" : "接收 Android 原件"
                    progress(Self.payloadLabel(done, total: total, rate: rate, inventory: inventory, direction: .receiving))
                }) { done, total in
                    progress(TransferStatus(message: "本机已核对 \(done)/\(total) 项",
                                            inventory: inventory, itemProgress: Self.itemProgress(done, total), direction: .receiving))
                }
                let completed = target.imported + target.reused
                details.append("iOS 新增 \(target.imported) 项，复用 \(target.reused) 项，待处理 \(max(0, target.total - completed)) 项")
                if target.undated > 0 { details.append("其中 \(target.undated) 项无可确认的拍摄时间，未写入系统相册") }
                if target.metadataConflicts > 0 {
                    details.append("其中 \(target.metadataConflicts) 项原件已存在，拍摄信息或收藏状态不同，已保留本机版本，无需重传。")
                }
                if !target.pendingIssues.isEmpty {
                    details.append("待处理明细（最多 100 项）\n" + target.pendingIssues.values.sorted().joined(separator: "\n"))
                }
                if target.localUnverified > 0 {
                    details.append("本机相册有 \(target.localUnverified) 项原件暂时不可核验，请检查照片授权或 iCloud 下载状态。")
                }
            }
            stage = "核对双向同步结束回执"
            try await channel.sendObject(1, Self.control("scope-done195", context))
            let done = try await channel.receiveObject(1)
            try Self.checkContext(done, context)
            guard done["op"] as? String == "scope-done195" else { throw MediaError193.verification }
            await channel.close()
            return details.joined(separator: "\n")
        } catch {
            await channel.close()
            switch error {
            case is CancellationError, MediaError193.cancelled, AppleSyncTransport.Failure.declined,
                 AppleSyncTransport.Failure.rejected(_): throw error
            default: throw TransferFailure(stage: stage, cause: error)
            }
        }
    }

    func verifyArchiveBackups(peer: AppleSyncTransport.Peer, local: AppleSyncTransport.Identity,
                              audit: XiaomiOriginalArchive.AndroidAudit,
                              progress: @escaping (TransferStatus) -> Void) async throws {
        _ = try await transferPass(peer: peer, local: local, catalog: TransferCatalog(), album: .all, allowICloud: false,
            androidTarget: nil, androidSource: nil, receiveAllAndroid: true, resuming: false,
            approvePreview: { _ in false }, progress: progress, archiveAudit: audit)
    }

    private static func itemProgress(_ checked: Int, _ total: Int) -> Float? {
        AppleAlbumTransferMetrics.manifestFraction(checked: checked, total: total)
    }

    private static func payloadLabel(_ done: Int64, total: Int64, rate: Double, inventory: Int64?, direction: Direction) -> TransferStatus {
        let metrics = AppleAlbumTransferMetrics(done: done, total: total, rate: rate, inventory: inventory)
        let message = done == total
            ? Strings.text("正在校验写入", "Verifying and saving", "検証して保存中", "正在驗證並寫入")
            : Strings.text("正在加密传输", "Transferring securely", "暗号化して転送中", "正在加密傳輸")
        return TransferStatus(message: message, metrics: metrics, direction: direction)
    }

    private static func control(_ operation: String, _ context: [String: String]) -> [String: Any] {
        var value: [String: Any] = context
        value["op"] = operation
        return value
    }

    private static func checkContext(_ value: [String: Any], _ context: [String: String]) throws {
        guard context.allSatisfy({ key, expected in value[key] as? String == expected })
              else { throw MediaError193.changed }
    }
}

struct AppleSyncPreviewReport {
    let summary: String
    let outgoing: MobileAlbumTransfer.PreviewTotals
    let incoming: MobileAlbumTransfer.PreviewTotals
    let source: PhotoAlbumSource?
    let deletions: [MobileAlbumTransfer.PreviewItem]
}

final class AppleAlbumSyncController: UIViewController, NetServiceBrowserDelegate, NetServiceDelegate {
    private let nearbyDevices = UIStackView()
    private var deviceBrowser: NetServiceBrowser?
    private var discoveryDeadline: DispatchWorkItem?
    private var presenceService: NetService?
    private var resolvingDevices: [String: NetService] = [:]
    private var nearbyAddresses: [String: String] = [:]
    private var visibleForDiscovery = false
    private let localNetwork = NWPathMonitor(prohibitedInterfaceTypes: [.cellular])
    private var localNetworkAvailable: Bool?
    private let localNetworkWarning = UILabel()
    private let storage: SecureStorage
    private let pairing = UIButton(type: .system), start = UIButton(type: .system)
    private let verifyArchives = UIButton(type: .system)
    private let connectDevice = UIButton(type: .system)
    private let searchDevices = UIButton(type: .system)
    private let discoveryStatus = UILabel()
    private enum SyncTab: Int, CaseIterable {
        case connect, pair, transfer, settings
        var title: String {
            switch self {
            case .connect: return Strings.text("连接设备", "Connect", "接続", "連接裝置")
            case .pair: return Strings.text("配对设备", "Pair", "ペアリング", "配對裝置")
            case .transfer: return Strings.text("当前传输", "Transfer", "転送", "目前傳輸")
            case .settings: return Strings.text("同步设置", "Sync settings", "同期設定", "同步設定")
            }
        }
        var symbol: String {
            switch self {
            case .connect: return "wifi"
            case .pair: return "link"
            case .transfer: return "arrow.left.arrow.right"
            case .settings: return "gearshape"
            }
        }
    }
    private var selectedTab = SyncTab.connect
    private let syncTabs = UISegmentedControl()
    private var renderedTab: SyncTab?
    private var autoDiscovery: Bool {
        UserDefaults.standard.object(forKey: "albumSync.autoDiscovery") as? Bool ?? true
    }
    private var keepAwake: Bool {
        UserDefaults.standard.object(forKey: "albumSync.keepAwake") as? Bool ?? true
    }
    private var renderedDevices: [String]?
    private var settingsCard: UIView?
    private var connectionOptions: UIView?
    private var pairingOptions: UIView?
    private var syncOptions: UIView?
    private var deviceOptions: UIView?
    private var pairingTools: UIView?
    private var manualOptions: UIView?
    private let selectedDevice = UILabel()
    private var selectedDeviceCard: UIView?
    private let chooseAnother = UIButton(type: .system)
    private var selectedName: String?
    private var resumeDeviceAddress: String?
    private var trustedDevices: [AppleAlbumSession.StoredPeer] = []
    private var verifiedAddress: String?
    private var verifiedPeerID: String?
    private var pairingStep: String?
    private var canReceiveOrdinaryLibrary = false
    private var enteredWrongCode = false
    private let address = UITextField()
    private let scroll = UIScrollView()
    private var connectionStatusCard: UIView?
    private let connectionStatus = UILabel()
    private let transferStatus = UILabel()
    private var reportsTransfer = false
    private var status: UILabel { reportsTransfer ? transferStatus : connectionStatus }
    private let syncProgress = UIProgressView(progressViewStyle: .default)
    private lazy var overallRow = Self.meterRow(syncProgress)

    private static func meterRow(_ bar: UIProgressView) -> UIStackView {
        let row = UIStackView(arrangedSubviews: [bar])
        row.isLayoutMarginsRelativeArrangement = true
        row.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        let height = bar.heightAnchor.constraint(equalToConstant: 6)
        height.priority = .defaultHigh
        height.isActive = true
        bar.layer.cornerRadius = 3
        bar.clipsToBounds = true
        return row
    }
    private let outgoingProgress = UIProgressView(progressViewStyle: .default)
    private let incomingProgress = UIProgressView(progressViewStyle: .default)
    private let preparation = UILabel()
    private var approvedSend: Int64 = 0
    private var approvedReceive: Int64 = 0
    private var sentBytes: Int64 = 0
    private var receivedBytes: Int64 = 0
    private let statusCard = UIStackView()
    private let metricsStack = UIStackView()
    private let outgoingSummary = UILabel()
    private let incomingSummary = UILabel()
    private var metricsRows: [UIStackView] = []
    private var metricValues: [UILabel] = []
    private let byteFormatter = ByteCountFormatter()
    private let durationFormatter: DateComponentsFormatter = {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter
    }()
    private var statusEpoch = 0
    private var job: Task<Void, Never>?
    private var syncActivity: Any?
    private var codeReply: CheckedContinuation<Bool, Never>?
    private static var wakeLeases = 0
    private static var previousIdleTimer = false

    private var initialResumePeer: String?
    private var backgroundLease: AlbumSyncBackgroundLease?

    init(storage: SecureStorage, resumePeer: String? = nil) {
        self.storage = storage
        self.initialResumePeer = resumePeer
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = Strings.text("手机相册同步", "Photo library sync", "フォトライブラリの同期", "手機相簿同步")
        view.backgroundColor = .systemGroupedBackground
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        address.placeholder = "Android 的局域网 IP"
        address.textContentType = nil
        address.keyboardType = .numbersAndPunctuation
        address.autocorrectionType = .no
        address.borderStyle = .roundedRect
        address.heightAnchor.constraint(greaterThanOrEqualToConstant: 48).isActive = true
        address.accessibilityLabel = "Android 的局域网 IP 地址"
        address.addTarget(self, action: #selector(addressChanged), for: .editingChanged)
        pairing.configuration = Self.action(title: "配对 Android", symbol: "link")
        pairing.addTarget(self, action: #selector(pair), for: .touchUpInside)
        connectDevice.configuration = Self.action(title: "连接已配对设备", symbol: "wifi")
        connectDevice.addTarget(self, action: #selector(verifyConnection), for: .touchUpInside)
        searchDevices.configuration = Self.action(title: Strings.text("搜索附近设备", "Find nearby devices", "近くのデバイスを検索", "搜尋鄰近裝置"), symbol: "magnifyingglass")
        searchDevices.addTarget(self, action: #selector(rescanDevices), for: .touchUpInside)
        let help = UIButton(type: .system)
        help.configuration = Self.action(title: Strings.text("连接帮助与诊断", "Connection help and diagnostics", "接続ヘルプと診断", "連線說明與診斷"), symbol: "questionmark.circle")
        help.addTarget(self, action: #selector(showConnectionHelp), for: .touchUpInside)
        discoveryStatus.font = .preferredFont(forTextStyle: .footnote)
        discoveryStatus.adjustsFontForContentSizeCategory = true
        discoveryStatus.textColor = .secondaryLabel
        discoveryStatus.numberOfLines = 0
        start.configuration = Self.action(title: Strings.text("核对并预估", "Review and estimate", "確認して見積もる", "核對並估算"), symbol: "arrow.left.arrow.right", primary: true)
        start.addTarget(self, action: #selector(run), for: .touchUpInside)
        for button in [pairing, connectDevice, start] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 46).isActive = true
        }
        for message in [connectionStatus, transferStatus] {
            message.numberOfLines = 0
            message.textColor = .label
            message.font = .preferredFont(forTextStyle: .subheadline)
            message.adjustsFontForContentSizeCategory = true
        }
        transferStatus.text = Strings.text("暂无传输任务。", "No transfers yet.", "転送タスクはありません。", "目前沒有傳輸工作。")
        transferStatus.accessibilityIdentifier = "album-sync-transfer-status"
        let progressTitle = Self.label(Strings.text("同步状态", "Sync status", "同期状況", "同步狀態"), style: .headline)
        progressTitle.accessibilityTraits.insert(.header)
        configureMetrics()
        preparation.numberOfLines = 0
        preparation.font = .preferredFont(forTextStyle: .subheadline)
        preparation.adjustsFontForContentSizeCategory = true
        preparation.isHidden = true
        localNetworkWarning.numberOfLines = 0
        localNetworkWarning.font = .preferredFont(forTextStyle: .footnote)
        localNetworkWarning.adjustsFontForContentSizeCategory = true
        localNetworkWarning.text = "未连接 Wi-Fi 或有线局域网。请连接与另一台设备相同的 Wi-Fi 或热点。"
        localNetworkWarning.isHidden = true
        localNetwork.pathUpdateHandler = { [weak self] path in
            let available = path.status == .satisfied &&
                (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            DispatchQueue.main.async { [weak self] in
                guard let self, self.localNetworkAvailable != available else { return }
                self.localNetworkAvailable = available
                self.localNetworkWarning.isHidden = available
                if available { self.startAutomaticDiscovery() }
                else { self.stopDiscovery() }
            }
        }
        localNetwork.start(queue: DispatchQueue(label: "Nocturne.AlbumNetwork"))
        let connectionFeedback = UIStackView()
        Self.styleCard(connectionFeedback, views: [localNetworkWarning, connectionStatus])
        connectionStatusCard = connectionFeedback
        let diagnostics = UIButton(type: .system)
        diagnostics.configuration = Self.action(title: Strings.text("上传同步诊断", "Upload sync diagnostics", "同期診断を送信", "上傳同步診斷"), symbol: "arrow.up.doc")
        diagnostics.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            CrashReports209.shared.presentAlbumSync(from: self)
        }, for: .touchUpInside)
        Self.styleCard(statusCard, views: [progressTitle, preparation, transferStatus, overallRow, metricsStack, diagnostics])
        statusCard.accessibilityIdentifier = "album-sync-transfer-card"
        statusCard.setCustomSpacing(12, after: transferStatus)
        statusCard.setCustomSpacing(18, after: overallRow)
        syncProgress.accessibilityIdentifier = "album-sync-overall"
        outgoingProgress.accessibilityIdentifier = "album-sync-outgoing"
        incomingProgress.accessibilityIdentifier = "album-sync-incoming"
        syncProgress.accessibilityLabel = "本次同步总进度"
        outgoingProgress.accessibilityLabel = "发送进度"
        incomingProgress.accessibilityLabel = "接收进度"
        overallRow.isHidden = true
        nearbyDevices.axis = .vertical
        nearbyDevices.spacing = 8
        let networkHint = Self.label("在 Android 打开「同步设备」。如果热点上没有自动发现，请手动填写 Android 页面显示的局域网 IP。", style: .footnote)
        networkHint.textColor = .secondaryLabel
        let manual = UIButton(type: .system)
        manual.configuration = Self.action(title: Strings.text("手动输入地址", "Enter address manually", "アドレスを手入力", "手動輸入位址"), symbol: "keyboard")
        manual.addAction(UIAction { [weak self] _ in self?.toggleManualAddress() }, for: .touchUpInside)
        let manualCard = UIStackView(arrangedSubviews: [address, networkHint])
        manualCard.axis = .vertical
        manualCard.spacing = 8
        manualCard.isHidden = true
        manualOptions = manualCard
        let tools = UIStackView(arrangedSubviews: [searchDevices, discoveryStatus, manual, manualCard, help])
        tools.axis = .vertical
        tools.spacing = 8
        pairingTools = tools
        let devices = Self.card(Strings.text("设备列表", "Devices", "デバイス一覧", "裝置清單"), fields: [nearbyDevices, tools])
        deviceOptions = devices
        let pairingCard = Self.card("手动配对", fields: [Self.label("在 Android 打开「同步设备」，并核对 Android 上显示的六位码。", style: .footnote), pairing])
        let connectionCard = Self.card("已配对设备", fields: [connectDevice])
        pairingOptions = pairingCard
        connectionOptions = connectionCard
        refreshNearbyDevices()
        NotificationCenter.default.addObserver(self, selector: #selector(stopDiscovery),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(invalidateConnection),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(startAutomaticDiscovery),
                                               name: UIApplication.didBecomeActiveNotification, object: nil)
        verifyArchives.configuration = Self.action(title: "核验 Android 原件备份", symbol: "checkmark.shield")
        verifyArchives.addTarget(self, action: #selector(checkAndroidArchives), for: .touchUpInside)
        let albumCard = Self.card(Strings.text("同步范围", "Sync scope", "同期範囲", "同步範圍"), fields: [
            Self.label("双向核对全部照片和视频。Android 收到的项目会放入 Nocturne 相册；同步可能从 iCloud 下载原片。不会删除原片。", style: .subheadline),
        ])
        syncOptions = albumCard
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.alwaysBounceVertical = true
        scroll.accessibilityIdentifier = "album-sync-scroll"
        scroll.keyboardDismissMode = .interactive
        selectedDevice.font = .preferredFont(forTextStyle: .headline)
        selectedDevice.adjustsFontForContentSizeCategory = true
        selectedDevice.numberOfLines = 0
        chooseAnother.configuration = Self.action(title: Strings.text("更换设备", "Change device", "デバイスを変更", "更換裝置"), symbol: "arrow.left")
        chooseAnother.addTarget(self, action: #selector(clearDevice), for: .touchUpInside)
        let deviceDetail = Self.card(Strings.text("所选设备", "Selected device", "選択したデバイス", "所選裝置"), fields: [selectedDevice, chooseAnother])
        selectedDeviceCard = deviceDetail
        let settingsHelp = UIButton(type: .system)
        settingsHelp.configuration = Self.action(title: Strings.text("连接帮助与诊断", "Connection help and diagnostics", "接続ヘルプと診断", "連線說明與診斷"), symbol: "questionmark.circle")
        settingsHelp.addTarget(self, action: #selector(showConnectionHelp), for: .touchUpInside)
        let archiveHint = Self.label("核验原件备份前，请在「连接设备」中连接 Android。", style: .footnote)
        archiveHint.textColor = .secondaryLabel
        let discover = settingsSwitch("自动搜索附近设备", isOn: autoDiscovery) { [weak self] enabled in
            UserDefaults.standard.set(enabled, forKey: "albumSync.autoDiscovery")
            if enabled { self?.startDiscovery() } else { self?.stopDiscovery() }
        }
        let awake = settingsSwitch("同步时保持屏幕常亮", isOn: keepAwake) { enabled in
            UserDefaults.standard.set(enabled, forKey: "albumSync.keepAwake")
        }
        var settingsFields: [UIView] = [discover, awake, settingsHelp, archiveHint, verifyArchives]
        if #available(iOS 16.2, *), NocturneTaskActivity.shipped {
            let activity = UISwitch.settingsToggle(isOn: NocturneTaskActivity.wants(.sync))
            activity.accessibilityLabel = "图库同步实时活动"
            activity.addAction(UIAction { [weak activity] _ in
                if let activity { NocturneTaskActivity.setEnabled(activity.isOn, for: .sync) }
            }, for: .valueChanged)
            let row = UIStackView(arrangedSubviews: [Self.label("图库同步实时活动", style: .body), activity])
            row.alignment = .center
            row.spacing = 12
            settingsFields.insert(row, at: 0)
        }
        let settings = Self.card(Strings.text("同步设置", "Sync settings", "同期設定", "同步設定"), fields: settingsFields)
        settingsCard = settings
        let stack = UIStackView(arrangedSubviews: [devices, pairingCard, connectionCard, deviceDetail, albumCard, start, connectionFeedback, settings, statusCard])
        stack.axis = .vertical; stack.spacing = 14
        let footer = makeSyncTabBar()
        view.addSubview(scroll); scroll.addSubview(stack); view.addSubview(footer)
        scroll.translatesAutoresizingMaskIntoConstraints = false; stack.translatesAutoresizingMaskIntoConstraints = false
        let preferredWidth = stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -36)
        preferredWidth.priority = .defaultHigh
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor),
            footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            footer.centerXAnchor.constraint(equalTo: view.safeAreaLayoutGuide.centerXAnchor),
            footer.leadingAnchor.constraint(greaterThanOrEqualTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 18),
            footer.trailingAnchor.constraint(lessThanOrEqualTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -18),
            footer.widthAnchor.constraint(lessThanOrEqualToConstant: 400),
            footer.heightAnchor.constraint(equalToConstant: 52),
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            stack.centerXAnchor.constraint(equalTo: scroll.contentLayoutGuide.centerXAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -18),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 620), stack.widthAnchor.constraint(lessThanOrEqualTo: scroll.frameLayoutGuide.widthAnchor, constant: -36),
            preferredWidth
        ])
        let footerClearance: CGFloat = 70
        scroll.contentInset.bottom = footerClearance
        scroll.verticalScrollIndicatorInsets.bottom = footerClearance
        loadTrustedDevices()
        if !trustedDevices.isEmpty {
            status.text = Strings.text("选择要同步的设备。", "Choose a device to sync.", "同期するデバイスを選択してください。", "選擇要同步的裝置。")
        } else {
            selectedTab = .pair
            status.text = "在 Android 打开「同步设备」，确保两台设备连接同一个局域网。"
        }
        switchDevicePage()
        NotificationCenter.default.addObserver(self, selector: #selector(albumDidEnterBackground),
                                               name: UIApplication.didEnterBackgroundNotification, object: nil)
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if previousTraitCollection?.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            layoutMetrics()
        }
        if let previousTraitCollection,
           traitCollection.hasDifferentColorAppearance(comparedTo: previousTraitCollection)
            || previousTraitCollection.preferredContentSizeCategory != traitCollection.preferredContentSizeCategory {
            renderedTab = nil
            refreshSyncTabs()
        }
    }

    private func configureMetrics() {
        byteFormatter.countStyle = .file
        metricsStack.axis = .vertical
        metricsStack.spacing = 10
        metricsStack.isHidden = true
        for (label, bar, heading) in [(outgoingSummary, outgoingProgress, "本机发送给对方"), (incomingSummary, incomingProgress, "本机从对方接收")] {
            label.text = heading + "：待核对"
            label.font = .preferredFont(forTextStyle: .subheadline)
            label.adjustsFontForContentSizeCategory = true
            label.numberOfLines = 0
            metricsStack.addArrangedSubview(label)
            let row = Self.meterRow(bar)
            metricsStack.addArrangedSubview(row)
            metricsStack.setCustomSpacing(16, after: row)
        }
        let captions = [
            Strings.text("已传输 / 本次待传", "Transferred / approved total", "転送済み / 承認済みの合計", "已傳輸 / 本次待傳"),
            Strings.text("相册原件总量", "Total originals", "アルバム原本の容量", "相簿原始檔總量"),
            Strings.text("当前速率", "Current rate", "現在の転送速度", "目前速率"),
            Strings.text("当前方向预计剩余", "Time left in this direction", "この方向の残り時間", "目前方向預計剩餘")
        ]
        for start in [0, 2] {
            let row = UIStackView()
            row.spacing = 8
            for caption in captions[start..<(start + 2)] {
                let label = Self.label(caption, style: .caption1)
                label.textColor = .secondaryLabel
                let value = Self.label("—", style: .subheadline)
                let font = UIFont.monospacedDigitSystemFont(ofSize: 15, weight: .semibold)
                value.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: font)
                let tile = UIStackView()
                Self.styleCard(tile, views: [label, value])
                tile.backgroundColor = .tertiarySystemGroupedBackground
                tile.layer.cornerRadius = 12
                tile.spacing = 3
                tile.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
                value.accessibilityLabel = caption
                label.isAccessibilityElement = false
                row.addArrangedSubview(tile)
                metricValues.append(value)
            }
            metricsRows.append(row)
            metricsStack.addArrangedSubview(row)
        }
        layoutMetrics()
    }

    private func layoutMetrics() {
        let vertical = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        for row in metricsRows {
            row.axis = vertical ? .vertical : .horizontal
            row.distribution = vertical ? .fill : .fillEqually
        }
    }

    private func clearTransferMetrics() {
        overallRow.isHidden = true
        syncProgress.progress = 0
        outgoingProgress.progress = 0
        incomingProgress.progress = 0
        sentBytes = 0; receivedBytes = 0
        approvedSend = 0; approvedReceive = 0
        preparation.isHidden = true
        metricsStack.isHidden = true
        outgoingSummary.text = "本机发送给对方：待核对"
        incomingSummary.text = "本机从对方接收：待核对"
    }

    private func showTransfer(_ update: AppleAlbumSession.TransferStatus) {
        if update.restarting { clearTransferMetrics() }
        if transferStatus.text != update.message { transferStatus.text = update.message }
        if let step = update.preparation, approvedSend + approvedReceive == 0 {
            preparation.isHidden = false
            preparation.text = [Strings.text("核验本机原件", "Verify local originals", "この端末の原本を検証", "核驗本機原件"), Strings.text("对方核对本机发送清单", "Peer checks outgoing items", "相手側で送信項目を照合", "對方核對本機傳送清單"), Strings.text("本机核对对方接收清单", "Check incoming items", "受信項目を照合", "本機核對接收清單"), Strings.text("双向测速", "Test both transfer directions", "双方向の速度を測定", "雙向測速"), Strings.text("等待双方确认", "Wait for both confirmations", "双方の確認を待つ", "等待雙方確認")].enumerated().map {
                ($0.offset < step ? "✓  " : $0.offset == step ? "●  " : "○  ") + $0.element
            }.joined(separator: "\n")
        }
        if let send = update.approvedSend, let receive = update.approvedReceive {
            approvedSend = send; approvedReceive = receive
            sentBytes = 0; receivedBytes = 0
            preparation.isHidden = true
            outgoingSummary.text = "本机发送给对方：0 / \(byteFormatter.string(fromByteCount: send))"
            incomingSummary.text = "本机从对方接收：0 / \(byteFormatter.string(fromByteCount: receive))"
            outgoingProgress.progress = 0; incomingProgress.progress = 0
            // Discard the completed verification fraction before the first payload callback.
            syncProgress.progress = 0
            overallRow.isHidden = send + receive == 0
            if send + receive > 0 {
                showMetricValues(["0 / " + byteFormatter.string(fromByteCount: send + receive), "—", "—", "—"])
            }
        }
        if #available(iOS 16.2, *), approvedSend + approvedReceive == 0, update.metrics == nil {
            let phases = ["核验本机", "核对发送", "核对接收", Strings.text("双向测速", "Test both transfer directions", "双方向の速度を測定", "雙向測速"), "等待确认"]
            let phase = update.preparation.flatMap { phases.indices.contains($0) ? phases[$0] : nil } ?? "核对原片"
            (syncActivity as? NocturneTaskActivity)?.update(phase: phase, percent: update.itemProgress.map { Int($0 * 100) })
        }
        func bytes(_ count: Int64) -> String {
            byteFormatter.string(fromByteCount: count)
        }
        guard let metrics = update.metrics else {
            if approvedSend + approvedReceive > 0 { return }
            if let capacity = update.inventory {
                showMetricValues(["—", bytes(capacity), "—", "—"])
            } else {
                metricsStack.isHidden = true
            }
            overallRow.isHidden = update.itemProgress == nil
            syncProgress.setProgress(update.itemProgress ?? 0, animated: false)
            return
        }
        let rate = metrics.bytesPerSecond.map { bytes($0) + "/s" } ?? "—"
        let time: String
        if let seconds = metrics.secondsRemaining {
            let duration = seconds < 60 ? seconds : ((seconds + 59) / 60) * 60
            durationFormatter.allowedUnits = duration < 60 ? [.second] : duration < 3600 ? [.minute] : [.hour, .minute]
            time = durationFormatter.string(from: TimeInterval(duration)) ?? "—"
        } else {
            time = "—"
        }
        if let direction = update.direction {
            let receiving = direction == .receiving
            let summary = receiving ? incomingSummary : outgoingSummary
            let title = receiving ? "本机从对方接收" : "本机发送给对方"
            let approved = receiving ? approvedReceive : approvedSend
            let (current, total) = metrics.cumulative(previous: receiving ? receivedBytes : sentBytes, approved: approved)
            let directionFraction = total > 0 ? Float(current) / Float(total) : 0
            let remaining = current == total ? "本方向已传输" : "预计剩余 \(time)"
            summary.text = "\(title)：\(bytes(current)) / \(bytes(total)) · \(remaining)"
            if receiving { receivedBytes = current; incomingProgress.progress = directionFraction }
            else { sentBytes = current; outgoingProgress.progress = directionFraction }
        }
        let overall = approvedSend + approvedReceive > 0 ? approvedSend + approvedReceive : metrics.total
        let done = min(overall, sentBytes + receivedBytes)
        showMetricValues(["\(bytes(done)) / \(bytes(overall))", metrics.inventory.map(bytes) ?? "—", rate, time])
        overallRow.isHidden = false
        let fraction = overall > 0 ? Double(done) / Double(overall) : 0
        backgroundLease?.progress(Float(0.05 + 0.95 * fraction))
        syncProgress.setProgress(Float(fraction), animated: false)
        if #available(iOS 16.2, *) {
            (syncActivity as? NocturneTaskActivity)?.update(phase: "传输中", percent: Int(fraction * 100),
                rate: metrics.bytesPerSecond, done: done, total: overall)
        }
    }

    private func showMetricValues(_ values: [String]) {
        for (label, value) in zip(metricValues, values) where label.text != value {
            label.text = value
            label.accessibilityValue = value
        }
        metricsStack.isHidden = false
    }

    private static func action(title: String, symbol: String, primary: Bool = false) -> UIButton.Configuration {
        var action: UIButton.Configuration
        if #available(iOS 26.0, *) {
            action = primary ? .prominentGlass() : .glass()
        } else {
            action = primary ? .filled() : .tinted()
        }
        action.title = title
        action.image = UIImage(systemName: symbol)
        action.imagePadding = 8
        action.cornerStyle = .capsule
        return action
    }

    private static func label(_ text: String, style: UIFont.TextStyle) -> UILabel {
        let label = UILabel()
        label.text = text
        label.textColor = .label
        label.font = .preferredFont(forTextStyle: style)
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        return label
    }

    private static func card(_ name: String, fields: [UIView]) -> UIStackView {
        let heading = label(name, style: .headline)
        heading.accessibilityTraits.insert(.header)
        let panel = UIStackView()
        styleCard(panel, views: [heading] + fields)
        return panel
    }

    private static func styleCard(_ card: UIStackView, views: [UIView]) {
        card.axis = .vertical
        card.spacing = 10
        card.isLayoutMarginsRelativeArrangement = true
        card.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 14, leading: 16, bottom: 14, trailing: 16)
        card.backgroundColor = .secondarySystemGroupedBackground
        card.layer.cornerRadius = 18
        card.layer.cornerCurve = .continuous
        for view in views { card.addArrangedSubview(view) }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        visibleForDiscovery = true
        startAutomaticDiscovery()
        if let peerID = initialResumePeer {
            initialResumePeer = nil
            selectedTab = .pair
            switchDevicePage()
            if let peer = trustedDevices.first(where: { $0.id == peerID }) {
                address.text = peer.address
                resumeDeviceAddress = peer.address
                verifiedPeerID = peerID
                selectedName = Self.displayName(peer.name)
                run()
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        visibleForDiscovery = false
        stopDiscovery()
    }

    @objc private func startAutomaticDiscovery() {
        if autoDiscovery { startDiscovery() }
    }

    private func startDiscovery() {
        guard visibleForDiscovery, UIApplication.shared.applicationState == .active,
              deviceBrowser == nil, localNetworkAvailable != false, storage.isUnlocked193, !storage.envelope.privateMode else { return }
        let browser = NetServiceBrowser()
        browser.delegate = self
        deviceBrowser = browser
        discoveryStatus.text = "正在搜索同一局域网中的 Android 设备…"
        browser.searchForServices(ofType: "_nocturne-sync._tcp.", inDomain: "local.")
        let deadline = DispatchWorkItem { [weak self, weak browser] in
            guard let self = self, let browser = browser, self.deviceBrowser === browser,
                  self.nearbyAddresses.isEmpty else { return }
            self.discoveryStatus.text = "暂未发现设备。请在 Android 打开「同步设备」，或手动填写局域网 IP。"
        }
        discoveryDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + 6, execute: deadline)
        // This DNS-SD record only signals presence. No application socket listens at the discard port.
        guard presenceService == nil else { return }
        let presence = NetService(domain: "local.", type: "_nocturne-ios._tcp.", name: "Nocturne Apple", port: 9)
        presenceService = presence
        presence.delegate = self; presence.publish()
    }

    @objc private func rescanDevices() {
        guard job == nil else { return }
        stopDiscovery()
        startDiscovery()
    }

    @objc private func showConnectionHelp() {
        let dialog = UIAlertController(title: Strings.text("连接帮助与诊断", "Connection help and diagnostics", "接続ヘルプと診断", "連線說明與診斷"),
            message: "本页支持 iPhone 或 iPad 与 Android 同步。两台 Apple 设备之间的直接发现和同步尚未接入。\n\n两台设备需连接同一局域网。在 Android 打开「同步设备」，并允许该 iPhone 同步普通图库。\n\n首次连接时在 iPhone 选择 Android，输入 Android 显示的六位码。已配对后使用「连接设备」，无需再次输入代码。\n\n找不到设备时，可使用 Android 页面显示的局域网 IP，并检查 iOS 设置中的「本地网络」权限。", preferredStyle: .alert)
        dialog.addAction(UIAlertAction(title: "打开系统设置", style: .default) { _ in
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        })
        dialog.addAction(UIAlertAction(title: Strings.text("上传同步诊断", "Upload sync diagnostics", "同期診断を送信", "上傳同步診斷"),
                                       style: .default) { [weak self] _ in
            guard let self else { return }
            CrashReports209.shared.presentAlbumSync(from: self)
        })
        if let diagnostic = PhotoAlbumSource.preparationDiagnostic {
            dialog.addAction(UIAlertAction(title: "复制最近一次原件读取诊断", style: .default) { _ in
                UIPasteboard.general.setItems([["public.plain-text": diagnostic]], options: [.localOnly: true])
            })
        }
        dialog.addAction(UIAlertAction(title: "关闭", style: .cancel))
        present(dialog, animated: true)
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        guard sender === presenceService else { return }
        discoveryStatus.text = "无法向 Android 广播本机。请检查 Nocturne 的「本地网络」权限，然后重新搜索。"
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard browser === deviceBrowser else { return }
        discoveryDeadline?.cancel()
        discoveryDeadline = nil
        browser.delegate = nil
        browser.stop()
        deviceBrowser = nil
        discoveryStatus.text = "自动搜索不可用。请检查 iOS 本地网络权限，或手动填写 Android 的局域网 IP。"
    }

    @objc private func stopDiscovery() {
        discoveryDeadline?.cancel()
        discoveryDeadline = nil
        deviceBrowser?.stop()
        deviceBrowser?.delegate = nil
        deviceBrowser = nil
        presenceService?.stop()
        presenceService = nil
        for service in resolvingDevices.values { service.stop(); service.delegate = nil }
        resolvingDevices.removeAll()
        nearbyAddresses.removeAll()
        refreshNearbyDevices()
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard browser === deviceBrowser, service.name.hasPrefix("Nocturne Android"),
              resolvingDevices[service.name] == nil, resolvingDevices.count < 16 else { return }
        resolvingDevices[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        guard browser === deviceBrowser else { return }
        let removed = resolvingDevices.removeValue(forKey: service.name)
        removed?.delegate = nil
        removed?.stop()
        nearbyAddresses.removeValue(forKey: service.name)
        refreshNearbyDevices()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        guard resolvingDevices[sender.name] === sender, sender.port == 48773,
              let ip = sender.addresses?.compactMap(Self.localIPv4).first else { return }
        nearbyAddresses[sender.name] = ip
        discoveryStatus.text = nil
        refreshNearbyDevices()
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        guard resolvingDevices[sender.name] === sender else { return }
        resolvingDevices.removeValue(forKey: sender.name)
    }

    private static func localIPv4(_ data: Data) -> String? {
        guard data.count == MemoryLayout<sockaddr_in>.size else { return nil }
        var address = sockaddr_in()
        _ = withUnsafeMutableBytes(of: &address) { data.copyBytes(to: $0) }
        guard address.sin_family == sa_family_t(AF_INET) else { return nil }
        let value = UInt32(bigEndian: address.sin_addr.s_addr)
        let first = value >> 24, second = value >> 16 & 255
        guard first == 10 || (first == 172 && (16...31).contains(second)) ||
              (first == 192 && second == 168) else { return nil }
        var host = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &address.sin_addr, &host, socklen_t(host.count)) != nil else { return nil }
        return String(cString: host)
    }

    private static func displayName(_ name: String) -> String {
        name.uppercased() == "2509FPN0BC" ? "Xiaomi 17 Pro Max" : name
    }

    private func refreshNearbyDevices() {
        let isPairing = selectedTab == .pair
        let trustedAddresses = Set(trustedDevices.map { $0.address })
        let devices = isPairing
            ? nearbyAddresses.map { (name: $0.key, address: $0.value, id: nil as String?) }.filter { !trustedAddresses.contains($0.address) }
            : trustedDevices.map { (name: $0.name, address: $0.address, id: Optional($0.id)) }
        let ordered = devices.sorted { ($0.name, $0.address, $0.id ?? "") < ($1.name, $1.address, $1.id ?? "") }
        let presentation = [isPairing ? "pair" : "connect"] + ordered.flatMap { [$0.name, $0.address, $0.id ?? ""] }
        guard renderedDevices != presentation else { return }
        renderedDevices = presentation
        for view in nearbyDevices.arrangedSubviews { nearbyDevices.removeArrangedSubview(view); view.removeFromSuperview() }
        if devices.isEmpty {
            nearbyDevices.addArrangedSubview(Self.label(isPairing ? "未发现待配对的新设备。" : "还没有已配对的设备。请先打开「配对设备」。", style: .footnote))
        }
        for (name, ip, peerID) in ordered {
            let label = Self.displayName(name)
            let button = UIButton(type: .system)
            button.configuration = Self.action(title: isPairing ? "配对" : "连接", symbol: isPairing ? "link" : "wifi")
            button.accessibilityLabel = (isPairing ? "配对 " : "连接 ") + label
            button.addAction(UIAction { [weak self] _ in
                guard let self = self, self.job == nil else { return }
                self.address.text = ip
                self.addressChanged()
                if isPairing { self.pair() } else { self.verifyStoredConnection(expectedPeerID: peerID) }
            }, for: .touchUpInside)
            nearbyDevices.addArrangedSubview(Self.card(label, fields: [Self.label(ip, style: .footnote), button]))
        }
    }

    deinit {
        localNetwork.cancel()
        NotificationCenter.default.removeObserver(self)
    }

    @objc private func close() {
        cancelActive()
        dismiss(animated: true)
    }

    @objc private func albumDidEnterBackground() {
        if backgroundLease == nil { cancelActive() }
    }

    @objc private func cancelActive() {
        job?.cancel()
        finishLiveSync("已暂停")
        if let pending = codeReply { codeReply = nil; pending.resume(returning: false) }
    }

    private func setBusy(_ running: Bool) {
        nearbyDevices.isUserInteractionEnabled = !running
        let controls: [UIControl] = [address, pairing, connectDevice, start, searchDevices, verifyArchives]
        controls.forEach { $0.isEnabled = !running }
        chooseAnother.isEnabled = !running
        navigationController?.isModalInPresentation = running
        navigationItem.leftBarButtonItem = running
            ? UIBarButtonItem(barButtonSystemItem: .cancel, target: self, action: #selector(cancelActive))
            : UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
        if !running {
            statusEpoch += 1
        }
    }

    private var enteredAddress: String { address.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    @objc private func invalidateConnection() {
        if verifiedAddress != nil {
            verifiedAddress = nil
            canReceiveOrdinaryLibrary = false
            if job == nil {
                if resumeDeviceAddress == nil {
                    selectedName = nil
                    verifiedPeerID = nil
                    address.text = nil
                    connectionStatus.text = "应用已切到后台。请重新选择设备。"
                } else {
                    transferStatus.text = "同步已暂停。恢复局域网后可继续同步。"
                }
            }
        }
        switchDevicePage()
    }

    private func loadTrustedDevices() {
        guard let lease = try? storage.resourceLease193(),
              let settings = try? AppleAlbumSession(storage: storage, lease: lease).settings() else { return }
        trustedDevices = settings.trustedPeers
    }

    private func toggleManualAddress() {
        guard job == nil, let manualOptions else { return }
        manualOptions.isHidden.toggle()
        if manualOptions.isHidden { view.endEditing(true) }
        else { address.becomeFirstResponder() }
        switchDevicePage()
    }

    @objc private func clearDevice() {
        guard job == nil else { return }
        selectedName = nil
        resumeDeviceAddress = nil
        verifiedPeerID = nil
        verifiedAddress = nil
        canReceiveOrdinaryLibrary = false
        address.text = nil
        connectionStatus.text = Strings.text("选择要同步的设备。", "Choose a device to sync.", "同期するデバイスを選択してください。", "選擇要同步的裝置。")
        switchDevicePage()
    }

    private func settingsSwitch(_ title: String, isOn: Bool, changed: @escaping (Bool) -> Void) -> UIView {
        let toggle = UISwitch.settingsToggle(isOn: isOn)
        toggle.accessibilityLabel = title
        toggle.addAction(UIAction { [weak toggle] _ in
            if let toggle { changed(toggle.isOn) }
        }, for: .valueChanged)
        let label = Self.label(title, style: .body)
        label.accessibilityElementsHidden = true
        let row = UIStackView(arrangedSubviews: [label, toggle])
        row.alignment = .center
        row.spacing = 12
        return row
    }

    private func makeSyncTabBar() -> UIView {
        let surface = NativeGlass193()
        surface.translatesAutoresizingMaskIntoConstraints = false
        syncTabs.translatesAutoresizingMaskIntoConstraints = false
        syncTabs.accessibilityIdentifier = "album-sync-tabs"
        let accent = Theme.accent(storage.state.settings.accentHex)
        syncTabs.selectedSegmentTintColor = accent.withAlphaComponent(0.16)
        for tab in SyncTab.allCases {
            syncTabs.insertSegment(withTitle: tab.title, at: tab.rawValue, animated: false)
        }
        syncTabs.addTarget(self, action: #selector(syncTabChanged), for: .valueChanged)
        surface.contentView.addSubview(syncTabs)
        let width = surface.widthAnchor.constraint(equalToConstant: 348)
        width.priority = .defaultHigh
        NSLayoutConstraint.activate([
            width,
            syncTabs.leadingAnchor.constraint(equalTo: surface.contentView.leadingAnchor, constant: 4),
            syncTabs.trailingAnchor.constraint(equalTo: surface.contentView.trailingAnchor, constant: -4),
            syncTabs.topAnchor.constraint(equalTo: surface.contentView.topAnchor, constant: 4),
            syncTabs.bottomAnchor.constraint(equalTo: surface.contentView.bottomAnchor, constant: -4)
        ])
        refreshSyncTabs()
        return surface
    }

    private func refreshSyncTabs() {
        guard syncTabs.numberOfSegments == SyncTab.allCases.count, renderedTab != selectedTab else { return }
        syncTabs.selectedSegmentIndex = selectedTab.rawValue
        let accent = Theme.accent(storage.state.settings.accentHex)
        let fontSize = min(13, UIFontMetrics(forTextStyle: .caption1).scaledValue(for: 11, compatibleWith: traitCollection))
        let font = UIFont.systemFont(ofSize: fontSize, weight: .semibold)
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 35))
        for tab in SyncTab.allCases {
            let color = (tab == selectedTab ? accent : UIColor.label).resolvedColor(with: traitCollection)
            let icon = UIImage(systemName: tab.symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
            let title = tab.title as NSString
            let fittedFont = UIFont.systemFont(ofSize: min(fontSize, fontSize * 60 / max(60, title.size(withAttributes: [.font: font]).width)), weight: .semibold)
            let attributes: [NSAttributedString.Key: Any] = [.font: fittedFont, .foregroundColor: color]
            let size = title.size(withAttributes: attributes)
            let badge = renderer.image { _ in
                if let icon {
                    let scale = min(18 / icon.size.width, 16 / icon.size.height)
                    let width = icon.size.width * scale
                    let height = icon.size.height * scale
                    icon.withTintColor(color, renderingMode: .alwaysOriginal).draw(in:
                        CGRect(x: (64 - width) / 2, y: 1 + (16 - height) / 2, width: width, height: height))
                }
                title.draw(at: CGPoint(x: (64 - size.width) / 2, y: 20), withAttributes: attributes)
            }.withRenderingMode(.alwaysOriginal)
            badge.accessibilityLabel = tab.title
            syncTabs.setImage(badge, forSegmentAt: tab.rawValue)
        }
        renderedTab = selectedTab
    }

    @objc private func syncTabChanged() {
        guard let tab = SyncTab(rawValue: syncTabs.selectedSegmentIndex), selectedTab != tab else { return }
        selectedTab = tab
        if tab != .pair { view.endEditing(true) }
        switchDevicePage()
        scroll.setContentOffset(.zero, animated: false)
        if tab == .pair && job == nil { startAutomaticDiscovery() }
    }

    @objc private func switchDevicePage() {
        let pairingPage = selectedTab == .pair
        let hasSelection = selectedName != nil
        let manual = manualOptions?.isHidden == false
        let connected = verifiedAddress != nil && verifiedAddress == enteredAddress && canReceiveOrdinaryLibrary
        let canResume = resumeDeviceAddress != nil && resumeDeviceAddress == enteredAddress && verifiedPeerID != nil
        let showingSettings = selectedTab == .settings
        let showingTransfer = selectedTab == .transfer
        let showingConnection = selectedTab == .connect || pairingPage
        let choosingDevice = pairingPage || !hasSelection
        settingsCard?.isHidden = !showingSettings
        refreshSyncTabs()
        statusCard.isHidden = !showingTransfer
        connectionStatusCard?.isHidden = !showingConnection
        deviceOptions?.isHidden = !showingConnection || !choosingDevice
        pairingTools?.isHidden = !pairingPage
        if !pairingPage { manualOptions?.isHidden = true }
        selectedDeviceCard?.isHidden = selectedTab != .connect || choosingDevice
        selectedDevice.text = selectedName
        pairingOptions?.isHidden = !pairingPage || !manual
        connectionOptions?.isHidden = true
        syncOptions?.isHidden = selectedTab != .connect || choosingDevice || (!connected && !canResume)
        start.isHidden = selectedTab != .connect || choosingDevice || (!connected && !canResume)
        verifyArchives.isEnabled = connected && job == nil
        start.configuration?.title = canResume ? Strings.text("重新核对", "Review again", "再確認", "重新核對") : Strings.text("核对并预估", "Review and estimate", "確認して見積もる", "核對並估算")
        refreshNearbyDevices()
    }

    @objc private func addressChanged() {
        if verifiedAddress != enteredAddress {
            verifiedAddress = nil
            canReceiveOrdinaryLibrary = false
        }
        switchDevicePage()
    }

    @objc private func verifyConnection() { verifyStoredConnection(expectedPeerID: nil) }

    private func verifyStoredConnection(expectedPeerID: String?) {
        guard localNetworkAvailable != false else { return }
        view.endEditing(true)
        let entered = enteredAddress
        verifiedAddress = nil
        canReceiveOrdinaryLibrary = false
        switchDevicePage()
        task {
            let session = AppleAlbumSession(storage: self.storage, lease: try self.storage.resourceLease193())
            var settings = try session.settings()
            self.status.text = Strings.text("正在核对 Android 身份…", "Checking the Android device identity…", "Android デバイスの識別情報を確認中…", "正在核對 Android 裝置身分…")
            let endpoint: (String, AppleSyncTransport.Identity)
            if let expectedPeerID {
                guard let stored = settings.trustedPeers.first(where: { $0.id == expectedPeerID }) else {
                    throw AppleSyncTransport.Failure.rejected("pair-required")
                }
                endpoint = try await self.refreshEndpoint(for: stored)
            } else {
                endpoint = (entered, try await AppleSyncTransport.probe(address: entered))
            }
            let (ip, remote) = endpoint
            guard let stored = settings.trustedPeers.first(where: { $0.id == remote.id }) else {
                throw AppleSyncTransport.Failure.rejected("pair-required")
            }
            guard remote.pin == stored.pin else { throw AppleSyncTransport.Failure.changedPeer }
            let peer = try stored.connect(address: ip)
            try await AppleAlbumSession.verify(peer: peer, local: session.local(settings),
                                               confirmedScope: remote.supportsAlbumConnection)
            try Task.checkCancellation()
            settings.remember(AppleAlbumSession.StoredPeer(peer, trusted: true))
            try session.save(settings)
            self.selectedTab = .connect
            self.selectedName = Self.displayName(remote.name)
            self.verifiedPeerID = remote.id
            self.loadTrustedDevices()
            self.address.text = ip
            self.verifiedAddress = ip
            self.canReceiveOrdinaryLibrary = remote.supportsOrdinaryLibrary
            self.status.text = remote.supportsOrdinaryLibrary
                ? "已连接 \(remote.name)。可以开始双向同步全部项目。"
                : "已连接，但 Android 版本不支持整库同步。请先更新 Android。"
            self.switchDevicePage()
        }
    }

    private func refreshEndpoint(for peer: AppleAlbumSession.StoredPeer) async throws -> (String, AppleSyncTransport.Identity) {
        startDiscovery()
        var tried = Set<String>()
        let deadline = DispatchTime.now() + 6
        repeat {
            try Task.checkCancellation()
            let candidates = Set(nearbyAddresses.values).union([peer.address]).subtracting(tried)
            tried.formUnion(candidates)
            let pin = peer.pin, id = peer.id
            let match = await withTaskGroup(of: (String, AppleSyncTransport.Identity)?.self,
                                            returning: (String, AppleSyncTransport.Identity)?.self) { group in
                for ip in candidates {
                    group.addTask {
                        guard let identity = try? await AppleSyncTransport.probe(address: ip, pin: pin, timeout: 2),
                              identity.id == id else { return nil }
                        return (ip, identity)
                    }
                }
                for await candidate in group {
                    if let candidate {
                        group.cancelAll()
                        return candidate
                    }
                }
                return nil
            }
            if let match { return match }
            try await Task.sleep(nanoseconds: 300_000_000)
        } while DispatchTime.now() < deadline
        throw AppleSyncTransport.Failure.timeout
    }

    @objc private func pair() {
        guard localNetworkAvailable != false else { return }
        view.endEditing(true)
        let ip = address.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        enteredWrongCode = false
        task {
            let session = AppleAlbumSession(storage: self.storage, lease: try self.storage.resourceLease193())
            var settings = try session.settings()
            self.pairingStep = "连接 Android（TCP / TLS）"
            self.status.text = Strings.text("正在连接 Android…", "Connecting to Android…", "Android に接続中…", "正在連線到 Android…")
            let remote = try await AppleSyncTransport.probe(address: ip, onSecureConnection: {
                self.pairingStep = "读取 Android 设备身份"
                self.status.text = Strings.text("安全连接已建立，正在读取设备身份…", "Secure connection established. Reading device identity…", "安全な接続が確立されました。デバイスを確認中…", "安全連線已建立，正在讀取裝置身分…")
            })
            self.pairingStep = "等待 Android 显示六位码"
            self.status.text = Strings.text("设备身份已核对，正在请求配对码…", "Device identity verified. Requesting a pairing code…", "デバイスを確認しました。ペアリングコードを要求中…", "裝置身分已核對，正在要求配對碼…")
            let local = try session.local(settings)
            let peer = try await AppleSyncTransport.pair(address: ip, remote: remote, local: local, confirm: { name, code in
                await self.enterCode(name: name, expected: code)
            }, store: { peer, trusted in
                if trusted {
                    settings.remember(AppleAlbumSession.StoredPeer(peer, trusted: true))
                    try session.save(settings)
                }
            })
            self.verifiedAddress = nil
            self.loadTrustedDevices()
            self.selectedTab = .connect
            self.switchDevicePage()
            self.status.text = "已配对 \(peer.identity.name)。请在设备列表中选择它。"
        }
    }

    private func enterCode(name: String, expected: String) async -> Bool {
        await withCheckedContinuation { reply in
            codeReply = reply
            let dialog = UIAlertController(title: "输入同步连接码", message: "请输入 \(name) 上显示的六位数字。",
                                           preferredStyle: .alert)
            pairingStep = "确认六位码并保存配对"
            status.text = Strings.text("等待确认配对码。", "Waiting for pairing code confirmation.", "ペアリングコードの確認を待っています。", "等待確認配對碼。")
            dialog.addTextField {
                $0.keyboardType = .numberPad
                $0.textContentType = .oneTimeCode
                $0.font = .monospacedDigitSystemFont(ofSize: 21, weight: .medium)
                $0.textAlignment = .center
                $0.placeholder = "000000"
                $0.accessibilityLabel = "六位配对码"
            }
            dialog.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in self?.replyToCode(false) })
            let connect = UIAlertAction(title: "连接", style: .default) { [weak self, weak dialog] _ in
                let actual = dialog?.textFields?.first?.text ?? ""
                self?.enteredWrongCode = actual != expected
                self?.replyToCode(actual == expected)
            }
            connect.isEnabled = false
            if let field = dialog.textFields?.first {
                field.addAction(UIAction { [weak field, weak connect] _ in
                    let bytes = (field?.text ?? "").utf8
                    connect?.isEnabled = bytes.count == 6 && bytes.allSatisfy { (48...57).contains($0) }
                }, for: .editingChanged)
            }
            dialog.addAction(connect)
            dialog.preferredAction = connect
            present(dialog, animated: true)
        }
    }

    @MainActor private func confirmPreview(_ report: AppleSyncPreviewReport) async -> Bool {
        while UIApplication.shared.applicationState != .active {
            do { try await Task.sleep(nanoseconds: 250_000_000) }
            catch { return false }
        }
        guard viewIfLoaded?.window != nil, presentedViewController == nil, !Task.isCancelled else { return false }
        return await withCheckedContinuation { reply in
            codeReply = reply
            let navigation = Self.makePreviewConfirmation(report) { [weak self] accepted in
                self?.replyToCode(accepted)
            }
            present(navigation, animated: true)
        }
    }

    static func makePreviewConfirmation(_ report: AppleSyncPreviewReport,
                                        onDecision: @escaping (Bool) -> Void) -> UINavigationController {
        let controller = UIViewController()
        controller.view.backgroundColor = .systemGroupedBackground
        let navigation = UINavigationController(rootViewController: controller)
        navigation.isModalInPresentation = true
        controller.title = Strings.text("确认相册同步", "Confirm photo sync", "写真の同期を確認", "確認相簿同步")
        let scroll = UIScrollView()
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = 16
        let footer = UIStackView()
        footer.axis = .vertical
        footer.spacing = 8
        footer.translatesAutoresizingMaskIntoConstraints = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.translatesAutoresizingMaskIntoConstraints = false
        stack.translatesAutoresizingMaskIntoConstraints = false
        controller.view.addSubview(scroll)
        controller.view.addSubview(footer)
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -8),
            footer.leadingAnchor.constraint(equalTo: scroll.frameLayoutGuide.leadingAnchor, constant: 20),
            footer.trailingAnchor.constraint(equalTo: scroll.frameLayoutGuide.trailingAnchor, constant: -20),
            footer.bottomAnchor.constraint(equalTo: controller.view.safeAreaLayoutGuide.bottomAnchor, constant: -8),
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 20),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -20),
            stack.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor, constant: -40)
        ])
        let sections = report.summary.components(separatedBy: "\n\n")
        for (index, icon) in ["arrow.up.circle.fill", "arrow.down.circle.fill"].enumerated() where sections.indices.contains(index) {
            let name = index == 0 ? "发送到 Android" : "接收到 iPhone"
            let heading = Self.label(name, style: .headline)
            let image = UIImageView(image: UIImage(systemName: icon))
            image.tintColor = .systemBlue
            image.setContentHuggingPriority(.required, for: .horizontal)
            let row = UIStackView(arrangedSubviews: [image, heading])
            row.spacing = 8
            let contents = String(sections[index].dropFirst("【发送】".count))
            let card = UIStackView()
            let totals = index == 0 ? report.outgoing : report.incoming
            let source = index == 0 ? report.source : nil
            let groups = Dictionary(grouping: totals.details, by: \.category)
            let buttons = MobileAlbumTransfer.PreviewCategory.allCases.filter { $0 != .delete }.map { category -> UIButton in
                let items = groups[category] ?? []
                let total: Int
                switch category {
                case .matched: total = totals.duplicates
                case .pending: total = totals.pending
                case .review: total = totals.deferred
                case .delete: total = 0
                }
                var config = UIButton.Configuration.tinted()
                config.title = "\(category.title) · \(total) 项"
                config.image = UIImage(systemName: "chevron.right")
                config.imagePlacement = .trailing
                config.imagePadding = 8
                let button = UIButton(configuration: config)
                button.contentHorizontalAlignment = .leading
                button.isEnabled = total > 0
                button.addAction(UIAction { [weak navigation] _ in
                    navigation?.pushViewController(AppleSyncPreviewItemsController(
                        category: category, items: items, unavailable: max(0, total - items.count),
                        source: source, thumbnails: totals.thumbnails
                    ), animated: true)
                }, for: .touchUpInside)
                return button
            }
            Self.styleCard(card, views: [row, Self.label(contents, style: .body)] + buttons)
            stack.addArrangedSubview(card)
        }
        if sections.count > 2 { stack.addArrangedSubview(Self.label(sections[2], style: .footnote)) }
        if !report.deletions.isEmpty {
            let card = UIStackView()
            var config = UIButton.Configuration.tinted()
            config.title = "查看本机待删除 · \(report.deletions.count) 项"
            config.image = UIImage(systemName: "trash")
            config.imagePadding = 8
            let button = UIButton(configuration: config)
            button.addAction(UIAction { [weak navigation] _ in
                navigation?.pushViewController(AppleSyncPreviewItemsController(
                    category: .delete, items: report.deletions, unavailable: 0, source: report.source
                ), animated: true)
            }, for: .touchUpInside)
            Self.styleCard(card, views: [
                Self.label("同步删除", style: .headline),
                Self.label("这些原件已在其他设备删除。继续后，系统照片会询问是否删除本机副本。", style: .body),
                button
            ])
            stack.addArrangedSubview(card)
        }
        let approveTitle = report.deletions.isEmpty
            ? Strings.text("同意同步", "Approve sync", "同期を承認", "同意同步")
            : Strings.text("同意同步并删除", "Approve sync and deletion", "同期と削除を承認", "同意同步並刪除")
        let cancelTitle = Strings.text("取消", "Cancel", "キャンセル", "取消")
        for (title, icon, accepted) in [(approveTitle, "arrow.left.arrow.right", true), (cancelTitle, "xmark", false)] {
            var config = accepted ? UIButton.Configuration.filled() : UIButton.Configuration.tinted()
            config.title = title
            config.image = UIImage(systemName: icon)
            config.imagePadding = 8
            let button = UIButton(configuration: config)
            button.addAction(UIAction { [weak navigation] _ in
                navigation?.dismiss(animated: true) { onDecision(accepted) }
            }, for: .touchUpInside)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            footer.addArrangedSubview(button)
        }
        return navigation
    }

    private func replyToCode(_ accepted: Bool) {
        if let reply = codeReply { codeReply = nil; reply.resume(returning: accepted) }
    }

    @objc private func checkAndroidArchives() {
        let ip = enteredAddress
        guard verifiedAddress == ip, canReceiveOrdinaryLibrary, let peerID = verifiedPeerID else {
            connectionStatus.text = "请先连接装有 Nocturne 的已配对 Android 设备。"
            return
        }
        task(keepsScreenAwake: true, presentsTransfer: true) {
            let lease = try self.storage.resourceLease193()
            let session = AppleAlbumSession(storage: self.storage, lease: lease)
            let settings = try session.settings()
            guard let paired = settings.trustedPeers.first(where: { $0.id == peerID }) else {
                throw AppleSyncTransport.Failure.authentication
            }
            self.status.text = "正在盘点本机归档…"
            let archive = XiaomiOriginalArchive(storage: self.storage, lease: lease)
            let audit = try await Task.detached(priority: .utility) { try archive.androidAudit() }.value
            try Task.checkCancellation()
            guard audit.archiveCount > 0 else {
                self.status.text = "当前图库没有待核验的归档。"
                return
            }
            let statusEpoch = self.statusEpoch
            try await session.verifyArchiveBackups(peer: paired.connect(address: ip), local: session.local(settings), audit: audit) { [weak self] update in
                DispatchQueue.main.async {
                    guard let self, self.statusEpoch == statusEpoch else { return }
                    self.showTransfer(update)
                }
            }
            try Task.checkCancellation()
            let matched = audit.matches.count
            let unmatched = audit.archiveCount - matched
            let size = ByteCountFormatter.string(fromByteCount: audit.matchedBytes, countStyle: .file)
            let report = "Android 已核验 \(matched) 份 · 约 \(size)\n保留未匹配归档 \(unmatched) 份。"
            self.status.text = report
            guard matched > 0, await self.confirmArchiveDeletion(report, device: paired.name) else { return }
            try Task.checkCancellation()
            let result = try await archive.releaseAndroidMatchesInBackground(audit)
            let released = result.amounts[.released]
            let bytes = ByteCountFormatter.string(fromByteCount: released?.bytes ?? 0, countStyle: .file)
            let left = audit.archiveCount - (released?.count ?? 0)
            self.status.text = "已释放 \(released?.count ?? 0) 份 · \(bytes)。本次未释放 \(left) 份。"
        }
    }

    private func confirmArchiveDeletion(_ report: String, device: String) async -> Bool {
        guard viewIfLoaded?.window != nil, presentedViewController == nil, !Task.isCancelled else { return false }
        return await withCheckedContinuation { reply in
            codeReply = reply
            let alert = UIAlertController(title: "释放 iPhone 上已核验的归档？",
                message: report + "\n\n释放后，Android 原件将保留在「\(device)」。请保留该设备上的原件或另行备份。",
                preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { [weak self] _ in self?.replyToCode(false) })
            alert.addAction(UIAlertAction(title: "释放已核验归档", style: .destructive) { [weak self] _ in self?.replyToCode(true) })
            present(alert, animated: true)
        }
    }

    @objc private func run() {
        view.endEditing(true)
        let ip = address.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard localNetworkAvailable != false else { return }
        let resume = resumeDeviceAddress == ip && verifiedPeerID != nil
        guard resume || (verifiedAddress == ip && canReceiveOrdinaryLibrary) else {
            connectionStatus.text = Strings.text("请先连接支持整库同步的设备。", "Connect to a device that supports library sync.", "ライブラリ同期に対応したデバイスに接続してください。", "請先連線到支援整個圖庫同步的裝置。")
            return
        }
        task(keepsScreenAwake: true, presentsTransfer: true, reconnecting: resume) {
            let lease = try self.storage.resourceLease193()
            let session = AppleAlbumSession(storage: self.storage, lease: lease)
            var settings = try session.settings()
            guard let paired = settings.trustedPeers.first(where: { $0.id == self.verifiedPeerID }) else { throw AppleSyncTransport.Failure.authentication }
            let endpoint: String
            if resume {
                self.status.text = "正在查找已配对设备的当前地址…"
                endpoint = (try await self.refreshEndpoint(for: paired)).0
            } else {
                endpoint = ip
            }
            let peer = try paired.connect(address: endpoint)
            let authorization = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            guard authorization == .authorized else {
                self.status.text = Strings.text("整库同步需要完整照片权限。请在 iOS 设置中允许 Nocturne 访问全部照片。", "Library sync requires full Photos access. In iOS Settings, allow Nocturne to access all photos.", "ライブラリ同期には写真へのフルアクセスが必要です。iOS の設定で Nocturne にすべての写真へのアクセスを許可してください。", "同步整個圖庫需要完整照片權限。請在 iOS 設定允許 Nocturne 取用所有照片。")
                return
            }
            try Task.checkCancellation()
            try InterruptedAlbumSync.save(paired.id, in: self.storage, lease: lease)
            self.selectedTab = .transfer
            self.switchDevicePage()
            self.address.text = endpoint
            self.resumeDeviceAddress = endpoint
            let statusEpoch = self.statusEpoch
            if #available(iOS 16.2, *) {
                let activity = NocturneTaskActivity(.sync)
                self.syncActivity = activity
                activity.start("核对原片")
            }
            self.status.text = try await session.transfer(peer: peer, local: session.local(settings), album: .all,
                sendTo: "Nocturne", receiveFrom: nil, receiveAllAndroid: true,
                allowICloud: true, approvePreview: { [weak self] report in
                    guard let self else { return false }
                    return await self.confirmPreview(report)
                }) { [weak self] update in
                    DispatchQueue.main.async {
                        guard let self = self, self.statusEpoch == statusEpoch else { return }
                        self.showTransfer(update)
                    }
                }
            settings.remember(AppleAlbumSession.StoredPeer(peer, trusted: true))
            try session.save(settings)
            try InterruptedAlbumSync.save(nil, in: self.storage, lease: lease)
            self.resumeDeviceAddress = nil
            self.verifiedAddress = endpoint
            self.canReceiveOrdinaryLibrary = true
            self.loadTrustedDevices()
        }
    }

    private func task(keepsScreenAwake requestedWake: Bool = false, presentsTransfer: Bool = false, reconnecting: Bool = false,
                      _ action: @escaping () async throws -> Void) {
        guard job == nil else { return }
        reportsTransfer = presentsTransfer
        if presentsTransfer {
            clearTransferMetrics()
            transferStatus.text = Strings.text("正在准备…", "Preparing…", "準備中…", "正在準備…")
            selectedTab = reconnecting ? .pair : .transfer
            switchDevicePage()
            scroll.setContentOffset(.zero, animated: false)
            backgroundLease = AlbumSyncBackground.begin { [weak self] in self?.cancelActive() }
        }
        let keepsScreenAwake = requestedWake && keepAwake
        setBusy(true)
        if keepsScreenAwake {
            if Self.wakeLeases == 0 { Self.previousIdleTimer = UIApplication.shared.isIdleTimerDisabled }
            Self.wakeLeases += 1
            UIApplication.shared.isIdleTimerDisabled = true
        }
        job = Task {
            var finished = false
            defer {
                if let lease = self.backgroundLease {
                    self.backgroundLease = nil
                    AlbumSyncBackground.end(lease, succeeded: finished)
                }
                if keepsScreenAwake {
                    Self.wakeLeases -= 1
                    if Self.wakeLeases == 0 { UIApplication.shared.isIdleTimerDisabled = Self.previousIdleTimer }
                }
                self.job = nil
                self.pairingStep = nil
                self.setBusy(false)
                self.switchDevicePage()
            }
            do {
                try await action()
                finished = !Task.isCancelled
                self.finishLiveSync(Task.isCancelled ? "已暂停" : "已完成", complete: !Task.isCancelled)
            } catch {
                self.finishLiveSync(Task.isCancelled ? "已暂停" : "未完成")
                self.show(error)
            }
        }
    }

    private func finishLiveSync(_ phase: String, complete: Bool = false) {
        if #available(iOS 16.2, *) { (syncActivity as? NocturneTaskActivity)?.end(phase, complete: complete) }
        syncActivity = nil
    }

    private func show(_ error: Error) {
        if let step = pairingStep {
            let reason: String?
            switch error {
            case AppleSyncTransport.Failure.closed: reason = "连接被对方或网络关闭"
            case AppleSyncTransport.Failure.timeout: reason = "连接超时"
            case AppleSyncTransport.Failure.malformed: reason = "收到的协议响应无法解析"
            case AppleSyncTransport.Failure.certificate: reason = "证书或设备指纹未通过校验"
            default: reason = nil
            }
            if let reason = reason {
                status.text = "\(step)失败：\(reason)。"
                return
            }
        }
        if let step = pairingStep, let network = error as? NWError {
            switch network {
            case .posix(let code):
                status.text = "\(step)失败（网络错误 \(code.rawValue)）。在 iPhone 的 Wi‑Fi 详情核对路由器地址，并与 Android 热点地址比较。"
            case .tls(let code):
                status.text = "已到达安全握手阶段，但 TLS 未完成（\(code)）。"
            case .dns(let code):
                status.text = "配对地址解析失败（\(code)）。"
            @unknown default:
                status.text = Strings.text("配对网络连接失败。", "Could not connect to pair the devices.", "ペアリング時の接続に失敗しました。", "配對網路連線失敗。")
            }
            return
        }
        switch error {
        case AppleSyncTransport.Failure.address: status.text = Strings.text("请输入同一局域网内 Android 的 IP 地址。", "Enter the Android device's IP address on this network.", "同じ LAN 上にある Android の IP アドレスを入力してください。", "請輸入同一區域網路內 Android 的 IP 位址。")
        case AppleSyncTransport.Failure.certificate:
            verifiedAddress = nil
            switchDevicePage()
            status.text = "已找到设备，但无法验证其连接证书。请检查两端日期与时间是否自动同步，并确认 Android 使用最新版本。"
        case AppleSyncTransport.Failure.identityMismatch("local-id"):
            status.text = "本机与 Android 的设备标识冲突，配对已停止。"
        case AppleSyncTransport.Failure.identityMismatch("challenge"):
            status.text = "配对握手返回的身份与刚发现的 Android 不一致，或挑战数据不完整。"
        case AppleSyncTransport.Failure.identityMismatch("result"):
            status.text = "Android 返回的配对结果身份不匹配或缺少凭证。"
        case AppleSyncTransport.Failure.changedPeer:
            verifiedAddress = nil
            switchDevicePage()
            status.text = "保存的 Android 证书指纹与当前设备不一致。确认是该设备后，从它的卡片重新配对。"
        case AppleSyncTransport.Failure.authentication:
            verifiedAddress = nil
            canReceiveOrdinaryLibrary = false
            switchDevicePage()
            status.text = "配对凭证未通过验证。请到「配对设备」重新核对六位码。"
        case AppleSyncTransport.Failure.rejected("pair-busy"): status.text = "Android 正在处理另一次配对，请结束那次配对再试。"
        case AppleSyncTransport.Failure.rejected("pair-rate"): status.text = "Android 已限制短时间内的配对尝试，请等五分钟再试。"
        case AppleSyncTransport.Failure.rejected("pair-identity"): status.text = "Android 拒绝了配对身份或配对记录已满。"
        case AppleSyncTransport.Failure.rejected("pair-challenge"): status.text = "Android 拒绝了本次配对校验。"
        case AppleSyncTransport.Failure.rejected("pair-declined"): status.text = "Android 未确认此次配对。"
        case AppleSyncTransport.Failure.rejected("pair-timeout"): status.text = "Android 等待配对响应超时。"
        case AppleSyncTransport.Failure.rejected("pair-failed"): status.text = "Android 已收到请求，但无法完成配对。"
        case AppleSyncTransport.Failure.rejected("pair-required"): status.text = "这台设备尚未配对。请在「配对设备」中点这台设备的卡片。"
        case AppleSyncTransport.Failure.rejected("not-android"): status.text = "此地址回应的不是 Android 设备。请检查设备列表或 Android 上显示的地址。"
        case AppleSyncTransport.Failure.rejected("android-all-version"): status.text = "当前 Android 版本不支持发送全部图库。请先更新 Android。"
        case AppleSyncTransport.Failure.rejected("album-version"): status.text = "已找到 Android，但该版本不支持跨平台相册同步。请先升级 Android 客户端。"
        case AppleSyncTransport.Failure.declined where enteredWrongCode:
            enteredWrongCode = false
            status.text = "配对码不一致。请重新配对，并输入 Android 当前显示的六位码。"
        case AppleSyncTransport.Failure.declined, MediaError193.cancelled, is CancellationError:
            status.text = "已取消。再次同步时会先核对已接收原片。"
        case AppleSyncTransport.Failure.rejected("album-preview-required"):
            status.text = "对端不支持先核对再确认。请更新 Android 后重试；没有发送原件。"
        case AppleSyncTransport.Failure.rejected("album-plan-changed"):
            status.text = "相册内容已变化。请重新核对后确认。"
        case let failure as AppleAlbumSession.TransferFailure:
            switch failure.cause {
            case AppleSyncTransport.Failure.receiver("album-error-publish1"):
                CrashReports209.shared.recordAlbumSync(.peerPublish)
            case AppleSyncTransport.Failure.receiver("album-error-verify1"),
                 AppleSyncTransport.Failure.receiver("album-error-receipt1"):
                CrashReports209.shared.recordAlbumSync(.peerVerify)
            default:
                CrashReports209.shared.recordAlbumSync(.transfer)
            }
            let retry = AppleAlbumSession.canReconnect(failure)
            if retry { start.configuration?.title = Strings.text("重新核对", "Review again", "再確認", "重新核對") }
            status.text = "\(failure.stage)失败：\(failure.reason)。" +
                (retry ? "网络恢复后可继续，已写入的原件会先核对。" : "请检查这一步后再试。")
        case let failure where AppleAlbumSession.canReconnect(failure) && resumeDeviceAddress == nil:
            status.text = "无法连接 Android。请确认两台设备在同一局域网、iOS 已允许本地网络，并在 Android 打开「同步设备」。"
        case let failure where AppleAlbumSession.canReconnect(failure):
            start.configuration?.title = Strings.text("重新核对", "Review again", "再確認", "重新核對")
            status.text = "连接中断。重新连接同一局域网后，可继续核对并传输剩余原片。"
        case AppleSyncTransport.Failure.rejected("busy"): status.text = "Android 正在处理其他同步，请稍后重试。"
        case AppleSyncTransport.Failure.rejected("mode173"), AppleSyncTransport.Failure.rejected("consent173"):
            status.text = "请在 Android 的「同步设备」中允许同步普通图库。"
        case let error as PhotoSyncLibrary.CreatedButUnverified:
            status.text = "系统相册已接收一项，验证未通过。再次同步会先核对原记录。\(error.underlying.localizedDescription)"
        default: status.text = "同步未完成。\(error.localizedDescription)"
        }
    }
}

/// Destructive actions are always scoped to the albums and originals selected on this device.
private final class AppleSyncPreviewItemsController: UITableViewController {
    private typealias Item = MobileAlbumTransfer.PreviewItem

    private let category: MobileAlbumTransfer.PreviewCategory
    private let items: [Item]
    private let unavailable: Int
    private let source: PhotoAlbumSource?
    private let thumbnails: [String: Data]
    private let images = PHCachingImageManager()
    private var reviewed = Set<Int>()
    private var dragStart: Int?

    override func viewDidLoad() {
        super.viewDidLoad()
        tableView.register(AppleAlbumAssetCell.self, forCellReuseIdentifier: "sync-item")
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 68
        guard category == .review else { return }
        tableView.allowsMultipleSelectionDuringEditing = true
        navigationItem.rightBarButtonItem = UIBarButtonItem(
            title: "选择", primaryAction: UIAction { [weak self] _ in self?.toggleSelection() })
        tableView.addGestureRecognizer(UILongPressGestureRecognizer(target: self, action: #selector(selectByDrag(_:))))
    }

    private func toggleSelection() {
        if tableView.isEditing {
            reviewed.formUnion((tableView.indexPathsForSelectedRows ?? []).map(\.row))
            tableView.setEditing(false, animated: true)
            tableView.reloadData()
        } else {
            tableView.setEditing(true, animated: true)
        }
        navigationItem.rightBarButtonItem?.title = tableView.isEditing ? "标为已查看" : "选择"
    }

    @objc private func selectByDrag(_ gesture: UILongPressGestureRecognizer) {
        if gesture.state == .ended || gesture.state == .cancelled || gesture.state == .failed {
            dragStart = nil
            return
        }
        let location = gesture.location(in: tableView)
        guard let index = tableView.indexPathForRow(at: location) else { return }
        if gesture.state == .began {
            if !tableView.isEditing { toggleSelection() }
            dragStart = index.row
        }
        guard let dragStart, gesture.state == .began || gesture.state == .changed else { return }
        let lower = min(dragStart, index.row)
        let upper = max(dragStart, index.row)
        for row in lower...upper {
            tableView.selectRow(at: IndexPath(row: row, section: 0), animated: false, scrollPosition: .none)
        }
        if location.y > tableView.bounds.maxY - 36 {
            let limit = max(0, tableView.contentSize.height - tableView.bounds.height + tableView.adjustedContentInset.bottom)
            tableView.setContentOffset(CGPoint(x: 0, y: min(limit, tableView.contentOffset.y + 24)), animated: false)
        }
    }

    init(category: MobileAlbumTransfer.PreviewCategory, items: [MobileAlbumTransfer.PreviewItem],
         unavailable: Int, source: PhotoAlbumSource?, thumbnails: [String: Data] = [:]) {
        self.category = category
        self.items = items
        self.unavailable = unavailable
        self.source = source
        self.thumbnails = thumbnails
        super.init(style: .insetGrouped)
        title = category.title
    }

    required init?(coder: NSCoder) { nil }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { items.count }

    override func tableView(_ tableView: UITableView, titleForFooterInSection section: Int) -> String? {
        let missing = unavailable > 0 ? "\(unavailable) 项暂时没有可用的逐项记录。" : ""
        if category == .review {
            return [missing, "标为已查看只记录本次查看。待核验原件继续暂缓传输。"].filter { !$0.isEmpty }.joined(separator: "\n")
        }
        return missing.isEmpty ? nil : missing
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let item = items[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "sync-item", for: indexPath) as! AppleAlbumAssetCell
        let localID = item.localIdentifier ?? source?.previewLocalIdentifier(item.manifest.id)
        let asset = localID.flatMap { PHAsset.fetchAssets(withLocalIdentifiers: [$0], options: nil).firstObject }
        if let asset { cell.show(asset, manager: images) }
        var config = (cell.contentConfiguration as? UIListContentConfiguration) ?? cell.defaultContentConfiguration()
        let isVideo = item.manifest.layout == .video
        config.text = isVideo ? "视频" : item.manifest.layout == .image ? "照片" : "实况照片"
        if asset == nil {
            config.image = thumbnails[item.manifest.id].flatMap(Self.decodeThumbnail) ?? UIImage(systemName: isVideo ? "video" : "photo")
        }
        config.imageProperties.maximumSize = CGSize(width: 60, height: 60)
        config.imageProperties.reservedLayoutSize = CGSize(width: 60, height: 60)
        config.imageProperties.cornerRadius = 8
        let date = item.manifest.captureMillis.map {
            Date(timeIntervalSince1970: Double($0) / 1_000).formatted(date: .numeric, time: .shortened)
        } ?? "日期未知"
        let size = ByteCountFormatter.string(fromByteCount: item.manifest.byteCount, countStyle: .file)
        config.secondaryText = [date, size, item.reason].compactMap { $0 }.joined(separator: " · ")
        config.secondaryTextProperties.numberOfLines = 0
        cell.contentConfiguration = config
        cell.accessoryType = reviewed.contains(indexPath.row) ? .checkmark : .disclosureIndicator
        return cell
    }

    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        guard !tableView.isEditing else { return }
        tableView.deselectRow(at: indexPath, animated: true)
        let item = items[indexPath.row]
        let localID = item.localIdentifier ?? source?.previewLocalIdentifier(item.manifest.id)
        let detail = AppleSyncPreviewImageController(identifier: localID, reason: item.reason,
            thumbnail: thumbnails[item.manifest.id].flatMap(Self.decodeThumbnail))
        detail.title = item.manifest.resources.first?.filename ?? "相册项目"
        if category == .review {
            detail.navigationItem.rightBarButtonItem = UIBarButtonItem(
                title: reviewed.contains(indexPath.row) ? "已查看" : "标为已查看", primaryAction: UIAction { [weak self, weak detail] _ in
                    self?.reviewed.insert(indexPath.row)
                    detail?.navigationItem.rightBarButtonItem?.title = "已查看"
                    self?.tableView.reloadRows(at: [indexPath], with: .none)
                }
            )
        }
        navigationController?.pushViewController(detail, animated: true)
    }

    private static func decodeThumbnail(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              (1...256).contains(width), (1...256).contains(height),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return UIImage(cgImage: image)
    }
}

private final class AppleSyncPreviewImageController: UIViewController {
    private let identifier: String?
    private let reason: String?
    private var request: PHImageRequestID?
    private let image = UIImageView()
    private let status = UILabel()

    init(identifier: String?, reason: String?, thumbnail: UIImage? = nil) {
        self.identifier = identifier
        self.reason = reason
        super.init(nibName: nil, bundle: nil)
        image.image = thumbnail
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        image.contentMode = .scaleAspectFit
        image.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        image.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        status.font = .preferredFont(forTextStyle: .footnote)
        status.adjustsFontForContentSizeCategory = true
        status.textAlignment = .center
        status.textColor = .secondaryLabel
        status.numberOfLines = 0
        let stack = UIStackView(arrangedSubviews: [image, status])
        stack.axis = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let area = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: area.topAnchor, constant: 12),
            stack.leadingAnchor.constraint(equalTo: area.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: area.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: area.bottomAnchor, constant: -12)
        ])
        guard let identifier, let asset = PHAsset.fetchAssets(withLocalIdentifiers: [identifier], options: nil).firstObject else {
            let note = image.image == nil ? "这个项目没有可用的缩略图。" : "对方设备的低分辨率预览"
            status.text = [reason, note].compactMap { $0 }.joined(separator: "\n")
            return
        }
        status.text = "正在读取本机预览…"
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.isNetworkAccessAllowed = false
        request = PHImageManager.default().requestImage(
            for: asset, targetSize: CGSize(width: 1440, height: 1440), contentMode: .aspectFit, options: options
        ) { [weak self] image, info in
            let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) == true
            DispatchQueue.main.async {
                guard let self else { return }
                if let image {
                    self.image.image = image
                    self.status.text = self.reason
                } else if !degraded, self.image.image == nil {
                    self.status.text = [self.reason, "本机预览暂不可用。"].compactMap { $0 }.joined(separator: "\n")
                }
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isMovingFromParent || navigationController?.isBeingDismissed == true, let request {
            PHImageManager.default().cancelImageRequest(request)
            self.request = nil
        }
    }
}

private final class AppleDuplicateComparisonController: UIPageViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
    private let identifiers: [String]
    private var selected: Int

    init(assets: [PHAsset], selected: Int) {
        self.identifiers = assets.map(\.localIdentifier)
        self.selected = selected
        super.init(transitionStyle: .scroll, navigationOrientation: .horizontal)
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        dataSource = self
        delegate = self
        setViewControllers([page(selected)], direction: .forward, animated: false)
        updateTitle()
    }

    private func page(_ index: Int) -> UIViewController {
        let page = AppleSyncPreviewImageController(identifier: identifiers[index], reason: nil)
        page.view.tag = index + 1
        return page
    }

    private func updateTitle() { title = "照片对比 · \(selected + 1) / \(identifiers.count)" }

    func pageViewController(_ controller: UIPageViewController, viewControllerBefore current: UIViewController) -> UIViewController? {
        let index = current.view.tag - 2
        return identifiers.indices.contains(index) ? page(index) : nil
    }

    func pageViewController(_ controller: UIPageViewController, viewControllerAfter current: UIViewController) -> UIViewController? {
        let index = current.view.tag
        return identifiers.indices.contains(index) ? page(index) : nil
    }

    func pageViewController(_ controller: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        guard completed, let current = controller.viewControllers?.first else { return }
        selected = current.view.tag - 1
        updateTitle()
    }
}

@MainActor
final class AppleDuplicateReviewTask {
    typealias Result = PhotoAlbumDuplicates.Report
    typealias Progress = (String, Int, Int) -> Void

    private struct Key: Hashable {
        let storage: ObjectIdentifier
        let album: String
        let lease: Int
    }

    private static var running: [Key: AppleDuplicateReviewTask] = [:]
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var activity: Any?
    private var latest: (String, Int, Int)?
    private var finished = false
    private var interactive = false
    private var observers: [UUID: Progress] = [:]
    private(set) var task: Task<Result, Error>!

    static func open(storage: SecureStorage, album: String, lease: Int, reuseSaved: Bool, automatic: Bool = false) -> AppleDuplicateReviewTask {
        let key = Key(storage: ObjectIdentifier(storage), album: album, lease: lease)
        if let current = running[key] { return current }
        let job = AppleDuplicateReviewTask()
        job.interactive = !automatic
        running[key] = job
        job.background = UIApplication.shared.beginBackgroundTask(withName: "NocturneDuplicateReview") { [weak job] in
            Task { @MainActor in
                job?.task?.cancel()
                job?.endBackground()
            }
        }
        job.task = Task {
            var ending = "检查未完成"
            var complete = false
            defer {
                job.finished = true
                running.removeValue(forKey: key)
                if #available(iOS 16.2, *) { (job.activity as? NocturneTaskActivity)?.end(ending, complete: complete) }
                job.endBackground()
            }
            do {
                let worker = Task.detached(priority: automatic ? .utility : .userInitiated) { [weak job] in
                    try await PhotoAlbumDuplicates.scan(storage: storage, albumID: album, lease: lease,
                                                        reuseSaved: reuseSaved, gentle: automatic) { phase, done, total in
                        DispatchQueue.main.async { [weak job] in job?.publish(phase, done, total) }
                    }
                }
                let report = try await withTaskCancellationHandler(
                    operation: { try await worker.value }, onCancel: { worker.cancel() }
                )
                try Task.checkCancellation()
                complete = report.result.unavailable == 0 && !report.result.approximateIncomplete && report.visualUnavailable.isEmpty
                ending = complete ? "检查完成" : "有项目未能核验"
                return report
            } catch is CancellationError {
                ending = "检查已暂停"
                throw CancellationError()
            }
        }
        return job
    }

    func observe(_ progress: @escaping Progress) -> UUID {
        interactive = true
        let id = UUID()
        observers[id] = progress
        if let (phase, done, total) = latest { progress(phase, done, total) }
        return id
    }

    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }

    private func publish(_ phase: String, _ done: Int, _ total: Int) {
        guard !finished else { return }
        latest = (phase, done, total)
        for progress in observers.values { progress(phase, done, total) }
        if interactive, #available(iOS 16.2, *) {
            let current = (activity as? NocturneTaskActivity) ?? NocturneTaskActivity(.duplicateReview)
            activity = current
            current.update(phase: phase, percent: total > 0 ? Int(Double(done) / Double(total) * 100) : nil,
                           itemsDone: total > 0 ? done : nil, itemsTotal: total > 0 ? total : nil)
        }
    }

    private func endBackground() {
        guard background != .invalid else { return }
        UIApplication.shared.endBackgroundTask(background)
        background = .invalid
    }
}

final class AppleAlbumContentsController: UITableViewController, UITableViewDataSourcePrefetching {
    private let library: PhotoSyncLibrary
    private let storage: SecureStorage
    private let album: PhotoSyncLibrary.Album
    private let lease: Int
    private let scanOnOpen: Bool
    private let images = PHCachingImageManager()
    private var prefetched: [IndexPath: PHAsset] = [:]
    private var assets: [PHAsset] = []
    private var working = false
    private var reviewJob: AppleDuplicateReviewTask?
    private var review: [(title: String, assets: [PHAsset])]?
    private var diagnosticSections = Set<Int>()
    private let empty = UILabel()
    private let reviewDetails = UILabel()
    private let reviewProgress = UIProgressView(progressViewStyle: .default)
    private var selectingReviewItems = false
    private lazy var selectionButton = UIBarButtonItem(title: "选择", style: .plain, target: self,
                                                        action: #selector(toggleReviewSelection))
    private let editButton = UIBarButtonItem(title: "管理所选项", style: .plain, target: nil, action: nil)
    private let reviewButton = UIBarButtonItem(image: UIImage(systemName: "square.on.square"), style: .plain, target: nil, action: nil)

    init(library: PhotoSyncLibrary, storage: SecureStorage, album: PhotoSyncLibrary.Album, lease: Int, scanOnOpen: Bool = false) {
        self.library = library
        self.storage = storage
        self.album = album
        self.lease = lease
        self.scanOnOpen = scanOnOpen
        super.init(style: .insetGrouped)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = album.title
        tableView.allowsMultipleSelection = true
        tableView.register(AppleAlbumAssetCell.self, forCellReuseIdentifier: "album-item")
        tableView.prefetchDataSource = self
        tableView.rowHeight = 66
        empty.numberOfLines = 0
        empty.textColor = .secondaryLabel
        empty.font = .preferredFont(forTextStyle: .body)
        empty.adjustsFontForContentSizeCategory = true
        empty.textAlignment = .center
        editButton.target = self; editButton.action = #selector(actions)
        reviewButton.target = self; reviewButton.action = #selector(reviewDuplicates)
        reviewButton.accessibilityLabel = "检查重复与相似项目"
        navigationItem.rightBarButtonItems = [editButton, reviewButton]
        if scanOnOpen {
            navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(closeReview))
            startReview(reuseSaved: true)
        } else {
            refresh()
        }
    }

    @objc private func closeReview() {
        // Closing this window leaves the library review running.
        dismiss(animated: true)
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        stopThumbnailPrefetch()
    }

    private func stopThumbnailPrefetch() {
        guard !prefetched.isEmpty else { return }
        images.stopCachingImagesForAllAssets()
        prefetched.removeAll(keepingCapacity: true)
    }

    func tableView(_ tableView: UITableView, prefetchRowsAt indexPaths: [IndexPath]) {
        var cached = Set(prefetched.values.map(\.localIdentifier))
        var newAssets: [PHAsset] = []
        for path in indexPaths {
            guard prefetched.count < 48 else { break }
            guard !diagnosticSections.contains(path.section), prefetched[path] == nil, let item = asset(at: path) else { continue }
            prefetched[path] = item
            if cached.insert(item.localIdentifier).inserted { newAssets.append(item) }
        }
        guard !newAssets.isEmpty else { return }
        images.startCachingImages(for: newAssets, targetSize: AppleAlbumAssetCell.thumbnailSize,
                                  contentMode: .aspectFill, options: AppleAlbumAssetCell.thumbnailOptions)
    }

    func tableView(_ tableView: UITableView, cancelPrefetchingForRowsAt indexPaths: [IndexPath]) {
        let removed = indexPaths.compactMap { prefetched.removeValue(forKey: $0) }
        var stillCached = Set(prefetched.values.map(\.localIdentifier))
        let noLongerNeeded = removed.filter { stillCached.insert($0.localIdentifier).inserted }
        guard !noLongerNeeded.isEmpty else { return }
        images.stopCachingImages(for: noLongerNeeded, targetSize: AppleAlbumAssetCell.thumbnailSize,
                                 contentMode: .aspectFill, options: AppleAlbumAssetCell.thumbnailOptions)
    }

    private func refresh() {
        stopThumbnailPrefetch()
        selectingReviewItems = false
        tableView.allowsMultipleSelection = true
        review = nil
        diagnosticSections.removeAll()
        navigationItem.prompt = nil
        title = album.title
        reviewButton.image = UIImage(systemName: "square.on.square")
        reviewButton.accessibilityLabel = "检查重复与相似项目"
        do {
            let result = try library.albumContents(album.identifier, lease: lease)
            assets = result.visible
            empty.text = result.limited ? "当前相册没有已授权的项目。" : "当前相册没有项目。"
        } catch {
            assets = []
            empty.text = "无法读取相册。请检查照片访问权限。"
        }
        tableView.backgroundView = assets.isEmpty ? empty : nil
        tableView.reloadData()
        updateActions()
    }

    override func numberOfSections(in tableView: UITableView) -> Int { review?.count ?? 1 }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        if let review = review, review.indices.contains(section) { return review[section].assets.count }
        return assets.count
    }

    override func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        guard let review = review, review.indices.contains(section) else { return nil }
        return review[section].title
    }

    private func asset(at path: IndexPath) -> PHAsset? {
        if let review = review {
            guard review.indices.contains(path.section), review[path.section].assets.indices.contains(path.row) else { return nil }
            return review[path.section].assets[path.row]
        }
        return assets.indices.contains(path.row) ? assets[path.row] : nil
    }

    override func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        if diagnosticSections.contains(indexPath.section) {
            let diagnostic = tableView.dequeueReusableCell(withIdentifier: "review-diagnostic")
                ?? UITableViewCell(style: .default, reuseIdentifier: "review-diagnostic")
            diagnostic.textLabel?.text = "此项目暂未通过核验"
            diagnostic.textLabel?.textColor = .secondaryLabel
            diagnostic.imageView?.image = UIImage(systemName: "exclamationmark.circle")
            diagnostic.selectionStyle = .none
            return diagnostic
        }
        let cell = tableView.dequeueReusableCell(withIdentifier: "album-item", for: indexPath) as! AppleAlbumAssetCell
        if let item = asset(at: indexPath) { cell.show(item, manager: images) }
        return cell
    }

    override func tableView(_ tableView: UITableView, didEndDisplaying cell: UITableViewCell, forRowAt indexPath: IndexPath) {
        self.tableView(tableView, cancelPrefetchingForRowsAt: [indexPath])
    }

    override func tableView(_ tableView: UITableView, willSelectRowAt indexPath: IndexPath) -> IndexPath? {
        diagnosticSections.contains(indexPath.section) ? nil : indexPath
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        if let review, !selectingReviewItems, review.indices.contains(indexPath.section) {
            tableView.deselectRow(at: indexPath, animated: false)
            guard (try? storage.validateResourceLease193(lease)) != nil else { return }
            let comparison = AppleDuplicateComparisonController(assets: review[indexPath.section].assets, selected: indexPath.row)
            navigationController?.pushViewController(comparison, animated: true)
        }
        updateActions()
    }

    @objc private func toggleReviewSelection() {
        selectingReviewItems.toggle()
        tableView.allowsMultipleSelection = selectingReviewItems
        for path in tableView.indexPathsForSelectedRows ?? [] { tableView.deselectRow(at: path, animated: false) }
        updateActions()
    }
    override func tableView(_ tableView: UITableView, didDeselectRowAt indexPath: IndexPath) { updateActions() }
    private func updateActions() {
        tableView.allowsSelection = !working
        navigationItem.hidesBackButton = working && !scanOnOpen
        selectionButton.title = selectingReviewItems ? "完成" : "选择"
        let showsSelection = !working && review?.indices.contains(where: { !diagnosticSections.contains($0) }) == true
        navigationItem.rightBarButtonItems = review == nil && !scanOnOpen ? [editButton, reviewButton]
            : selectingReviewItems ? [editButton, selectionButton, reviewButton]
            : showsSelection ? [selectionButton, reviewButton] : [reviewButton]
        editButton.isEnabled = !working && !(tableView.indexPathsForSelectedRows ?? []).isEmpty
        reviewButton.isEnabled = !working || reviewJob != nil
    }

    @objc private func reviewDuplicates() {
        if let current = reviewJob { current.task.cancel(); return }
        guard !working else { return }
        if review != nil && !scanOnOpen { refresh(); return }
        startReview(reuseSaved: false)
    }

    private func startReview(reuseSaved: Bool) {
        working = true
        selectingReviewItems = false
        tableView.allowsMultipleSelection = false
        assets.removeAll()
        review = nil
        diagnosticSections.removeAll()
        navigationItem.prompt = nil
        tableView.backgroundView = nil
        tableView.reloadData()
        title = "重复与相似项目"
        stopThumbnailPrefetch()
        tableView.prefetchDataSource = nil
        visibleReviewProgress(phase: "准备检查原片", done: 0, total: 0)
        reviewButton.image = nil
        reviewButton.title = "取消"
        reviewButton.accessibilityLabel = "取消检查"
        let job = AppleDuplicateReviewTask.open(storage: storage, album: album.identifier, lease: lease, reuseSaved: reuseSaved)
        reviewJob = job
        let observation = job.observe { [weak self] phase, done, total in
            guard let self, self.reviewJob != nil else { return }
            self.visibleReviewProgress(phase: phase, done: done, total: total)
        }
        Task { [weak self] in
            defer { job.removeObserver(observation) }
            let outcome = await job.task.result
            guard let self, self.reviewJob === job else { return }
            defer { self.reviewJob = nil; self.working = false; self.tableView.tableHeaderView = nil; self.tableView.prefetchDataSource = self; self.updateActions() }
            do {
                let scanned = try outcome.get()
                try self.storage.validateResourceLease193(self.lease)
                title = "重复与相似项目"
                stopThumbnailPrefetch()
                review = scanned.result.groups.map { group in
                    let label = group.exact ? "完全重复" : group.video ? "视频封面与时长相似" : "相似候选"
                    return (label + " · \(group.members.count) 项", group.members.map { scanned.assets[$0] })
                }
                for (label, indexes) in [("原件不可读取", scanned.unreadable), ("缺少可用预览，无法比对相似度", scanned.visualUnavailable)] where !indexes.isEmpty {
                    diagnosticSections.insert(review?.count ?? 0)
                    review?.append((label + " · \(indexes.count) 项", indexes.map { scanned.assets[$0] }))
                }
                var details: [String] = []
                if scanned.result.unavailable > 0 { details.append("\(scanned.result.unavailable) 项原片暂不可读取") }
                if scanned.result.approximateIncomplete { details.append("部分项目无法完成相似检查") }
                empty.text = (["没有找到重复或相似项目。"] + details).joined(separator: "\n")
                tableView.backgroundView = review?.isEmpty == true ? empty : nil
                if !details.isEmpty && review?.isEmpty == false {
                    navigationItem.prompt = details.joined(separator: " · ")
                }
                reviewButton.title = nil
                reviewButton.image = UIImage(systemName: scanOnOpen ? "arrow.clockwise" : "list.bullet")
                reviewButton.accessibilityLabel = scanOnOpen ? "重新检查" : "返回相册项目"
                tableView.reloadData()
            } catch is CancellationError {
                reviewFailed("检查已取消。点右上角重新检查。")
            } catch {
                reviewFailed("检查未完成。点右上角重新检查。")
                let alert = UIAlertController(title: "未能完成检查", message: mediaFailure193(error), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                if viewIfLoaded?.window != nil, !isBeingDismissed, navigationController?.isBeingDismissed != true { present(alert, animated: true) }
            }
        }
        updateActions()
    }

    private func reviewFailed(_ message: String) {
        empty.text = message
        tableView.backgroundView = empty
        tableView.reloadData()
        reviewButton.title = nil
        reviewButton.image = UIImage(systemName: "arrow.clockwise")
        reviewButton.accessibilityLabel = "重新检查"
    }

    private func visibleReviewProgress(phase: String, done: Int, total: Int) {
        if tableView.tableHeaderView == nil {
            reviewDetails.font = .preferredFont(forTextStyle: .subheadline)
            reviewDetails.adjustsFontForContentSizeCategory = true
            reviewDetails.numberOfLines = 0
            reviewProgress.heightAnchor.constraint(equalToConstant: 6).isActive = true
            reviewProgress.clipsToBounds = true
            reviewProgress.layer.cornerRadius = 3
            let stack = UIStackView(arrangedSubviews: [reviewDetails, reviewProgress])
            stack.axis = .vertical; stack.spacing = 10
            stack.layoutMargins = UIEdgeInsets(top: 12, left: 22, bottom: 12, right: 22)
            stack.isLayoutMarginsRelativeArrangement = true
            let width = tableView.bounds.width
            let height = stack.systemLayoutSizeFitting(CGSize(width: width, height: 0),
                withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel).height
            stack.frame = CGRect(x: 0, y: 0, width: width, height: max(76, height))
            tableView.tableHeaderView = stack
        }
        reviewDetails.text = total > 0 ? "\(phase) · \(done) / \(total)" : phase
        reviewProgress.progress = total > 0 ? Float(min(total, max(0, done))) / Float(total) : 0
    }

    @objc private func actions() {
        guard !working else { return }
        let selected = (tableView.indexPathsForSelectedRows ?? []).compactMap { asset(at: $0) }
        guard !selected.isEmpty else { return }
        if let review {
            let identifiers = Set(selected.map(\.localIdentifier))
            let removesWholeGroup = review.enumerated().contains { index, group in
                !diagnosticSections.contains(index) && !group.assets.isEmpty
                    && group.assets.allSatisfy { identifiers.contains($0.localIdentifier) }
            }
            if removesWholeGroup {
                let alert = UIAlertController(title: "请在每组保留至少一个项目", message: nil, preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                present(alert, animated: true)
                return
            }
        }
        let menu = UIAlertController(title: "管理 \(selected.count) 个项目", message: nil, preferredStyle: .actionSheet)
        menu.popoverPresentationController?.barButtonItem = editButton
        if !album.isLibraryScope {
            menu.addAction(UIAlertAction(title: "从该相册移除", style: .default) { [weak self] _ in
                self?.modify(selected, delete: false)
            })
        }
        menu.addAction(UIAlertAction(title: "删除系统原片", style: .destructive) { [weak self] _ in
            self?.modify(selected, delete: true)
        })
        menu.addAction(UIAlertAction(title: "取消", style: .cancel))
        present(menu, animated: true)
    }

    private func modify(_ selected: [PHAsset], delete: Bool) {
        guard !working else { return }
        working = true
        updateActions()
        Task {
            defer {
                working = false
                if scanOnOpen || review != nil { startReview(reuseSaved: false) }
                else { refresh() }
            }
            do {
                if delete { _ = try await library.deleteSystemOriginals(selected, lease: lease) }
                else { try await library.removeAlbumMembership(selected, albumID: album.identifier, lease: lease) }
            } catch {
                let alert = UIAlertController(title: "相册操作未完成", message: mediaFailure193(error), preferredStyle: .alert)
                alert.addAction(UIAlertAction(title: "好", style: .default))
                present(alert, animated: true)
            }
        }
    }
}

private final class AppleAlbumAssetCell: UITableViewCell {
    static let thumbnailSize = CGSize(width: 132, height: 132)
    static let thumbnailOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return options
    }()

    private var request: PHImageRequestID?
    private weak var manager: PHImageManager?
    private var identifier: String?

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelThumbnail()
    }

    private func cancelThumbnail() {
        if let request = request { manager?.cancelImageRequest(request) }
        manager = nil
        request = nil
        identifier = nil
    }

    func show(_ asset: PHAsset, manager: PHImageManager) {
        cancelThumbnail()
        identifier = asset.localIdentifier
        self.manager = manager
        var config = defaultContentConfiguration()
        config.text = asset.mediaType == .video ? "视频" : asset.mediaSubtypes.contains(.photoLive) ? "实况照片" : "照片"
        config.secondaryText = asset.creationDate?.formatted(date: .abbreviated, time: .shortened)
        config.image = UIImage(systemName: asset.mediaType == .video ? "video" : "photo")
        config.imageProperties.maximumSize = CGSize(width: 46, height: 46)
        config.imageProperties.cornerRadius = 8
        config.imageProperties.reservedLayoutSize = CGSize(width: 46, height: 46)
        contentConfiguration = config
        let key = asset.localIdentifier
        request = manager.requestImage(for: asset, targetSize: Self.thumbnailSize,
                                       contentMode: .aspectFill, options: Self.thumbnailOptions) { [weak self] image, _ in
            guard let image = image else { return }
            DispatchQueue.main.async {
                guard let self = self, self.identifier == key, var config = self.contentConfiguration as? UIListContentConfiguration else { return }
                config.image = image
                self.contentConfiguration = config
            }
        }
    }
}


extension AppleDuplicateReviewTask {
    static func startAutomatic(storage: SecureStorage, lease: Int) {
        let permission = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard permission == .authorized || permission == .limited else { return }
        _ = open(storage: storage, album: PhotoSyncLibrary.Album.all.identifier,
                 lease: lease, reuseSaved: true, automatic: true)
    }
}

final class AppleDuplicateReviewMenu: UITableViewController {
    private let storage: SecureStorage
    private let lease: Int
    private let modes: [PhotoAlbumDuplicates.Mode] = [.exact, .similar]

    init(storage: SecureStorage, lease: Int) {
        self.storage = storage
        self.lease = lease
        super.init(style: .insetGrouped)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = "重复与相似项目"
        navigationItem.leftBarButtonItem = UIBarButtonItem(barButtonSystemItem: .close, target: self, action: #selector(close))
    }

    @objc private func close() { dismiss(animated: true) }

    override func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { modes.count }
    override func tableView(_ tableView: UITableView, cellForRowAt path: IndexPath) -> UITableViewCell {
        let cell = UITableViewCell(style: .subtitle, reuseIdentifier: nil)
        let mode = modes[path.row]
        cell.textLabel?.text = mode.title
        cell.detailTextLabel?.text = mode == .exact ? "原片内容相同" : "画面相近，可逐组对比"
        cell.detailTextLabel?.textColor = .secondaryLabel
        cell.accessoryType = .disclosureIndicator
        return cell
    }
    override func tableView(_ tableView: UITableView, didSelectRowAt path: IndexPath) {
        tableView.deselectRow(at: path, animated: true)
        guard (try? storage.validateResourceLease193(lease)) != nil else { return }
        navigationController?.pushViewController(
            AppleDuplicateCardsController(storage: storage, lease: lease, mode: modes[path.row]), animated: true)
    }
}

private final class AppleDuplicateCardsController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate {
    private let storage: SecureStorage
    private let lease: Int
    private let mode: PhotoAlbumDuplicates.Mode
    private let images = PHCachingImageManager()
    private var groups: [(items: [PHAsset], video: Bool)] = []
    private var job: AppleDuplicateReviewTask?
    private var selecting = false
    private var hasSavedResult = false
    private var canManageResults = false
    private let status = UILabel()
    private let bar = UIProgressView(progressViewStyle: .default)
    private let spinner = UIActivityIndicatorView(style: .medium)
    private lazy var taskButton = UIBarButtonItem(title: "重新检查", style: .plain, target: self, action: #selector(toggleTask))
    private lazy var selectionButton = UIBarButtonItem(title: "选择", style: .plain, target: self, action: #selector(toggleSelection))
    private lazy var deleteButton = UIBarButtonItem(title: "删除", style: .plain, target: self, action: #selector(deleteSelected))
    private lazy var collection = UICollectionView(frame: .zero, collectionViewLayout: Self.makeLayout())

    init(storage: SecureStorage, lease: Int, mode: PhotoAlbumDuplicates.Mode) {
        self.storage = storage
        self.lease = lease
        self.mode = mode
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = mode.title
        view.backgroundColor = .systemGroupedBackground
        status.font = .preferredFont(forTextStyle: .subheadline)
        status.adjustsFontForContentSizeCategory = true
        status.numberOfLines = 0
        status.textColor = .secondaryLabel
        bar.clipsToBounds = true
        bar.layer.cornerRadius = 3
        bar.heightAnchor.constraint(equalToConstant: 6).isActive = true
        spinner.hidesWhenStopped = true
        let heading = UIStackView(arrangedSubviews: [spinner, status])
        heading.spacing = 10
        heading.alignment = .center
        let progress = UIStackView(arrangedSubviews: [heading, bar])
        progress.axis = .vertical
        progress.spacing = 8
        progress.layoutMargins = UIEdgeInsets(top: 10, left: 18, bottom: 5, right: 18)
        progress.isLayoutMarginsRelativeArrangement = true
        collection.backgroundColor = .clear
        collection.alwaysBounceVertical = true
        collection.dataSource = self
        collection.delegate = self
        collection.register(AppleDuplicateTile.self, forCellWithReuseIdentifier: "duplicate-photo")
        collection.register(AppleDuplicateCardHeading.self, forSupplementaryViewOfKind: "duplicate-heading", withReuseIdentifier: "heading")
        let stack = UIStackView(arrangedSubviews: [progress, collection])
        stack.axis = .vertical
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: safe.topAnchor), stack.bottomAnchor.constraint(equalTo: safe.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: safe.leadingAnchor), stack.trailingAnchor.constraint(equalTo: safe.trailingAnchor)
        ])
        start(reuseSaved: true)
    }

    private static func makeLayout() -> UICollectionViewCompositionalLayout {
        let layout = UICollectionViewCompositionalLayout { _, environment in
            let width = environment.container.effectiveContentSize.width
            let columns = width >= 660 ? 4 : 2
            let tileWidth = (width - 56 - CGFloat(columns - 1) * 8) / CGFloat(columns)
            let row = NSCollectionLayoutGroup.horizontal(layoutSize: .init(widthDimension: .fractionalWidth(1),
                heightDimension: .absolute(max(105, min(250, tileWidth)) + 54)),
                subitem: NSCollectionLayoutItem(layoutSize: .init(widthDimension: .fractionalWidth(1 / CGFloat(columns)),
                    heightDimension: .fractionalHeight(1))), count: columns)
            row.interItemSpacing = .fixed(8)
            let section = NSCollectionLayoutSection(group: row)
            section.interGroupSpacing = 8
            section.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 22, bottom: 24, trailing: 22)
            section.boundarySupplementaryItems = [NSCollectionLayoutBoundarySupplementaryItem(
                layoutSize: .init(widthDimension: .fractionalWidth(1), heightDimension: .absolute(35)),
                elementKind: "duplicate-heading", alignment: .top)]
            let card = NSCollectionLayoutDecorationItem.background(elementKind: "duplicate-card")
            card.contentInsets = NSDirectionalEdgeInsets(top: 1, leading: 12, bottom: 12, trailing: 12)
            section.decorationItems = [card]
            return section
        }
        layout.register(AppleDuplicateCardBackground.self, forDecorationViewOfKind: "duplicate-card")
        return layout
    }

    @objc private func toggleTask() {
        if let job {
            taskButton.isEnabled = false
            status.text = "正在取消检查…"
            job.task.cancel()
        } else { start(reuseSaved: false) }
    }

    private func start(reuseSaved: Bool) {
        guard job == nil else { return }
        selecting = false
        collection.allowsMultipleSelection = false
        collection.reloadData()
        canManageResults = false
        collection.reloadData()
        showProgress("准备检查", done: 0, total: 0)
        let running = AppleDuplicateReviewTask.open(storage: storage, album: PhotoSyncLibrary.Album.all.identifier,
                                                     lease: lease, reuseSaved: reuseSaved)
        job = running
        updateButtons()
        let observer = running.observe { [weak self] stage, done, total in
            guard let self, self.taskButton.isEnabled else { return }
            self.showProgress(stage, done: done, total: total)
        }
        let storage = self.storage, lease = self.lease
        Task { [weak self] in
            defer { running.removeObserver(observer) }
            let cached = await Task.detached(priority: .userInitiated) {
                try? PhotoAlbumDuplicates.savedReview(storage: storage, albumID: PhotoSyncLibrary.Album.all.identifier,
                                                     lease: lease)
            }.value
            if let self, self.job === running, let cached,
               (try? storage.validateResourceLease193(lease)) != nil {
                if !self.hasSavedResult { self.status.text = "上次结果 · " + (self.status.text ?? "") }
                self.hasSavedResult = true
                self.display(cached)
                self.collection.reloadData()
            }
            let result = await running.task.result
            guard let self, self.job === running else { return }
            self.job = nil
            self.spinner.stopAnimating()
            self.bar.isHidden = true
            do {
                let report = try result.get()
                try self.storage.validateResourceLease193(self.lease)
                self.hasSavedResult = true
                self.canManageResults = true
                self.display(report)
                let exact = self.mode == .exact
                var details = [self.groups.isEmpty ? "未找到\(self.mode.title)" : "共 \(self.groups.count) 组"]
                if !report.unreadable.isEmpty { details.append("\(report.unreadable.count) 项原片暂不可读取") }
                if !exact && report.result.approximateIncomplete { details.append("部分项目无法完成相似检查") }
                if !exact && !report.visualUnavailable.isEmpty {
                    details.append("\(report.visualUnavailable.count) 项暂无可用预览")
                }
                self.status.text = details.joined(separator: " · ")
            } catch is CancellationError {
                self.status.text = self.hasSavedResult ? "检查已取消 · 保留上次结果" : "检查已取消"
            } catch {
                self.status.text = (self.hasSavedResult ? "保留上次结果 · " : "") + "检查未完成。\(mediaFailure193(error))"
            }
            self.collection.reloadData()
            self.updateButtons()
        }
    }

    private func display(_ report: PhotoAlbumDuplicates.Report) {
        let exact = mode == .exact
        groups = report.result.groups.filter { $0.exact == exact }.map { group in
            (group.members.map { report.assets[$0] }, group.video)
        }
    }

    private func showProgress(_ phase: String, done: Int, total: Int) {
        let heading = hasSavedResult ? "上次结果 · " + phase : phase
        if total > 0 {
            let complete = min(total, max(0, done))
            status.text = "\(heading) · \(complete) / \(total) · 剩余 \(total - complete)"
            spinner.stopAnimating()
            bar.isHidden = false
            bar.progress = Float(complete) / Float(total)
        } else {
            status.text = heading
            bar.isHidden = true
            spinner.startAnimating()
        }
    }

    private func updateButtons() {
        taskButton.title = job == nil ? "重新检查" : "取消"
        taskButton.isEnabled = true
        selectionButton.title = selecting ? "完成" : "选择"
        deleteButton.isEnabled = !(collection.indexPathsForSelectedItems ?? []).isEmpty
        navigationItem.rightBarButtonItems = groups.isEmpty || job != nil || !canManageResults ? [taskButton]
            : selecting ? [selectionButton, deleteButton] : [selectionButton, taskButton]
    }

    @objc private func toggleSelection() {
        selecting.toggle()
        for path in collection.indexPathsForSelectedItems ?? [] { collection.deselectItem(at: path, animated: false) }
        collection.allowsMultipleSelection = selecting
        updateButtons()
    }

    @objc private func deleteSelected() {
        guard job == nil, canManageResults, selecting, let paths = collection.indexPathsForSelectedItems, !paths.isEmpty else { return }
        let assets = paths.map { groups[$0.section].items[$0.item] }
        let identifiers = Set(assets.map(\.localIdentifier))
        guard !groups.contains(where: { $0.items.allSatisfy { identifiers.contains($0.localIdentifier) } }) else {
            status.text = "请在每组保留至少一个项目"
            return
        }
        deleteButton.isEnabled = false
        Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await PhotoSyncLibrary(storage: self.storage).deleteSystemOriginals(assets, lease: self.lease)
                self.groups = self.groups.compactMap { group in
                    let members = group.items.filter { !identifiers.contains($0.localIdentifier) }
                    guard members.count >= 2, self.mode == .exact || members.count == group.items.count else { return nil }
                    return (members, group.video)
                }
                self.start(reuseSaved: false)
            } catch {
                self.status.text = mediaFailure193(error)
                self.updateButtons()
            }
        }
    }

    func numberOfSections(in collectionView: UICollectionView) -> Int { groups.count }
    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int { groups[section].items.count }
    func collectionView(_ collectionView: UICollectionView, cellForItemAt path: IndexPath) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(withReuseIdentifier: "duplicate-photo", for: path) as! AppleDuplicateTile
        cell.show(groups[path.section].items[path.item], manager: images)
        return cell
    }
    func collectionView(_ collectionView: UICollectionView, viewForSupplementaryElementOfKind kind: String,
                        at path: IndexPath) -> UICollectionReusableView {
        let header = collectionView.dequeueReusableSupplementaryView(ofKind: kind, withReuseIdentifier: "heading", for: path)
            as! AppleDuplicateCardHeading
        let group = groups[path.section]
        let type = mode == .exact ? "完全重复" : group.video ? "相似视频" : "相似照片"
        header.label.text = "\(type) · 第 \(path.section + 1) 组 · \(group.items.count) 项"
        return header
    }
    func collectionView(_ collectionView: UICollectionView, didSelectItemAt path: IndexPath) {
        if selecting { updateButtons(); return }
        collectionView.deselectItem(at: path, animated: false)
        guard (try? storage.validateResourceLease193(lease)) != nil else { return }
        navigationController?.pushViewController(
            AppleDuplicateComparisonController(assets: groups[path.section].items, selected: path.item), animated: true)
    }
    func collectionView(_ collectionView: UICollectionView, didDeselectItemAt path: IndexPath) { updateButtons() }
}

private final class AppleDuplicateCardBackground: UICollectionReusableView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .secondarySystemGroupedBackground
        layer.cornerRadius = 16
        layer.cornerCurve = .continuous
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class AppleDuplicateCardHeading: UICollectionReusableView {
    let label = UILabel()
    override init(frame: CGRect) {
        super.init(frame: frame)
        label.frame = bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        label.font = .preferredFont(forTextStyle: .headline)
        label.adjustsFontForContentSizeCategory = true
        label.accessibilityTraits = .header
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private final class AppleDuplicateTile: UICollectionViewCell {
    private let photo = UIImageView()
    private let facts = UILabel()
    private weak var manager: PHImageManager?
    private var request = PHInvalidImageRequestID
    private var represented: String?
    private static let thumbnailOptions: PHImageRequestOptions = {
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        return options
    }()

    override init(frame: CGRect) {
        super.init(frame: frame)
        photo.contentMode = .scaleAspectFill
        photo.clipsToBounds = true
        photo.layer.cornerRadius = 7
        photo.backgroundColor = .tertiarySystemFill
        facts.font = .preferredFont(forTextStyle: .caption1)
        facts.adjustsFontForContentSizeCategory = true
        facts.textColor = .secondaryLabel
        facts.numberOfLines = 2
        let stack = UIStackView(arrangedSubviews: [photo, facts])
        stack.axis = .vertical
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            stack.topAnchor.constraint(equalTo: contentView.topAnchor),
            stack.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -4)
        ])
        isAccessibilityElement = true
        accessibilityTraits = .button
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isSelected: Bool {
        didSet {
            photo.layer.borderWidth = isSelected ? 3 : 0
            photo.layer.borderColor = Theme.blue.cgColor
        }
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        cancelRequest()
        photo.image = nil
    }
    private func cancelRequest() {
        if request != PHInvalidImageRequestID { manager?.cancelImageRequest(request) }
        request = PHInvalidImageRequestID
        represented = nil
    }
    func show(_ asset: PHAsset, manager: PHImageManager) {
        cancelRequest()
        self.manager = manager
        let identifier = asset.localIdentifier
        represented = identifier
        photo.image = nil
        let date = asset.creationDate?.formatted(date: .abbreviated, time: .shortened) ?? "拍摄时间未知"
        let kind = asset.mediaType == .video ? "\(Int(asset.duration.rounded())) 秒" :
            asset.mediaSubtypes.contains(.photoLive) ? "实况" : "照片"
        facts.text = "\(asset.pixelWidth) × \(asset.pixelHeight) · \(kind)\n\(date)"
        accessibilityLabel = facts.text
        request = manager.requestImage(for: asset, targetSize: CGSize(width: 420, height: 420), contentMode: .aspectFill,
                                       options: Self.thumbnailOptions) { [weak self] image, _ in
            guard let image else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.represented == identifier else { return }
                self.photo.image = image
            }
        }
    }
}
