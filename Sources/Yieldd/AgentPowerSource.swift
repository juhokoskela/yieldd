import notify
import Foundation
import IOKit
import IOKit.ps
import os

enum HostPowerSource: String, Codable, Equatable, Sendable {
    case ac, battery, unknown
}

struct HostPowerStatus: Codable, Equatable, Sendable {
    let source: HostPowerSource
    let batteryPercent: Int?
    let lowPowerMode: Bool
    let drainingOnAC: Bool

    static let unknown = HostPowerStatus(source: .unknown, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false)
}

final class AgentPowerSource: Sendable {
    static let statusDidChange = Notification.Name("dev.yieldd.agent.powerChanged")

    static let system: AgentPowerSource = {
        let discharge = OSAllocatedUnfairLock(initialState: ACDischargeObservation())
        return AgentPowerSource(
        notifications: [kIOPSNotifyPowerSource, kIOPSNotifyTimeRemaining],
        refreshTTL: 10,
        observeLowPowerMode: true,
        onStatusChange: { NotificationCenter.default.post(name: statusDidChange, object: nil) },
        readStatus: {
            let status = readSystemPowerStatus()
            return discharge.withLock { $0.observe(status, at: continuousMonotonicSeconds()) }
        })
    }()

    private struct CachedState {
        var status: HostPowerStatus
        var updatedAt: TimeInterval
    }

    private let state: OSAllocatedUnfairLock<CachedState>
    private let refreshLock = NSLock()
    private let tokens: [Int32]
    private let refreshTTL: TimeInterval?
    private let observeLowPowerMode: Bool
    private let currentTime: @Sendable () -> TimeInterval
    private let readStatus: @Sendable () -> HostPowerStatus

    convenience init(notification: String, read: @escaping @Sendable () -> Bool) {
        self.init(
            notifications: [notification],
            refreshTTL: nil,
            observeLowPowerMode: false,
            readStatus: {
                HostPowerStatus(source: read() ? .battery : .ac, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false)
            }
        )
    }

    init(notifications: [String],
         refreshTTL: TimeInterval? = 10,
         observeLowPowerMode: Bool = false,
         currentTime: @escaping @Sendable () -> TimeInterval = continuousMonotonicSeconds,
         onStatusChange: @escaping @Sendable () -> Void = {},
         readStatus: @escaping @Sendable () -> HostPowerStatus) {
        self.readStatus = readStatus
        self.refreshTTL = refreshTTL
        self.observeLowPowerMode = observeLowPowerMode
        self.currentTime = currentTime
        state = OSAllocatedUnfairLock(initialState: CachedState(status: .unknown, updatedAt: -.infinity))
        let queue = DispatchQueue(label: "dev.yieldd.agent.power")
        let refreshCache: @Sendable () -> HostPowerStatus = { [refreshLock, state, readStatus, currentTime] in
            refreshLock.withLock {
                let current = readStatus()
                state.withLock { $0 = CachedState(status: current, updatedAt: currentTime()) }
                return current
            }
        }
        // TTL reads update the cache independently. Compare notifications with the last
        // published observation so a racing TTL refresh cannot hide a real transition.
        let published = OSAllocatedUnfairLock<HostPowerStatus?>(initialState: nil)
        var registered: [Int32] = []
        for name in notifications {
            var registration: Int32 = 0
            let result = notify_register_dispatch(name, &registration, queue) { _ in
                let current = refreshCache()
                let changed = published.withLock { previous in
                    defer { previous = current }
                    return previous != current
                }
                if changed { onStatusChange() }
            }
            if result == NOTIFY_STATUS_OK {
                registered.append(registration)
            }
        }
        tokens = registered
        queue.sync {
            let current = refreshCache()
            published.withLock { $0 = current }
        }

    }

    func status() -> HostPowerStatus {
        let now = currentTime()
        let base: HostPowerStatus
        if tokens.isEmpty {
            base = readStatus()
        } else if let refreshTTL {
            let cached = state.withLock { $0 }
            if now - cached.updatedAt >= refreshTTL {
                // Serialize TTL refreshes so concurrent callers do not stampede powerd.
                base = refreshLock.withLock {
                    let latest = state.withLock { $0 }
                    let checkNow = currentTime()
                    if checkNow - latest.updatedAt < refreshTTL {
                        return latest.status
                    }
                    let refreshed = readStatus()
                    state.withLock { $0 = CachedState(status: refreshed, updatedAt: checkNow) }
                    return refreshed
                }
            } else {
                base = cached.status
            }
        } else {
            base = state.withLock { $0.status }
        }
        guard observeLowPowerMode else { return base }
        let liveLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard liveLowPower != base.lowPowerMode else { return base }
        return HostPowerStatus(
            source: base.source,
            batteryPercent: base.batteryPercent,
            lowPowerMode: liveLowPower,
            drainingOnAC: base.drainingOnAC
        )
    }

    func onBattery() -> Bool {
        status().source == .battery
    }

    deinit {
        for token in tokens { notify_cancel(token) }
    }

    private static func readSystemPowerStatus() -> HostPowerStatus {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return HostPowerStatus(source: .unknown, batteryPercent: nil, lowPowerMode: lowPower, drainingOnAC: false)
        }
        let sourceType = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let source: HostPowerSource
        if sourceType == kIOPSBatteryPowerValue {
            source = .battery
        } else if sourceType == kIOPSACPowerValue {
            source = .ac
        } else {
            source = .unknown
        }
        var percent: Int?
        var hasInternalBattery = false
        if let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] {
            for item in list {
                guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else { continue }
                if (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType {
                    hasInternalBattery = true
                }
                if (percent == nil || (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType),
                   let current = desc[kIOPSCurrentCapacityKey] as? Int,
                   let maxCap = desc[kIOPSMaxCapacityKey] as? Int,
                   maxCap > 0 {
                    percent = max(0, min(100, (current * 100) / maxCap))
                }
            }
        }
        let drainingOnAC = source == .ac && hasInternalBattery && isSmartBatteryDraining()
        return HostPowerStatus(source: source, batteryPercent: percent, lowPowerMode: lowPower, drainingOnAC: drainingOnAC)
    }

    private static func isSmartBatteryDraining() -> Bool {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return false }
        defer { IOObjectRelease(service) }
        guard let raw = IORegistryEntryCreateCFProperty(service, "InstantAmperage" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else {
            return false
        }
        // Require > 100 mA discharge to avoid flapping near 0 mA when full on AC.
        return Int64(bitPattern: raw.uint64Value) < -100
    }
}

struct ACDischargeObservation {
    private var began: TimeInterval?
    private var lastSample: TimeInterval?
    // Require two normal (ten-second) cache intervals of observed discharge.
    mutating func observe(_ sample: HostPowerStatus, at now: TimeInterval) -> HostPowerStatus {
        guard sample.source == .ac && sample.drainingOnAC else {
            began = nil
            lastSample = nil
            return sample
        }
        if let lastSample, now - lastSample > 30 || now < lastSample { began = nil }
        lastSample = now
        let start = began ?? now
        began = start
        return HostPowerStatus(source: sample.source, batteryPercent: sample.batteryPercent,
                               lowPowerMode: sample.lowPowerMode, drainingOnAC: now - start >= 20)
    }
}
