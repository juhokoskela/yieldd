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

// The power queue owns sampling, the cache, and the discharge timer.
final class AgentPowerSource: @unchecked Sendable {
    static let statusDidChange = Notification.Name("dev.yieldd.agent.powerChanged")
    static let system = AgentPowerSource(
        notifications: [kIOPSNotifyPowerSource, kIOPSNotifyTimeRemaining],
        observeLowPowerMode: true, sampleDischarge: true,
        onStatusChange: { NotificationCenter.default.post(name: statusDidChange, object: nil) },
        readStatus: readSystemPowerStatus
    )

    private let queue = DispatchQueue(label: "dev.yieldd.agent.power")
    private let publication = DispatchQueue(label: "dev.yieldd.agent.power.changes")
    private struct Reading {
        let power: HostPowerStatus
        var time: TimeInterval?
    }
    private let cache = OSAllocatedUnfairLock<Reading?>(initialState: nil)
    private var discharge = ACDischargeObservation()
    private var sampler: DispatchSourceTimer?
    private var tokens: [Int32] = []
    private let refreshTTL: TimeInterval?
    private let observeLowPowerMode: Bool
    private let sampleDischarge: Bool
    private let currentTime: @Sendable () -> TimeInterval
    private let readStatus: @Sendable () -> HostPowerStatus
    private let onStatusChange: @Sendable () -> Void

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
         sampleDischarge: Bool = false,
         currentTime: @escaping @Sendable () -> TimeInterval = continuousMonotonicSeconds,
         onStatusChange: @escaping @Sendable () -> Void = {},
         readStatus: @escaping @Sendable () -> HostPowerStatus) {
        self.readStatus = readStatus
        self.refreshTTL = refreshTTL
        self.observeLowPowerMode = observeLowPowerMode
        self.currentTime = currentTime
        self.sampleDischarge = sampleDischarge
        self.onStatusChange = onStatusChange
        queue.sync {
            for name in notifications {
                var token: Int32 = 0
                if notify_register_dispatch(name, &token, queue, { [weak self] _ in
                    guard let self else { return }
                    cache.withLock { $0?.time = nil }
                    sample()
                }) == NOTIFY_STATUS_OK {
                    tokens.append(token)
                }
            }
            _ = sample()
        }
    }

    @discardableResult
    private func sample() -> HostPowerStatus {
        let raw = readStatus()
        let now = currentTime()
        let next = sampleDischarge ? discharge.observe(raw, at: now) : raw
        if sampleDischarge && raw.source == .ac && (raw.batteryPercent != nil || raw.drainingOnAC) {
            if sampler == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                let interval = refreshTTL ?? 10
                timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(min(1, interval / 10) * 1000)))
                timer.setEventHandler { [weak self] in _ = self?.sample() }
                sampler = timer
                timer.resume()
            }
        } else {
            sampler?.cancel()
            sampler = nil
        }
        let changed = cache.withLock { previous in
            defer { previous = Reading(power: next, time: now) }
            return previous.map { $0.power != next } ?? false
        }
        if changed { publication.async(execute: onStatusChange) }
        return next
    }

    func status() -> HostPowerStatus {
        func fresh() -> HostPowerStatus? {
            guard !tokens.isEmpty, let value = cache.withLock({ $0 }), let time = value.time else { return nil }
            if let refreshTTL, currentTime() - time >= refreshTTL { return nil }
            return value.power
        }
        let base = fresh() ?? queue.sync {
            if let value = fresh() { return value }
            return sample()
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
        sampler?.cancel()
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
