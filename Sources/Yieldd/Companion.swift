import AppKit
import notify
import Observation
import ServiceManagement
import SwiftUI

@MainActor
@Observable
final class CompanionModel {
    private(set) var snapshot: AgentControlSnapshot?
    private(set) var unavailableReport: AgentStatusReport?
    private(set) var error: String?
    private(set) var rejectedChange: String?
    private(set) var changing = false
    private(set) var checking = true
    private(set) var recordedFailure: AgentReportedError?
    var receivesNotifications = false
    var historyChanged: (() -> Void)?
    private let defaults: UserDefaults
    private var dismissedFailure: Date?
    var visibleFailure: AgentReportedError? {
        guard let recordedFailure, dismissedFailure != recordedFailure.occurredAt else { return nil }
        return recordedFailure
    }

    func dismissFailure() {
        dismissedFailure = recordedFailure?.occurredAt
        defaults.set(dismissedFailure, forKey: "dismissedAgentFailureDate")
        historyChanged?()
    }

    private var revision = 0
    private var refreshing = false
    private var pendingRefresh = false
    private let request: @Sendable (String) throws -> AgentControlSnapshot
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    private let loadDiagnostics: @Sendable () -> AgentStatusReport?

    private let loadRecordedFailure: @Sendable () -> AgentReportedError?

    convenience init() {
        self.init(request: { try requestAgentControl($0, timeout: 3) },
                  loadDiagnostics: Self.defaultDiagnostics,
                  loadRecordedFailure: { try? AgentFailureStore(directory: yielddApplicationSupportDirectory()).load() })
    }

    init(request: @escaping @Sendable (String) throws -> AgentControlSnapshot,
         loadDiagnostics: @escaping @Sendable () -> AgentStatusReport? = { nil },
         loadRecordedFailure: @escaping @Sendable () -> AgentReportedError? = { nil },
         defaults: UserDefaults = .standard) {
        self.defaults = defaults
        dismissedFailure = defaults.object(forKey: "dismissedAgentFailureDate") as? Date
        self.request = request
        self.loadDiagnostics = loadDiagnostics
        self.loadRecordedFailure = loadRecordedFailure
    }

    private nonisolated static func defaultDiagnostics() -> AgentStatusReport? {
        guard let directory = try? yielddApplicationSupportDirectory(),
              let service = try? localAgentService() else { return nil }
        return connectedAgentStatus(
            registration: AgentRegistrationState(service.status()),
            directory: directory,
            request: { throw AgentControlError.unavailable }
        )
    }

    @discardableResult
    func update(_ command: String = "status") async -> String? {
        let refresh = command == "status"
        if changing || (refresh && refreshing) {
            if refresh { pendingRefresh = true }
            return nil
        }
        if refresh {
            refreshing = true
        } else {
            changing = true
            // A mutating command fetches a fresh snapshot from the agent, superseding any
            // earlier coalesced refresh request queued before this command began.
            pendingRefresh = false
        }
        revision += 1
        let current = revision
        var resultMessage: String?
        var needsOfflineDiagnostics = false
        do {
            let value: AgentControlSnapshot = try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async { [request] in
                    continuation.resume(with: Result { try request(command) })
                }
            }
            if current == revision {
                if !refresh { rejectedChange = nil }
                error = rejectedChange
                let changedInstance = snapshot == nil || snapshot?.instanceID != value.instanceID
                unavailableReport = nil
                if snapshot.map({ value.hasVisibleChanges(from: $0) }) ?? true { snapshot = value }
                checking = false
                if changedInstance {
                    historyTask?.cancel()
                    historyTask = Task { [weak self, loadRecordedFailure] in
                        let failure = await Task.detached(priority: .utility, operation: loadRecordedFailure).value
                        guard !Task.isCancelled, let self, let snapshot = self.snapshot,
                              snapshot.instanceID == value.instanceID, recordedFailure != failure else { return }
                        recordedFailure = failure
                        historyChanged?()
                    }
                }
            }
        } catch {
            if current == revision {
                if refresh {
                    snapshot = nil
                    historyTask?.cancel()
                    needsOfflineDiagnostics = true
                }
                let message = describeError(error)
                if !refresh, case AgentControlError.rejected = error { rejectedChange = message }
                self.error = message
                checking = false
                resultMessage = message
            }
        }
        if refresh { refreshing = false } else { changing = false }
        if pendingRefresh && !refreshing && !changing {
            pendingRefresh = false
            await update("status")
        }
        if needsOfflineDiagnostics && current == revision {
            let report = await diagnostics()
            if current == revision {
                unavailableReport = report
                recordedFailure = report?.lastFailure
                historyChanged?()
            }
        }
        return resultMessage
    }

    private func diagnostics() async -> AgentStatusReport? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async { [loadDiagnostics] in
                continuation.resume(returning: loadDiagnostics())
            }
        }
    }

    func dismissRejection() {
        if error == rejectedChange { error = nil }
        rejectedChange = nil
    }

    var runningCount: Int { snapshot?.workers.count(where: { $0.phase == .running }) ?? 0 }

    var idleRefreshInterval: Duration {
        guard !receivesNotifications, let snapshot else { return .seconds(60) }
        return snapshot.activeAssignments > 0 ? .seconds(5) : .seconds(30)
    }

    var admission: String {
        guard let snapshot else {
            if checking { return "Checking agent…" }
            if let report = unavailableReport {
                switch report.registration {
                case .requiresApproval: return "Approval required in Login Items"
                case .notRegistered where report.configuration == nil: return "Agent not enrolled"
                default: break
                }
            }
            return "Agent unavailable"
        }
        return snapshot.admissionSummary
    }
}

@MainActor
func runCompanion() {
    let app = NSApplication.shared
    let delegate = CompanionDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}

private struct AbortJobTarget {
    let worker: String
    let runner: String
}

@MainActor
final class CompanionDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model: CompanionModel
    private var item: NSStatusItem?
    private var settings: NSWindowController?
    private var logWindow: NSWindowController?
    private var polling: Task<Void, Never>?
    private var stateChangeToken: Int32?
    private var menuTimer: Timer?
    private weak var openMenu: NSMenu?
    private var lastIconSymbol: String?

    init(model: CompanionModel = CompanionModel()) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        item = statusItem
        model.historyChanged = { [weak self] in
            if let self, let menu = openMenu { menuNeedsUpdate(menu) }
        }
        updateIcon()

        let main = NSMenu()
        let application = NSMenu()
        application.addItem(command("Settings…", #selector(showSettings), key: ","))
        application.addItem(.separator())
        application.addItem(command("Quit yieldd", #selector(quit), key: "q"))
        main.addItem(withTitle: "yieldd", action: nil, keyEquivalent: "").submenu = application
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        main.addItem(withTitle: "Edit", action: nil, keyEquivalent: "").submenu = edit
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        main.addItem(withTitle: "Window", action: nil, keyEquivalent: "").submenu = window
        NSApp.mainMenu = main

        var token: Int32 = 0
        if notify_register_dispatch(agentStateChangedNotification, &token, .main, { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshPresentation()
            }
        }) == NOTIFY_STATUS_OK {
            model.receivesNotifications = true
            stateChangeToken = token
        }

        restartPolling()
    }

    private func restartPolling() {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                await refreshPresentation()
                let visible = openMenu != nil || settings?.window?.isVisible == true
                let delay = visible ? .seconds(5) : model.idleRefreshInterval
                do { try await Task.sleep(for: delay, tolerance: .seconds(1)) } catch { return }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        polling?.cancel()
        if let token = stateChangeToken {
            notify_cancel(token)
            stateChangeToken = nil
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings()
        return true
    }

    private func updateIcon() {
        guard let button = item?.button else { return }
        let workers = model.snapshot?.workers ?? []
        let running = model.runningCount
        let slotFault = workers.contains { $0.slotFault != nil }
        let issue = workers.contains { $0.connection == .retrying || $0.connection == .failed }
        let symbol: String
        if issue || slotFault || (model.snapshot == nil && !model.checking) { symbol = "exclamationmark.triangle" }
        else if model.snapshot?.paused == true { symbol = "pause.circle" }
        else if model.snapshot?.meetingMode == true { symbol = "person.wave.2" }
        else if running > 0 { symbol = "play.circle.fill" }
        else { symbol = "square.stack.3d.up" }
        let description = ["yieldd", model.admission, running > 0 ? "\(running) running" : nil, slotFault ? "Slot disabled" : nil, issue ? "Connection issue" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        guard button.toolTip != description || lastIconSymbol != symbol else { return }
        lastIconSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        image?.isTemplate = true
        button.image = image
        button.setAccessibilityLabel(description)
        button.toolTip = description
    }

    private func command(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu
        menuTimer?.invalidate()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self, let menu = self.openMenu, self.model.runningCount > 0 { self.menuNeedsUpdate(menu) }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        menuTimer = timer
        restartPolling()
    }

    func menuDidClose(_ menu: NSMenu) { openMenu = nil; menuTimer?.invalidate(); menuTimer = nil }


    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        menu.autoenablesItems = false
        let running = model.runningCount
        let title = running == 0 ? model.admission : "\(model.admission) · \(running) running"
        let summary = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        label.textColor = .labelColor
        label.sizeToFit()
        let inset: CGFloat = 14
        let header = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + inset * 2, height: label.frame.height + 10))
        label.setFrameOrigin(NSPoint(x: inset, y: 5))
        header.addSubview(label)
        summary.view = header
        menu.addItem(summary)
        if let snapshot = model.snapshot {
            if let memory = snapshot.memory {
                let reservedGiB = Double(memory.reservedBytes) / 1_073_741_824
                let budgetGiB = Double(memory.budgetBytes) / 1_073_741_824
                var resourceParts = [String(format: "%.0f/%.0f GiB RAM", reservedGiB, budgetGiB)]
                if memory.pressure != .normal { resourceParts.append("\(memory.pressure.rawValue) pressure") }
                if let thermal = snapshot.thermalState, thermal.isElevated { resourceParts.append("thermal \(thermal.rawValue)") }
                let resourceInfo = NSMenuItem(title: resourceParts.joined(separator: " · "), action: nil, keyEquivalent: "")
                resourceInfo.isEnabled = false
                menu.addItem(resourceInfo)
            }
            for worker in snapshot.workers {
                let several = snapshot.workers.contains { $0.id != worker.id && $0.platform == worker.platform }
                let title = worker.platform == .macOS ? "macOS" : "Linux"
                var phase = worker.reclaiming == true ? "Stopping…" : worker.phase.menuDescription
                if worker.phase == .running, let startedAt = worker.jobStartedAt {
                    let minutes = max(0, Int(Date().timeIntervalSince(startedAt) / 60))
                    phase += minutes > 0 ? " (\(minutes)m)" : " (<1m)"
                }
                let row = NSMenuItem(title: several ? "\(title) · Slot \(worker.slot + 1)" : title, action: nil, keyEquivalent: "")
                let connection: String? = switch worker.connection {
                case .connecting: snapshot.paused && worker.phase == .idle ? nil : "Connecting"
                case .retrying: "Reconnecting"
                case .failed: "Connection failed"
                case .connected: nil
                }
                let showPhase = worker.phase != .idle || connection == nil
                var activity: [String] = []
                if worker.slotFault != nil {
                    activity.append("Slot disabled")
                } else {
                    if showPhase { activity.append(phase) }
                    if let connection { activity.append(connection) }
                }
                if snapshot.meetingMode == true && worker.finishingForMeeting == true { activity.append("Finishing in Meeting Mode") }
                if let repository = worker.repository { activity.append(repository) }
                if worker.quotaWarning != nil { activity.append("CPU quota unconfirmed") }
                row.subtitle = activity.joined(separator: " · ")
                row.setAccessibilityLabel([row.title, row.subtitle].compactMap { $0 }.joined(separator: ", "))
                let details = NSMenu()
                details.autoenablesItems = false
                let contact = worker.lastContactAt.map { "Last contact " + $0.formatted(.relative(presentation: .named)) }
                for line in [worker.runner, contact, worker.slotFault, worker.quotaWarning, worker.lastInterruption?.summary].compactMap({ $0 }) {
                    let info = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                    info.isEnabled = false
                    details.addItem(info)
                }
                if !details.items.isEmpty { details.addItem(.separator()) }
                if let runURL = worker.githubRunURL {
                    let openRun = command("Open GitHub Run…", #selector(openURL(_:)))
                    openRun.representedObject = runURL
                    details.addItem(openRun)
                }
                if let stopURL = worker.lastInterruption?.runURL, stopURL != worker.githubRunURL {
                    let item = command("Open Interrupted Run…", #selector(openURL(_:)))
                    item.representedObject = stopURL
                    details.addItem(item)
                }
                if let runner = worker.runner, worker.canStop {
                    let abort = command(worker.phase == .running ? "Abort Job" : "Stop Runner", #selector(abortWorkerJob(_:)))
                    abort.subtitle = "Stops this runner without pausing yieldd"
                    abort.representedObject = AbortJobTarget(worker: worker.id, runner: runner)
                    abort.isEnabled = !model.changing
                    details.addItem(abort)
                }
                let copy = command("Copy Runner Details", #selector(copyText(_:)))
                copy.representedObject = [worker.id, row.subtitle, worker.runner, worker.githubRunURL?.absoluteString, contact, worker.slotFault, worker.quotaWarning, worker.lastInterruption?.summary, worker.lastInterruption?.runURL?.absoluteString]
                    .compactMap { $0 }.joined(separator: "\n")
                details.addItem(copy)
                row.submenu = details
                menu.addItem(row)
            }
            menu.addItem(.separator())
            let manual = snapshot.manuallyPaused ?? snapshot.paused
            let hostBlocksAdmission = snapshot.admissionReasons?.contains { ![.manual, .timedPause, .meetingMode, .reclaiming].contains($0) } == true || snapshot.pausedByBattery == true
            let toggleTitle = manual ? (hostBlocksAdmission ? "Clear Manual Pause" : "Resume New Jobs") : "Pause New Jobs"
            let toggle = command(toggleTitle, manual ? #selector(resumeJobs) : #selector(pauseJobs))
            if snapshot.pausedByBattery == true && !manual {
                toggle.subtitle = "Stay paused when power is connected"
            }
            toggle.isEnabled = !model.changing
            menu.addItem(toggle)
            let stoppable = snapshot.workers.filter(\.canStop)
            if !stoppable.isEmpty {
                let reclaim = command("Reclaim Compute Now", #selector(reclaimCompute))
                reclaim.subtitle = "Pause new jobs and stop \(stoppable.count) active runner(s)"
                reclaim.isEnabled = !model.changing
                menu.addItem(reclaim)
            }
            if !manual {
                let timed = NSMenuItem(title: "Pause Temporarily", action: nil, keyEquivalent: "")
                let timedMenu = NSMenu()
                timedMenu.autoenablesItems = false
                let pause30 = command("For 30 Minutes", #selector(pause30Minutes))
                pause30.isEnabled = !model.changing
                let pause60 = command("For 1 Hour", #selector(pause1Hour))
                pause60.isEnabled = !model.changing
                timedMenu.addItem(pause30)
                timedMenu.addItem(pause60)
                timed.submenu = timedMenu
                menu.addItem(timed)
            }
            if snapshot.pausedByBattery == true && snapshot.pauseOnBattery == true && snapshot.meetingMode != true && !manual {
                let allow = command("Allow New Jobs on Battery", #selector(allowOnBattery))
                allow.subtitle = "Turns off the battery pause setting"
                allow.isEnabled = !model.changing
                menu.addItem(allow)
            }
            let inMeeting = snapshot.meetingMode == true
            let meetingItem = NSMenuItem(title: inMeeting ? "Meeting Mode (On)" : "Meeting Mode", action: nil, keyEquivalent: "")
            let cpus = snapshot.meetingModeCPUs ?? HostHardwareProfile.current.defaultMeetingModeCPUs
            let finishing = snapshot.workers.filter { $0.finishingForMeeting == true || ($0.platform == .macOS && $0.runner != nil) }
            if inMeeting {
                var details = ["1 Linux slot (target \(cpus) vCPUs), AC required"]
                if !finishing.isEmpty {
                    details.append("Finishing: " + finishing.map(\.id).joined(separator: ", "))
                }
                if let until = snapshot.meetingModeUntil { details.append("until " + until.formatted(date: .omitted, time: .shortened)) }
                meetingItem.subtitle = details.joined(separator: " · ")
            } else {
                meetingItem.subtitle = "1 Linux slot (target \(cpus) vCPUs)"
            }
            let meetingMenu = NSMenu()
            meetingMenu.autoenablesItems = false
            if inMeeting {
                for worker in finishing where worker.canStop {
                    guard let runner = worker.runner else { continue }
                    let stop = command("Stop Runner on " + worker.id, #selector(abortWorkerJob(_:)))
                    stop.representedObject = AbortJobTarget(worker: worker.id, runner: runner)
                    stop.isEnabled = !model.changing
                    meetingMenu.addItem(stop)
                }
                let off = command("Turn Off Meeting Mode", #selector(disableMeetingMode))
                off.isEnabled = !model.changing
                meetingMenu.addItem(off)
            } else {
                let on = command("Enable Meeting Mode", #selector(enableMeetingMode))
                on.isEnabled = !model.changing
                let m30 = command("Enable for 30 Minutes", #selector(enableMeetingMode30m))
                m30.isEnabled = !model.changing
                let m60 = command("Enable for 1 Hour", #selector(enableMeetingMode1h))
                m60.isEnabled = !model.changing
                meetingMenu.addItem(on)
                meetingMenu.addItem(m30)
                meetingMenu.addItem(m60)
            }
            meetingItem.submenu = meetingMenu
            menu.addItem(meetingItem)
        } else if !model.checking {
            menu.addItem(command("Check Again", #selector(refresh)))
        }
        menu.addItem(.separator())
        if let error = model.snapshot?.lastError {
            let copy = command("Copy Last Agent Error", #selector(copyText(_:)))
            let preview = error.message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            copy.subtitle = preview.count > 64 ? String(preview.prefix(63)) + "…" : preview
            copy.toolTip = error.message
            copy.representedObject = error.message
            menu.addItem(copy)
        }
        if let failure = model.visibleFailure {
            let copy = command("Copy Recorded Agent Failure", #selector(copyText(_:)))
            copy.subtitle = failure.occurredAt.formatted()
            copy.toolTip = failure.message
            copy.representedObject = failure.message
            menu.addItem(copy)
        }
        menu.addItem(command("Show Agent Log", #selector(showAgentLog)))
        menu.addItem(.separator())
        menu.addItem(command("Settings…", #selector(showSettings), key: ","))
        menu.addItem(command("Quit yieldd", #selector(quit), key: "q"))
    }

    @discardableResult
    private func refreshPresentation(_ command: String = "status") async -> String? {
        let previous = model.snapshot
        let previousFailure = model.visibleFailure
        let admission = model.admission
        let error = await model.update(command)
        updateIcon()
        if let menu = openMenu {
            let current = model.snapshot
            let snapshotChanged = switch (previous, current) {
            case (nil, nil): false
            case let (lhs?, rhs?): rhs.hasVisibleChanges(from: lhs)
            default: true
            }
            if admission != model.admission || snapshotChanged || previousFailure != model.visibleFailure {
                menuNeedsUpdate(menu)
            }
        }
        return error
    }

    private func send(_ command: String) {
        Task {
            let failure = await refreshPresentation(command)
            if failure != nil { presentSettings() }
        }
    }

    private func sendRequest(_ request: AgentControlRequest) {
        guard let encoded = try? request.encodedCommand() else { return }
        send(encoded)
    }

    @objc private func refresh() { send("status") }
    @objc private func pauseJobs() { send("pause") }
    @objc private func pause30Minutes() { sendRequest(AgentControlRequest(action: "pause", durationSeconds: 30 * 60)) }
    @objc private func pause1Hour() { sendRequest(AgentControlRequest(action: "pause", durationSeconds: 60 * 60)) }
    @objc private func resumeJobs() { send("resume") }
    @objc private func reclaimCompute() {
        guard let workers = model.snapshot?.workers.filter(\.canStop), !workers.isEmpty,
              confirmStop("Reclaim compute and stop active runners?", workers: workers) else { return }
        send("reclaim")
    }

    private func confirmStop(_ title: String, workers: [AgentWorkerStatus]) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        let targets = workers.map { $0.repository ?? $0.id }.joined(separator: ", ")
        alert.informativeText = "Work on \(targets) may be interrupted and need a manual rerun in GitHub."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }
    @objc private func allowOnBattery() { send("allow-on-battery") }
    @objc private func enableMeetingMode() { sendRequest(AgentControlRequest(action: "meeting-mode", enabled: true)) }
    @objc private func enableMeetingMode30m() { sendRequest(AgentControlRequest(action: "meeting-mode", durationSeconds: 30 * 60, enabled: true)) }
    @objc private func enableMeetingMode1h() { sendRequest(AgentControlRequest(action: "meeting-mode", durationSeconds: 60 * 60, enabled: true)) }
    @objc private func disableMeetingMode() { sendRequest(AgentControlRequest(action: "meeting-mode", enabled: false)) }
    @objc private func abortWorkerJob(_ item: NSMenuItem) {
        guard let target = item.representedObject as? AbortJobTarget,
              let worker = model.snapshot?.workers.first(where: { $0.id == target.worker && $0.runner == target.runner }),
              worker.canStop, confirmStop("Stop this runner?", workers: [worker]) else { return }
        sendRequest(AgentControlRequest(action: "abort-job", worker: target.worker, runner: target.runner))
    }
    @objc private func openURL(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        NSWorkspace.shared.open(url)
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func copyText(_ item: NSMenuItem) {
        guard let details = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(details, forType: .string)
    }
    @objc private func showAgentLog() {
        if logWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CompanionLog()))
            window.delegate = self
            window.title = "yieldd Agent Log"
            window.setContentSize(NSSize(width: 700, height: 360))
            window.isReleasedWhenClosed = false
            window.center()
            logWindow = NSWindowController(window: window)
        }
        NSApp.activate()
        logWindow?.showWindow(nil)
        logWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === logWindow?.window { logWindow = nil }
        if window === settings?.window { settings = nil }
    }

    @objc func showSettings() {
        presentSettings()
    }

    private func presentSettings() {
        if settings == nil {
            let controller = NSHostingController(rootView: CompanionSettings(
                model: model,
                setBatteryPolicy: { [weak self] enabled in
                    self?.send(enabled ? "pause-on-battery" : "allow-on-battery")
                },
                setMeetingCPUs: { [weak self] cpus in
                    self?.sendRequest(AgentControlRequest(action: "meeting-mode", cpus: cpus))
                }
            ))
            controller.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: controller)
            window.delegate = self
            window.title = "yieldd Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settings = NSWindowController(window: window)
        }
        NSApp.activate()
        settings?.showWindow(nil)
        settings?.window?.makeKeyAndOrderFront(nil)
        restartPolling()
    }
}

extension AgentWorkerPhase {
    var menuDescription: String {
        switch self {
        case .idle: "Idle"
        case .waitingForMemory: "Waiting for memory"
        case .provisioning: "Preparing runner"
        case .waitingForJob: "Waiting for job"
        case .running: "Running job"
        case .cleaningUp: "Cleaning up"
        case .recovering: "Recovering"
        }
    }
}
