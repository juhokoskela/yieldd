import Foundation
import IOKit
import IOKit.ps
import notify
import os

enum HostPowerSource: String, Codable, Equatable, Sendable { case ac, battery, unknown }

struct HostPowerStatus: Codable, Equatable, Sendable {
    let source: HostPowerSource, batteryPercent: Int?, lowPowerMode: Bool, drainingOnAC: Bool
    static let unknown = HostPowerStatus(source: .unknown, batteryPercent: nil, lowPowerMode: false, drainingOnAC: false)
}

final class AgentPowerSource: @unchecked Sendable {
    static let statusDidChange = Notification.Name("dev.yieldd.agent.powerChanged")
    static let system = AgentPowerSource(
        notifications: [kIOPSNotifyPowerSource, kIOPSNotifyTimeRemaining], observeLowPowerMode: true,
        onStatusChange: { NotificationCenter.default.post(name: statusDidChange, object: nil) }, readStatus: readSystemPowerStatus
    )

    private let queue = DispatchQueue(label: "dev.yieldd.agent.power")
    private let publication = DispatchQueue(label: "dev.yieldd.agent.power.changes")
    private let cache = OSAllocatedUnfairLock<(power: HostPowerStatus, time: TimeInterval?)?>(initialState: nil)
    private var discharge = ACDischargeObservation(), sampler: DispatchSourceTimer?, tokens: [Int32] = []
    private let refreshTTL: TimeInterval?, observeLowPowerMode: Bool
    private let currentTime: @Sendable () -> TimeInterval, readStatus: @Sendable () -> HostPowerStatus, onStatusChange: @Sendable () -> Void

    init(notifications: [String], refreshTTL: TimeInterval? = 10, observeLowPowerMode: Bool = false,
         currentTime: @escaping @Sendable () -> TimeInterval = continuousMonotonicSeconds,
         onStatusChange: @escaping @Sendable () -> Void = {}, readStatus: @escaping @Sendable () -> HostPowerStatus) {
        self.readStatus = readStatus; self.refreshTTL = refreshTTL; self.observeLowPowerMode = observeLowPowerMode
        self.currentTime = currentTime; self.onStatusChange = onStatusChange
        queue.sync {
            for name in notifications {
                var token: Int32 = 0
                if notify_register_dispatch(name, &token, queue, { [weak self] _ in
                    guard let self else { return }
                    cache.withLock { $0?.time = nil }; _ = sample()
                }) == NOTIFY_STATUS_OK { tokens.append(token) }
            }
            _ = sample()
        }
    }

    @discardableResult
    private func sample() -> HostPowerStatus {
        let raw = readStatus(), now = currentTime(), next = discharge.observe(raw, at: now)
        if raw.source == .ac && (raw.batteryPercent != nil || raw.drainingOnAC) {
            if sampler == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue), interval = refreshTTL ?? 10
                timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(Int(min(1, interval / 10) * 1000)))
                timer.setEventHandler { [weak self] in _ = self?.sample() }
                sampler = timer; timer.resume()
            }
        } else { sampler?.cancel(); sampler = nil }
        let changed = cache.withLock { prev -> Bool in
            defer { prev = (next, now) }
            return prev.map { $0.power != next } ?? false
        }
        if changed { publication.async(execute: onStatusChange) }
        return next
    }

    func status() -> HostPowerStatus {
        func fresh() -> HostPowerStatus? {
            guard !tokens.isEmpty, let value = cache.withLock({ $0 }), let time = value.time else { return nil }
            return refreshTTL.map { currentTime() - time >= $0 } == true ? nil : value.power
        }
        let base = fresh() ?? queue.sync { fresh() ?? sample() }
        guard observeLowPowerMode else { return base }
        let liveLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        return liveLowPower == base.lowPowerMode ? base
            : HostPowerStatus(source: base.source, batteryPercent: base.batteryPercent, lowPowerMode: liveLowPower, drainingOnAC: base.drainingOnAC)
    }

    deinit { sampler?.cancel(); for token in tokens { notify_cancel(token) } }

    private static func readSystemPowerStatus() -> HostPowerStatus {
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return HostPowerStatus(source: .unknown, batteryPercent: nil, lowPowerMode: lowPower, drainingOnAC: false)
        }
        let sourceType = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?
        let source: HostPowerSource = sourceType == kIOPSBatteryPowerValue ? .battery : (sourceType == kIOPSACPowerValue ? .ac : .unknown)
        var percent: Int?, hasInternalBattery = false
        for item in (IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]) ?? [] {
            guard let desc = IOPSGetPowerSourceDescription(info, item)?.takeUnretainedValue() as? [String: Any] else { continue }
            let isInternal = (desc[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
            if isInternal { hasInternalBattery = true }
            if (percent == nil || isInternal), let cur = desc[kIOPSCurrentCapacityKey] as? Int, let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 {
                percent = max(0, min(100, (cur * 100) / maxCap))
            }
        }
        let draining = source == .ac && hasInternalBattery
            && (readIOKitNumber(service: "AppleSmartBattery", property: "InstantAmperage").map { Int64(bitPattern: $0.uint64Value) < -100 } ?? false)
        return HostPowerStatus(source: source, batteryPercent: percent, lowPowerMode: lowPower, drainingOnAC: draining)
    }
}

struct ACDischargeObservation {
    private var began: TimeInterval?, lastSample: TimeInterval?

    mutating func observe(_ sample: HostPowerStatus, at now: TimeInterval) -> HostPowerStatus {
        guard sample.source == .ac && sample.drainingOnAC else { began = nil; lastSample = nil; return sample }
        if let lastSample, now - lastSample > 30 || now < lastSample { began = nil }
        lastSample = now
        let start = began ?? now; began = start
        return HostPowerStatus(source: sample.source, batteryPercent: sample.batteryPercent, lowPowerMode: sample.lowPowerMode, drainingOnAC: now - start >= 20)
    }
}
