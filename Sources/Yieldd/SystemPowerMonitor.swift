import Foundation
import IOKit
import IOKit.pwr_mgt
import os

func readIOKitNumber(service name: String, property key: String) -> NSNumber? {
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching(name))
    guard service != 0 else { return nil }
    defer { IOObjectRelease(service) }
    return IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber
}

final class SystemPowerMonitor: @unchecked Sendable {
    private let queueKey = DispatchSpecificKey<UInt8>(), queue: DispatchQueue
    private let onWillSleep: @Sendable () -> Void, onDidWake: @Sendable () -> Void
    private let lock = NSLock()
    private var box: CallbackBox?, stopped = false

    // All IOKit callbacks and teardown run serialized on `queue`, so `rootPort` is never closed before `IOAllowPowerChange`.
    private final class CallbackBox: @unchecked Sendable {
        var rootPort: io_connect_t = 0
        var notifyPort: IONotificationPortRef?
        var notifier: io_object_t = 0
        var active = true
        let onWillSleep: @Sendable () -> Void
        let onDidWake: @Sendable () -> Void

        init(onWillSleep: @escaping @Sendable () -> Void, onDidWake: @escaping @Sendable () -> Void) {
            self.onWillSleep = onWillSleep
            self.onDidWake = onDidWake
        }

        func handle(messageType: natural_t, argument: UnsafeMutableRawPointer?) {
            guard active, rootPort != 0 else { return }
            let id = Int(bitPattern: argument)
            switch messageType {
            case kIOMessageCanSystemSleep:
                IOAllowPowerChange(rootPort, id)
            case kIOMessageSystemWillSleep:
                onWillSleep()
                IOAllowPowerChange(rootPort, id)
            case kIOMessageSystemHasPoweredOn:
                onDidWake()
            default:
                break
            }
        }

        func tearDownOnQueue() {
            guard active else { return }
            active = false
            if notifier != 0 {
                IODeregisterForSystemPower(&notifier)
                notifier = 0
            }
            if let port = notifyPort {
                IONotificationPortSetDispatchQueue(port, nil)
                IONotificationPortDestroy(port)
                notifyPort = nil
            }
            if rootPort != 0 {
                IOServiceClose(rootPort)
                rootPort = 0
            }
        }
    }

    init(onWillSleep: @escaping @Sendable () -> Void, onDidWake: @escaping @Sendable () -> Void) {
        let q = DispatchQueue(label: "dev.yieldd.agent.system-power")
        q.setSpecific(key: queueKey, value: 1)
        self.queue = q; self.onWillSleep = onWillSleep; self.onDidWake = onDidWake
    }

    func start() -> Bool {
        lock.withLock {
            guard !stopped, box == nil else { return box != nil }
            let newBox = CallbackBox(onWillSleep: onWillSleep, onDidWake: onDidWake)
            let refcon = Unmanaged.passRetained(newBox).toOpaque()
            var port: IONotificationPortRef?, object: io_object_t = 0
            let connect = IORegisterForSystemPower(refcon, &port, { refcon, _, msgType, msgArg in
                guard let refcon else { return }
                Unmanaged<CallbackBox>.fromOpaque(refcon).takeUnretainedValue().handle(messageType: msgType, argument: msgArg)
            }, &object)
            guard connect != 0, let port else { Unmanaged<CallbackBox>.fromOpaque(refcon).release(); return false }
            newBox.rootPort = connect; newBox.notifyPort = port; newBox.notifier = object
            IONotificationPortSetDispatchQueue(port, queue)
            box = newBox
            return true
        }
    }

    func stop() {
        let activeBox: CallbackBox? = lock.withLock {
            stopped = true
            let current = box
            box = nil
            return current
        }
        guard let activeBox else { return }
        // Balance the passRetained from start() only after tearing down the notification port on `queue`.
        let cleanup = {
            activeBox.tearDownOnQueue()
            Unmanaged.passUnretained(activeBox).release()
        }
        if DispatchQueue.getSpecific(key: queueKey) != nil { cleanup() } else { queue.sync(execute: cleanup) }
    }

    deinit { stop() }

    static func isDarkWakeCapabilities(_ capabilities: UInt32?) -> Bool {
        capabilities.map { ($0 & 0x1) != 0 && ($0 & 0x2) == 0 } ?? false
    }

    private static let darkWakeCache = OSAllocatedUnfairLock(initialState: (value: false, updatedAt: -TimeInterval.infinity))
    static func invalidateDarkWakeCache() { darkWakeCache.withLock { $0.updatedAt = -.infinity } }

    static func isDarkWake() -> Bool {
        darkWakeCache.withLock { cache in
            let now = continuousMonotonicSeconds()
            if now - cache.updatedAt >= 2 {
                cache = (isDarkWakeCapabilities(readIOKitNumber(service: "IOPMrootDomain", property: "System Capabilities")?.uint32Value), now)
            }
            return cache.value
        }
    }
}

private let kIOMessageCanSystemSleep: natural_t = 0xE000_0270
private let kIOMessageSystemWillSleep: natural_t = 0xE000_0280
private let kIOMessageSystemHasPoweredOn: natural_t = 0xE000_0300

enum SystemPowerMonitorError: Error, LocalizedError {
    case registrationFailed
    var errorDescription: String? {
        "Failed to register for macOS system sleep notifications; refusing to admit connected runners without sleep protection."
    }
}
