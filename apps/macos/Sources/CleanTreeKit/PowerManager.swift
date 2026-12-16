import AppKit
import Foundation
import IOKit.pwr_mgt
import Observation

// MARK: - Keep Awake mode

/// Manual Keep Awake choices. Timed modes expire back to `.off`.
public enum KeepAwakeMode: String, CaseIterable, Sendable, Codable, Identifiable, Hashable {
    case off
    case minutes30
    case hour1
    case hours2
    case indefinite
    case whileExternalMounted

    public var id: String { rawValue }

    /// Duration for timed modes; `nil` for open-ended modes.
    public var duration: TimeInterval? {
        switch self {
        case .minutes30: return 30 * 60
        case .hour1: return 60 * 60
        case .hours2: return 2 * 60 * 60
        case .off, .indefinite, .whileExternalMounted: return nil
        }
    }

    public var shortLabel: String {
        switch self {
        case .off: return "Off"
        case .minutes30: return "30m"
        case .hour1: return "1h"
        case .hours2: return "2h"
        case .indefinite: return "Indefinite"
        case .whileExternalMounted: return "While SSD Mounted"
        }
    }

    public var displayName: String {
        switch self {
        case .off: return "Off"
        case .minutes30: return "30 minutes"
        case .hour1: return "1 hour"
        case .hours2: return "2 hours"
        case .indefinite: return "Until turned off"
        case .whileExternalMounted: return "While an external SSD is mounted"
        }
    }
}

// MARK: - Assertion backend

/// Creates and releases system sleep assertions. The IOKit implementation is used in the app;
/// tests inject a mock so they never hold real power assertions.
@MainActor
public protocol PowerAssertionProviding: AnyObject {
    /// Returns an assertion identifier, or `nil` if the system refused the assertion.
    func createAssertion(reason: String) -> UInt32?
    func createAssertion(reason: String, timeoutSeconds: TimeInterval?) -> UInt32?
    func updateAssertionTimeout(_ id: UInt32, timeoutSeconds: TimeInterval?)
    func releaseAssertion(_ id: UInt32)
}

public extension PowerAssertionProviding {
    func createAssertion(reason: String, timeoutSeconds: TimeInterval?) -> UInt32? {
        createAssertion(reason: reason)
    }

    func updateAssertionTimeout(_ id: UInt32, timeoutSeconds: TimeInterval?) {}
}

/// `IOPMAssertionCreateWithName` / `IOPMAssertionCreateWithProperties` with
/// `kIOPMAssertionTypePreventUserIdleSystemSleep`.
@MainActor
public final class IOKitPowerAssertionProvider: PowerAssertionProviding {
    public init() {}

    public func createAssertion(reason: String) -> UInt32? {
        createAssertion(reason: reason, timeoutSeconds: nil)
    }

    public func createAssertion(reason: String, timeoutSeconds: TimeInterval?) -> UInt32? {
        var assertionID = IOPMAssertionID(0)
        if let timeoutSeconds, timeoutSeconds > 0 {
            let props: [String: Any] = [
                kIOPMAssertionTypeKey: kIOPMAssertionTypePreventUserIdleSystemSleep,
                kIOPMAssertionLevelKey: kIOPMAssertionLevelOn,
                kIOPMAssertionNameKey: reason,
                kIOPMAssertionTimeoutKey: timeoutSeconds,
                kIOPMAssertionTimeoutActionKey: kIOPMAssertionTimeoutActionRelease,
            ]
            let result = IOPMAssertionCreateWithProperties(props as CFDictionary, &assertionID)
            return result == kIOReturnSuccess ? assertionID : nil
        }
        let result = IOPMAssertionCreateWithName(
            kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
            IOPMAssertionLevel(kIOPMAssertionLevelOn),
            reason as CFString,
            &assertionID
        )
        return result == kIOReturnSuccess ? assertionID : nil
    }

    public func updateAssertionTimeout(_ id: UInt32, timeoutSeconds: TimeInterval?) {
        let value: CFTimeInterval = timeoutSeconds.map { max(1, $0) } ?? 0
        IOPMAssertionSetProperty(IOPMAssertionID(id), kIOPMAssertionTimeoutKey as CFString, value as CFNumber)
    }

    public func releaseAssertion(_ id: UInt32) {
        IOPMAssertionRelease(IOPMAssertionID(id))
    }
}

// MARK: - Power manager

/// Built-in Keep Awake. Holds at most one `PreventUserIdleSystemSleep` assertion whenever
/// either flag asks for it:
/// - `autoAwakeDuringJobs` while daemon jobs, scans or transfers run;
/// - `manualMode` (timed, indefinite, or while an external drive is mounted).
@MainActor
@Observable
public final class PowerManager {
    public var autoAwakeDuringJobs: Bool {
        didSet {
            defaults?.set(autoAwakeDuringJobs, forKey: Self.autoAwakeKey)
            reevaluate()
        }
    }

    public private(set) var manualMode: KeepAwakeMode = .off
    public private(set) var manualExpiresAt: Date?
    public private(set) var isJobActive = false
    public private(set) var isExternalDriveMounted = false
    public private(set) var remainingTimeText: String?
    public private(set) var activeReason: String?
    private var assertionID: UInt32?
    private var assertionIsTimed = false
    private var timedModeAtAssertion: KeepAwakeMode?

    public var isAssertionActive: Bool { assertionID != nil }

    /// True when the assertion is held because a job is running (auto mode).
    public var isHeldForJobs: Bool { isAssertionActive && autoAwakeDuringJobs && isJobActive }

    @ObservationIgnored private let provider: any PowerAssertionProviding
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let defaults: UserDefaults?
    @ObservationIgnored private let schedulesTimers: Bool
    @ObservationIgnored private var tickTask: Task<Void, Never>?

    static let autoAwakeKey = "CleanTree.keepAwake.autoDuringJobs"

    /// - Parameters:
    ///   - provider: assertion backend; defaults to IOKit.
    ///   - now: injectable clock for tests.
    ///   - defaults: persistence for `autoAwakeDuringJobs`; `nil` disables persistence.
    ///   - schedulesTimers: when false, expiry is only checked through `tick()` (tests).
    ///   - observesTermination: releases the assertion on `NSApplication.willTerminateNotification`.
    public init(
        provider: (any PowerAssertionProviding)? = nil,
        now: @escaping @MainActor () -> Date = { Date() },
        defaults: UserDefaults? = .standard,
        schedulesTimers: Bool = true,
        observesTermination: Bool = true
    ) {
        self.provider = provider ?? IOKitPowerAssertionProvider()
        self.now = now
        self.defaults = defaults
        self.schedulesTimers = schedulesTimers
        if let stored = defaults?.object(forKey: Self.autoAwakeKey) as? Bool {
            self.autoAwakeDuringJobs = stored
        } else {
            self.autoAwakeDuringJobs = true
        }
        if observesTermination {
            NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.releaseAll()
                }
            }
        }
    }

    // MARK: Inputs

    public func setManualMode(_ mode: KeepAwakeMode) {
        manualMode = mode
        manualExpiresAt = mode.duration.map { now().addingTimeInterval($0) }
        reevaluate()
        rescheduleTicker()
    }

    public func updateJobActive(_ active: Bool) {
        guard isJobActive != active else { return }
        isJobActive = active
        reevaluate()
    }

    public func updateExternalDriveMounted(_ mounted: Bool) {
        guard isExternalDriveMounted != mounted else { return }
        isExternalDriveMounted = mounted
        reevaluate()
    }

    /// Turns every Keep Awake source off and releases the assertion (toggle off / quit).
    public func releaseAll() {
        manualMode = .off
        manualExpiresAt = nil
        isJobActive = false
        tickTask?.cancel()
        tickTask = nil
        releaseAssertion()
        remainingTimeText = nil
        activeReason = nil
    }

    /// Re-checks timed expiry and refreshes `remainingTimeText`.
    public func tick() {
        reevaluate()
    }

    // MARK: State machine

    /// Why the assertion should be held right now, or `nil` when it should not.
    public func desiredReason(at date: Date) -> String? {
        if autoAwakeDuringJobs && isJobActive {
            return "CleanTree is running a scan or transfer"
        }
        switch manualMode {
        case .off:
            return nil
        case .minutes30, .hour1, .hours2:
            guard let expires = manualExpiresAt, date < expires else { return nil }
            return "CleanTree Keep Awake (\(manualMode.displayName))"
        case .indefinite:
            return "CleanTree Keep Awake"
        case .whileExternalMounted:
            return isExternalDriveMounted ? "CleanTree Keep Awake while an external drive is mounted" : nil
        }
    }

    private func reevaluate() {
        let date = now()
        if let expires = manualExpiresAt, manualMode.duration != nil, date >= expires {
            manualMode = .off
            manualExpiresAt = nil
            tickTask?.cancel()
            tickTask = nil
        }
        let reason = desiredReason(at: date)
        if let reason {
            let timedOnly = !(autoAwakeDuringJobs && isJobActive) && manualMode.duration != nil
            let timeoutSeconds: TimeInterval? = timedOnly
                ? manualExpiresAt.map { max(1, $0.timeIntervalSince(date)) }
                : nil
            let desiredTimedMode: KeepAwakeMode? = timedOnly ? manualMode : nil
            if let existingID = assertionID {
                if timedOnly, timedModeAtAssertion != desiredTimedMode {
                    // Switching to a new manual timed duration: recreate so the kernel timer resets cleanly.
                    releaseAssertion()
                } else if assertionIsTimed != timedOnly {
                    // Transitioning between timed manual and open-ended/job assertions: update timeout in-place.
                    provider.updateAssertionTimeout(existingID, timeoutSeconds: timeoutSeconds)
                    assertionIsTimed = timedOnly
                    timedModeAtAssertion = desiredTimedMode
                }
            }
            if assertionID == nil {
                assertionID = provider.createAssertion(reason: reason, timeoutSeconds: timeoutSeconds)
                assertionIsTimed = timedOnly && assertionID != nil
                timedModeAtAssertion = assertionID == nil ? nil : desiredTimedMode
            }
            activeReason = assertionID == nil ? nil : reason
        } else {
            releaseAssertion()
            activeReason = nil
        }
        remainingTimeText = Self.remainingText(until: manualExpiresAt, now: date, mode: manualMode)
    }

    private func releaseAssertion() {
        if let id = assertionID {
            provider.releaseAssertion(id)
            assertionID = nil
        }
        assertionIsTimed = false
        timedModeAtAssertion = nil
    }

    private func rescheduleTicker() {
        tickTask?.cancel()
        tickTask = nil
        guard schedulesTimers, manualMode.duration != nil else { return }
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled, let self else { return }
                self.tick()
                if self.manualMode.duration == nil { return }
            }
        }
    }

    /// "1h 05m left", "12m left", "<1m left", or mode labels for open-ended modes.
    public static func remainingText(until expires: Date?, now: Date, mode: KeepAwakeMode) -> String? {
        switch mode {
        case .off:
            return nil
        case .indefinite:
            return "On until turned off"
        case .whileExternalMounted:
            return "On while SSD mounted"
        case .minutes30, .hour1, .hours2:
            guard let expires else { return nil }
            let seconds = max(0, Int(expires.timeIntervalSince(now).rounded(.up)))
            if seconds < 60 { return "<1m left" }
            let minutes = (seconds + 59) / 60
            if minutes >= 60 {
                return String(format: "%dh %02dm left", minutes / 60, minutes % 60)
            }
            return "\(minutes)m left"
        }
    }
}
