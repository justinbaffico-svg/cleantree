import AppKit
import DiskArbitration
import Foundation
import Observation

/// A mount lifecycle event, as reported by NSWorkspace or DiskArbitration.
public struct VolumeEvent: Sendable, Hashable {
    public enum Kind: String, Sendable, Hashable {
        case diskAppeared, didMount, willUnmount, didUnmount, diskDisappeared
    }

    public let kind: Kind
    public let mountPoint: String?
    public let bsdName: String?
    public let date: Date

    public init(kind: Kind, mountPoint: String?, bsdName: String? = nil, date: Date = Date()) {
        self.kind = kind
        self.mountPoint = mountPoint
        self.bsdName = bsdName
        self.date = date
    }
}

/// Sendable snapshot of the `DADisk` fields CleanTree uses.
public struct DiskSnapshot: Sendable, Hashable {
    public let bsdName: String?
    public let volumePath: String?
    public let volumeName: String?
    public let isInternal: Bool?
    public let isEjectable: Bool?
    public let isNetwork: Bool?
    public let deviceModel: String?

    public init(
        bsdName: String?,
        volumePath: String?,
        volumeName: String?,
        isInternal: Bool?,
        isEjectable: Bool?,
        isNetwork: Bool? = nil,
        deviceModel: String? = nil
    ) {
        self.bsdName = bsdName
        self.volumePath = volumePath
        self.volumeName = volumeName
        self.isInternal = isInternal
        self.isEjectable = isEjectable
        self.isNetwork = isNetwork
        self.deviceModel = deviceModel
    }

    nonisolated static func capture(_ disk: DADisk) -> DiskSnapshot {
        let bsd = DADiskGetBSDName(disk).map { String(cString: $0) }
        let description = DADiskCopyDescription(disk) as? [String: Any] ?? [:]
        let url = description[kDADiskDescriptionVolumePathKey as String] as? URL
        return DiskSnapshot(
            bsdName: bsd,
            volumePath: url.map { VolumeLifecycleMonitor.normalize($0.path) },
            volumeName: description[kDADiskDescriptionVolumeNameKey as String] as? String,
            isInternal: description[kDADiskDescriptionDeviceInternalKey as String] as? Bool,
            isEjectable: description[kDADiskDescriptionMediaEjectableKey as String] as? Bool,
            isNetwork: description[kDADiskDescriptionVolumeNetworkKey as String] as? Bool,
            deviceModel: description[kDADiskDescriptionDeviceModelKey as String] as? String
        )
    }
}

/// Watches volume mount/unmount through NSWorkspace notifications and a DiskArbitration
/// session scheduled on the main queue. Before a volume unmounts, `onWillUnmount` fires so the
/// app can call `system.prepare_eject` and release daemon handles.
@MainActor
@Observable
public final class VolumeLifecycleMonitor {
    public private(set) var mountedVolumePaths: [String] = []
    public private(set) var disksByBSDName: [String: DiskSnapshot] = [:]
    public private(set) var lastEvent: VolumeEvent?
    public private(set) var isRunning = false

    /// Called after a volume mounts.
    @ObservationIgnored public var onDidMount: (@MainActor (String) -> Void)?
    /// Called once per unmount attempt, before the volume goes away.
    @ObservationIgnored public var onWillUnmount: (@MainActor (String) -> Void)?
    /// Called after a volume unmounts.
    @ObservationIgnored public var onDidUnmount: (@MainActor (String) -> Void)?

    @ObservationIgnored private var workspaceObservers: [any NSObjectProtocol] = []
    @ObservationIgnored private var session: DASession?
    @ObservationIgnored private var retainedSelf: Unmanaged<VolumeLifecycleMonitor>?
    @ObservationIgnored private var recentWillUnmount: [String: Date] = [:]
    @ObservationIgnored private var nonLocalVolumePaths: Set<String> = []
    @ObservationIgnored private let fileManager: FileManager

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    /// True when a local, physical external volume under `/Volumes` is mounted (excluding
    /// network shares and virtual Disk Images).
    public var hasExternalVolumeMounted: Bool {
        mountedVolumePaths.contains { path in
            guard path.hasPrefix("/Volumes/"), !nonLocalVolumePaths.contains(path) else { return false }
            let snapshot = disksByBSDName.values.first { $0.volumePath == path }
            if snapshot?.isInternal == true { return false }
            if snapshot?.isNetwork == true { return false }
            if let model = snapshot?.deviceModel, model.localizedCaseInsensitiveContains("Disk Image") {
                return false
            }
            return true
        }
    }

    public nonisolated static func normalize(_ path: String) -> String {
        var result = (path as NSString).standardizingPath
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    // MARK: Lifecycle

    public func start() {
        guard !isRunning else { return }
        isRunning = true
        refreshMountedVolumes()
        startWorkspaceObservers()
        startDiskArbitration()
    }

    public func stop() {
        guard isRunning else { return }
        isRunning = false
        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
        if let session {
            DASessionSetDispatchQueue(session, nil)
        }
        session = nil
        retainedSelf?.release()
        retainedSelf = nil
    }

    public func refreshMountedVolumes() {
        let urls = fileManager.mountedVolumeURLs(
            includingResourceValuesForKeys: [.volumeIsInternalKey, .volumeIsLocalKey],
            options: [.skipHiddenVolumes]
        ) ?? []
        var paths: [String] = []
        var nonLocal: Set<String> = []
        for url in urls {
            let norm = Self.normalize(url.path)
            paths.append(norm)
            if let vals = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
               vals.volumeIsLocal == false
            {
                nonLocal.insert(norm)
            }
        }
        nonLocalVolumePaths = nonLocal
        mountedVolumePaths = paths.sorted()
    }

    /// Asynchronously unmounts the volume at `mountPoint` without blocking the MainActor.
    public func eject(mountPoint: String) async throws {
        let url = URL(fileURLWithPath: mountPoint)
        try await Self.performUnmount(url: url)
    }

    nonisolated private static func performUnmount(url: URL) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            FileManager.default.unmountVolume(at: url, options: [.withoutUI]) { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// Clears the recent unmount debouncer so quick retries after failure fire `onWillUnmount`.
    public func clearRecentWillUnmount(_ mountPoint: String) {
        recentWillUnmount[Self.normalize(mountPoint)] = nil
    }

    // MARK: Event handling (also driven directly by tests)

    func handle(_ event: VolumeEvent) {
        lastEvent = event
        switch event.kind {
        case .didMount:
            if let mount = event.mountPoint {
                if !mountedVolumePaths.contains(mount) {
                    mountedVolumePaths.append(mount)
                    mountedVolumePaths.sort()
                }
                recentWillUnmount[mount] = nil
                onDidMount?(mount)
            }
        case .willUnmount:
            if let mount = event.mountPoint {
                // NSWorkspace and DiskArbitration both report the same unmount; fire once.
                if let last = recentWillUnmount[mount], event.date.timeIntervalSince(last) < 10 { return }
                recentWillUnmount[mount] = event.date
                onWillUnmount?(mount)
            }
        case .didUnmount:
            if let mount = event.mountPoint {
                mountedVolumePaths.removeAll { $0 == mount }
                nonLocalVolumePaths.remove(mount)
                recentWillUnmount[mount] = nil
                onDidUnmount?(mount)
            }
        case .diskAppeared, .diskDisappeared:
            break
        }
    }

    fileprivate func diskAppeared(_ snapshot: DiskSnapshot) {
        if let bsd = snapshot.bsdName { disksByBSDName[bsd] = snapshot }
        handle(VolumeEvent(kind: .diskAppeared, mountPoint: snapshot.volumePath, bsdName: snapshot.bsdName))
    }

    fileprivate func diskDisappeared(_ snapshot: DiskSnapshot) {
        if let bsd = snapshot.bsdName { disksByBSDName[bsd] = nil }
        handle(VolumeEvent(kind: .diskDisappeared, mountPoint: snapshot.volumePath, bsdName: snapshot.bsdName))
    }

    fileprivate func diskUnmountRequested(_ snapshot: DiskSnapshot) {
        guard let path = snapshot.volumePath else { return }
        handle(VolumeEvent(kind: .willUnmount, mountPoint: path, bsdName: snapshot.bsdName))
    }

    // MARK: NSWorkspace

    private func startWorkspaceObservers() {
        let center = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, VolumeEvent.Kind)] = [
            (NSWorkspace.didMountNotification, .didMount),
            (NSWorkspace.willUnmountNotification, .willUnmount),
            (NSWorkspace.didUnmountNotification, .didUnmount),
        ]
        for (name, kind) in pairs {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL
                let path = (url?.path ?? note.userInfo?["NSDevicePath"] as? String).map(Self.normalize)
                MainActor.assumeIsolated {
                    self?.handle(VolumeEvent(kind: kind, mountPoint: path))
                }
            }
            workspaceObservers.append(token)
        }
    }

    // MARK: DiskArbitration

    private func startDiskArbitration() {
        guard let session = DASessionCreate(kCFAllocatorDefault) else { return }
        self.session = session
        // The session holds a raw pointer to self; keep self alive until `stop()`.
        let retained = Unmanaged.passRetained(self)
        retainedSelf = retained
        let context = retained.toOpaque()

        DARegisterDiskAppearedCallback(session, nil, { disk, context in
            guard let context else { return }
            let snapshot = DiskSnapshot.capture(disk)
            let monitor = Unmanaged<VolumeLifecycleMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.diskAppeared(snapshot) }
        }, context)

        DARegisterDiskDisappearedCallback(session, nil, { disk, context in
            guard let context else { return }
            let snapshot = DiskSnapshot.capture(disk)
            let monitor = Unmanaged<VolumeLifecycleMonitor>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { monitor.diskDisappeared(snapshot) }
        }, context)

        DARegisterDiskUnmountApprovalCallback(session, nil, { disk, context in
            guard let context else { return nil }
            let snapshot = DiskSnapshot.capture(disk)
            let monitor = Unmanaged<VolumeLifecycleMonitor>.fromOpaque(context).takeUnretainedValue()
            // Approve immediately; prepare_eject runs asynchronously and surfaces blockers.
            MainActor.assumeIsolated { monitor.diskUnmountRequested(snapshot) }
            return nil
        }, context)

        // Callbacks run on the main queue, so `MainActor.assumeIsolated` above is valid.
        DASessionSetDispatchQueue(session, DispatchQueue.main)
    }
}
