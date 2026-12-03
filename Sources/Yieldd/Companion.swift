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
    @ObservationIgnored private var revision = 0
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var pendingRefresh = false
    private let request: @Sendable (String) throws -> AgentControlSnapshot
    @ObservationIgnored private(set) var diagnosticsTask: Task<Void, Never>?
    @ObservationIgnored private var pendingDiagnostics = false
    private let loadDiagnostics: @Sendable () -> AgentStatusReport?
    private let loadRecordedFailure: @Sendable () -> AgentReportedError?

    var visibleFailure: AgentReportedError? {
        guard let recordedFailure, dismissedFailure != recordedFailure.occurredAt else { return nil }
        return recordedFailure
    }

    func dismissFailure() {
        dismissedFailure = recordedFailure?.occurredAt
        defaults.set(dismissedFailure, forKey: "dismissedAgentFailureDate")
        historyChanged?()
    }

    convenience init() {
        self.init(
            request: { try requestAgentControl($0, timeout: 3) },
            loadDiagnostics: Self.defaultDiagnostics,
            loadRecordedFailure: { try? AgentFailureStore(directory: yielddApplicationSupportDirectory()).load() }
        )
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
        guard let dir = try? yielddApplicationSupportDirectory(), let service = try? localAgentService() else { return nil }
        return connectedAgentStatus(registration: AgentRegistrationState(service.status()), directory: dir, request: { throw AgentControlError.unavailable })
    }

    private func refreshDiagnostics() {
        pendingDiagnostics = true
        guard diagnosticsTask == nil else { return }
        diagnosticsTask = Task { [weak self, loadDiagnostics, loadRecordedFailure] in
            // A synchronous read keeps its slot until it returns, even if the agent changes state.
            while self?.pendingDiagnostics == true {
                self?.pendingDiagnostics = false
                let live = self?.snapshot != nil
                let report: AgentStatusReport?, failure: AgentReportedError?
                if live {
                    report = nil
                    failure = await runBlocking(qos: .utility, loadRecordedFailure)
                } else {
                    report = await runBlocking(qos: .utility, loadDiagnostics)
                    failure = report?.lastFailure
                }
                guard let self else { return }
                if pendingDiagnostics { continue }
                if unavailableReport != report || recordedFailure != failure {
                    unavailableReport = report
                    recordedFailure = failure
                    historyChanged?()
                }
            }
            self?.diagnosticsTask = nil
        }
    }

    @discardableResult
    func update(_ command: String = "status") async -> String? {
        let refresh = command == "status"
        if changing || (refresh && refreshing) {
            if refresh { pendingRefresh = true }
            return nil
        }
        if refresh { refreshing = true } else { changing = true; pendingRefresh = false }
        revision += 1
        let current = revision
        var resultMessage: String?
        do {
            let value = try await runBlocking(qos: .userInitiated) { [request] in try request(command) }
            if current == revision {
                if !refresh { rejectedChange = nil }
                error = rejectedChange
                let changedInstance = snapshot == nil || snapshot?.instanceID != value.instanceID
                unavailableReport = nil
                if snapshot.map({ value.hasVisibleChanges(from: $0) }) ?? true { snapshot = value }
                checking = false
                if changedInstance { refreshDiagnostics() }
            }
        } catch {
            if current == revision {
                if refresh {
                    let needsDiagnostics = snapshot != nil || diagnosticsTask == nil
                    snapshot = nil
                    if needsDiagnostics { refreshDiagnostics() }
                }
                let message = describeError(error)
                if !refresh, case AgentControlError.rejected = error { rejectedChange = message }
                self.error = message; checking = false; resultMessage = message
            }
        }
        if refresh { refreshing = false } else { changing = false }
        if pendingRefresh && !refreshing && !changing { pendingRefresh = false; await update("status") }
        return resultMessage
    }

    func dismissRejection() { if error == rejectedChange { error = nil }; rejectedChange = nil }
    var runningCount: Int { snapshot?.workers.count(where: { $0.phase == .running }) ?? 0 }

    var idleRefreshInterval: Duration {
        guard !receivesNotifications, let snapshot else { return .seconds(60) }
        return snapshot.activeAssignments > 0 ? .seconds(5) : .seconds(30)
    }

    var admission: String {
        if let snapshot { return snapshot.admissionSummary }
        if checking { return "Checking agent…" }
        if let report = unavailableReport {
            if report.registration == .requiresApproval { return "Approval required in Login Items" }
            if report.registration == .notRegistered && report.configuration == nil { return "Agent not enrolled" }
        }
        return "Agent unavailable"
    }
}

@MainActor
func runCompanion() {
    let app = NSApplication.shared, delegate = CompanionDelegate()
    app.delegate = delegate; app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}

private struct WorkerTarget: Hashable { let worker: String; let runner: String }

@MainActor
final class CompanionDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    private let model: CompanionModel
    private var item: NSStatusItem?, settings: NSWindowController?, logWindow: NSWindowController?
    private var polling: Task<Void, Never>?, stateChangeToken: Int32?, menuTimer: Timer?
    private weak var openMenu: NSMenu?
    private var lastIconSymbol: String?

    init(model: CompanionModel = CompanionModel()) { self.model = model }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let menu = NSMenu(); menu.delegate = self; statusItem.menu = menu; item = statusItem
        model.historyChanged = { [weak self] in
            guard let self else { return }
            updateIcon()
            if let menu = openMenu { menuNeedsUpdate(menu) }
        }
        updateIcon()
        NSApp.mainMenu = buildMainMenu()
        var token: Int32 = 0
        if notify_register_dispatch(agentStateChangedNotification, &token, .main, { [weak self] _ in
            Task { @MainActor [weak self] in await self?.refreshPresentation() }
        }) == NOTIFY_STATUS_OK {
            model.receivesNotifications = true; stateChangeToken = token
        }
        restartPolling()
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        let appMenu = NSMenu()
        appMenu.addItem(command("Settings…", #selector(showSettings), key: ","))
        appMenu.addItem(.separator())
        appMenu.addItem(command("Quit yieldd", #selector(quit), key: "q"))
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let window = NSMenu(title: "Window")
        window.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for (title, sub) in [("yieldd", appMenu), ("Edit", edit), ("Window", window)] {
            main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = sub
        }
        return main
    }

    private func restartPolling() {
        polling?.cancel()
        polling = Task {
            while !Task.isCancelled {
                await refreshPresentation()
                let visible = openMenu != nil || settings?.window?.isVisible == true
                do { try await Task.sleep(for: visible ? .seconds(5) : model.idleRefreshInterval, tolerance: .seconds(1)) } catch { return }
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        polling?.cancel()
        if let token = stateChangeToken { notify_cancel(token); stateChangeToken = nil }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showSettings(); return true
    }

    private func updateIcon() {
        guard let button = item?.button else { return }
        let workers = model.snapshot?.workers ?? [], running = model.runningCount
        let slotFault = workers.contains { $0.slotFault != nil }
        let issue = workers.contains { $0.connection == .retrying || $0.connection == .failed }
        let symbol = if issue || slotFault || (model.snapshot == nil && !model.checking) { "exclamationmark.triangle" }
            else if model.snapshot?.paused == true { "pause.circle" }
            else if model.snapshot?.meetingMode == true { "person.wave.2" }
            else if running > 0 { "play.circle.fill" }
            else { "square.stack.3d.up" }
        let description = ["yieldd", model.admission, running > 0 ? "\(running) running" : nil, slotFault ? "Slot disabled" : nil, issue ? "Connection issue" : nil]
            .compactMap { $0 }.joined(separator: ", ")
        guard button.toolTip != description || lastIconSymbol != symbol else { return }
        lastIconSymbol = symbol
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        image?.isTemplate = true
        button.image = image; button.setAccessibilityLabel(description); button.toolTip = description
    }

    private func command(_ title: String, _ action: Selector, key: String = "", subtitle: String? = nil,
                         object: AnyHashable? = nil, enabled: Bool = true) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self; item.subtitle = subtitle; item.representedObject = object; item.isEnabled = enabled
        return item
    }

    private func control(_ title: String, _ payload: AnyHashable, subtitle: String? = nil) -> NSMenuItem {
        command(title, #selector(sendControl(_:)), subtitle: subtitle, object: payload, enabled: !model.changing)
    }

    private func infoItem(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.isEnabled = false; return item
    }

    private func submenuItem(_ title: String, id: String, subtitle: String? = nil, items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: ""); item.subtitle = subtitle
        item.identifier = NSUserInterfaceItemIdentifier(id)
        let sub = NSMenu(); sub.autoenablesItems = false
        for child in items { sub.addItem(child) }
        item.submenu = sub
        return item
    }

    func menuWillOpen(_ menu: NSMenu) {
        openMenu = menu; menuTimer?.invalidate()
        let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, let menu = self.openMenu, self.model.runningCount > 0 { self.menuNeedsUpdate(menu) } }
        }
        RunLoop.main.add(timer, forMode: .common); menuTimer = timer
        restartPolling()
    }

    func menuDidClose(_ menu: NSMenu) { openMenu = nil; menuTimer?.invalidate(); menuTimer = nil }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let highlighted = menu.highlightedItem else {
            populateMenu(menu)
            return
        }
        let updated = NSMenu()
        populateMenu(updated, keeping: highlighted)
        updateTrackedMenu(menu, from: updated)
    }

    private func updateTrackedMenu(_ menu: NSMenu, from updated: NSMenu) {
        let selected = menu.highlightedItem
        let replacement = updated.items.first { item in
            guard let selected, item.action == selected.action, item.identifier == selected.identifier,
                  item.representedObject as? AnyHashable == selected.representedObject as? AnyHashable else { return false }
            return selected.identifier != nil || selected.representedObject is URL || item.title == selected.title
        }
        // AppKit closes an open submenu when its highlighted parent item is removed.
        for item in menu.items where replacement == nil || item !== selected { menu.removeItem(item) }
        for (index, item) in updated.items.enumerated() {
            if item === replacement, let selected {
                selected.title = item.title
                selected.subtitle = item.subtitle
                selected.isEnabled = item.isEnabled
                selected.setAccessibilityLabel(item.accessibilityLabel())
                if let submenu = selected.submenu, let fresh = item.submenu { updateTrackedMenu(submenu, from: fresh) }
            } else {
                updated.removeItem(item)
                menu.insertItem(item, at: index)
            }
        }
    }

    private func populateMenu(_ menu: NSMenu, keeping highlighted: NSMenuItem? = nil) {
        menu.removeAllItems(); menu.autoenablesItems = false
        let running = model.runningCount
        let title = running == 0 ? model.admission : "\(model.admission) · \(running) running"
        let headerItem = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let label = NSTextField(labelWithString: title)
        label.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold); label.textColor = .labelColor; label.sizeToFit()
        let header = NSView(frame: NSRect(x: 0, y: 0, width: label.frame.width + 28, height: label.frame.height + 10))
        label.setFrameOrigin(NSPoint(x: 14, y: 5)); header.addSubview(label); headerItem.view = header
        menu.addItem(headerItem)

        if let snapshot = model.snapshot {
            addRunItems(to: menu, snapshot: snapshot)
            if let memory = snapshot.memory {
                var parts = [String(format: "%.0f/%.0f GiB RAM", memory.reservedGiB, memory.budgetGiB)]
                if memory.pressure != .normal { parts.append("\(memory.pressure.rawValue) pressure") }
                if let thermal = snapshot.thermalState, thermal.isElevated { parts.append("thermal \(thermal.rawValue)") }
                menu.addItem(infoItem(parts.joined(separator: " · ")))
            }
            var idleItems: [NSMenuItem] = []
            for worker in snapshot.workers {
                let item = workerMenuItem(worker, in: snapshot)
                let connectionIssue = worker.connection == .failed || worker.connection == .retrying
                if worker.phase == .idle, worker.runner == nil, worker.slotFault == nil, !connectionIssue {
                    idleItems.append(item)
                } else {
                    menu.addItem(item)
                }
            }
            // Moving a highlighted idle runner between the root and a group closes its submenu.
            if let highlighted, highlighted.representedObject == nil,
               let index = idleItems.firstIndex(where: { $0.identifier == highlighted.identifier }) {
                menu.addItem(idleItems.remove(at: index))
            }
            let groupID = "idle-runners"
            if !idleItems.isEmpty, idleItems.count > 1 || highlighted?.identifier?.rawValue == groupID {
                menu.addItem(submenuItem("Idle Runners (\(idleItems.count))", id: groupID, items: idleItems))
            } else if let item = idleItems.first {
                menu.addItem(item)
            }
            menu.addItem(.separator())
            addControlItems(to: menu, snapshot: snapshot)
        } else if !model.checking {
            menu.addItem(control("Check Again", "status"))
        }

        menu.addItem(.separator())
        if let error = model.snapshot?.lastError {
            let preview = error.message.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            let copy = command("Copy Last Agent Error", #selector(copyText(_:)),
                               subtitle: preview.count > 64 ? String(preview.prefix(63)) + "…" : preview, object: error.message)
            copy.toolTip = error.message
            menu.addItem(copy)
        }
        if let failure = model.visibleFailure {
            let copy = command("Copy Recorded Agent Failure", #selector(copyText(_:)),
                               subtitle: failure.occurredAt.formatted(), object: failure.message)
            copy.toolTip = failure.message
            menu.addItem(copy)
        }
        menu.addItem(command("Show Agent Log", #selector(showAgentLog)))
        menu.addItem(.separator())
        menu.addItem(command("Settings…", #selector(showSettings), key: ","))
        menu.addItem(command("Quit yieldd", #selector(quit), key: "q"))
    }

    private func addRunItems(to menu: NSMenu, snapshot: AgentControlSnapshot) {
        let groups = Dictionary(grouping: snapshot.workers, by: \.githubRunURL)
        var displayed = Set<URL>()
        func add(_ title: String, subtitle: String, url: URL) {
            let item = command(title, #selector(openURL(_:)), subtitle: subtitle, object: url)
            item.setAccessibilityLabel("\(title), \(subtitle)")
            menu.addItem(item)
        }
        for worker in snapshot.workers {
            guard let url = worker.githubRunURL, let repo = worker.repository, let run = worker.displayedRunID,
                  displayed.insert(url).inserted else { continue }
            let count = groups[url, default: []].count
            let slots = count > 1 ? "\(count) slots" : "\(worker.platform == .macOS ? "macOS" : "Linux") Slot \(worker.slot + 1)"
            add("Open Run for \(repo)…", subtitle: "Run \(run) · \(slots)", url: url)
        }
        if let last = snapshot.lastRun, let url = last.url, displayed.insert(url).inserted {
            let details = [last.repository, "Run \(last.workflowRunID)", last.finishedAt.formatted(.relative(presentation: .named)),
                           last.interruption == nil ? nil : "Stopped on this Mac"].compactMap { $0 }.joined(separator: " · ")
            add("Open Last Run…", subtitle: details, url: url)
        }
    }

    private func workerMenuItem(_ worker: AgentWorkerStatus, in snapshot: AgentControlSnapshot) -> NSMenuItem {
        let several = snapshot.workers.contains { $0.id != worker.id && $0.platform == worker.platform }
        let platformName = worker.platform == .macOS ? "macOS" : "Linux"
        var phase = worker.reclaiming == true ? "Stopping…" : worker.phase.menuDescription
        if worker.phase == .running, let startedAt = worker.jobStartedAt {
            let minutes = max(0, Int(Date().timeIntervalSince(startedAt) / 60))
            phase += minutes > 0 ? " (\(minutes)m)" : " (<1m)"
        }
        let connection: String? = switch worker.connection {
        case .connecting: snapshot.paused && worker.phase == .idle ? nil : "Connecting"
        case .retrying: "Reconnecting"
        case .failed: "Connection failed"
        case .connected: nil
        }
        var activity: [String] = []
        if worker.slotFault != nil { activity.append("Slot disabled") }
        else {
            if worker.phase != .idle || connection == nil { activity.append(phase) }
            if let connection { activity.append(connection) }
        }
        if snapshot.meetingMode == true && worker.finishingForMeeting == true { activity.append("Finishing in Meeting Mode") }
        if let repository = worker.repository { activity.append(repository) }
        if worker.quotaWarning != nil { activity.append("CPU quota unconfirmed") }

        let subtitle = activity.joined(separator: " · ")
        let contact = worker.lastContactAt.map { "Last contact " + $0.formatted(.relative(presentation: .named)) }
        var details = [worker.runner, contact, worker.slotFault, worker.quotaWarning, worker.lastInterruption?.summary]
            .compactMap { $0 }.map(infoItem)
        if !details.isEmpty { details.append(.separator()) }
        if let runURL = worker.githubRunURL { details.append(command("Open GitHub Run…", #selector(openURL(_:)), object: runURL)) }
        if let stopURL = worker.lastInterruption?.runURL, stopURL != worker.githubRunURL {
            details.append(command("Open Interrupted Run…", #selector(openURL(_:)), object: stopURL))
        }
        if let runner = worker.runner, worker.canStop {
            details.append(command(worker.phase == .running ? "Abort Job" : "Stop Runner", #selector(abortWorkerJob(_:)),
                                   subtitle: "Stops this runner without pausing yieldd",
                                   object: WorkerTarget(worker: worker.id, runner: runner), enabled: !model.changing))
        }
        let copyText = [worker.id, subtitle, worker.runner, worker.githubRunURL?.absoluteString, contact,
                        worker.slotFault, worker.quotaWarning, worker.lastInterruption?.summary, worker.lastInterruption?.runURL?.absoluteString]
            .compactMap { $0 }.joined(separator: "\n")
        details.append(command("Copy Runner Details", #selector(copyText(_:)), object: copyText))

        let row = submenuItem(several ? "\(platformName) · Slot \(worker.slot + 1)" : platformName, id: worker.id,
                              subtitle: subtitle, items: details)
        if let runner = worker.runner { row.representedObject = WorkerTarget(worker: worker.id, runner: runner) }
        row.setAccessibilityLabel([row.title, row.subtitle].compactMap { $0 }.joined(separator: ", "))
        return row
    }

    private func addControlItems(to menu: NSMenu, snapshot: AgentControlSnapshot) {
        let manual = snapshot.manuallyPaused ?? snapshot.paused
        let hostBlocks = snapshot.admissionReasons?.contains { ![.manual, .timedPause, .meetingMode, .reclaiming].contains($0) } == true || snapshot.pausedByBattery == true
        let toggleTitle = manual ? (hostBlocks ? "Clear Manual Pause" : "Resume New Jobs") : "Pause New Jobs"
        menu.addItem(control(toggleTitle, manual ? "resume" : "pause",
                             subtitle: (snapshot.pausedByBattery == true && !manual) ? "Stay paused when power is connected" : nil))
        let stoppable = snapshot.workers.filter(\.canStop)
        if !stoppable.isEmpty {
            menu.addItem(command("Reclaim Compute Now", #selector(reclaimCompute),
                                 subtitle: "Pause new jobs and stop \(stoppable.count) active runner(s)", enabled: !model.changing))
        }
        if !manual {
            menu.addItem(submenuItem("Pause Temporarily", id: "timed-pause", items: [
                control("For 30 Minutes", AgentControlRequest(action: "pause", durationSeconds: 30 * 60)),
                control("For 1 Hour", AgentControlRequest(action: "pause", durationSeconds: 60 * 60)),
            ]))
        }
        if snapshot.pausedByBattery == true && snapshot.pauseOnBattery == true && snapshot.meetingMode != true && !manual {
            menu.addItem(control("Allow New Jobs on Battery", "allow-on-battery", subtitle: "Turns off the battery pause setting"))
        }
        let inMeeting = snapshot.meetingMode == true
        let cpus = snapshot.meetingModeCPUs ?? HostHardwareProfile.current.defaultMeetingModeCPUs
        let finishing = snapshot.workers.filter { $0.finishingForMeeting == true || ($0.platform == .macOS && $0.runner != nil) }
        var meetingSubtitle = "1 Linux slot (target \(cpus) vCPUs)"
        var meetingItems: [NSMenuItem] = []
        if inMeeting {
            var details = ["1 Linux slot (target \(cpus) vCPUs), AC required"]
            if !finishing.isEmpty { details.append("Finishing: " + finishing.map(\.id).joined(separator: ", ")) }
            if let until = snapshot.meetingModeUntil { details.append("until " + until.formatted(date: .omitted, time: .shortened)) }
            meetingSubtitle = details.joined(separator: " · ")
            for worker in finishing where worker.canStop {
                guard let runner = worker.runner else { continue }
                meetingItems.append(command("Stop Runner on " + worker.id, #selector(abortWorkerJob(_:)),
                                            object: WorkerTarget(worker: worker.id, runner: runner), enabled: !model.changing))
            }
            meetingItems.append(control("Turn Off Meeting Mode", AgentControlRequest(action: "meeting-mode", enabled: false)))
        } else {
            meetingItems = [
                control("Enable Meeting Mode", AgentControlRequest(action: "meeting-mode", enabled: true)),
                control("Enable for 30 Minutes", AgentControlRequest(action: "meeting-mode", durationSeconds: 30 * 60, enabled: true)),
                control("Enable for 1 Hour", AgentControlRequest(action: "meeting-mode", durationSeconds: 60 * 60, enabled: true)),
            ]
        }
        menu.addItem(submenuItem(inMeeting ? "Meeting Mode (On)" : "Meeting Mode", id: "meeting-mode",
                                 subtitle: meetingSubtitle, items: meetingItems))
    }

    @discardableResult
    private func refreshPresentation(_ command: String = "status") async -> String? {
        let prev = model.snapshot, prevFail = model.visibleFailure, prevAdm = model.admission
        let error = await model.update(command)
        updateIcon()
        if let menu = openMenu, prevAdm != model.admission || prev != model.snapshot || prevFail != model.visibleFailure {
            menuNeedsUpdate(menu)
        }
        return error
    }

    private func send(_ command: String) {
        Task { if await refreshPresentation(command) != nil { presentSettings() } }
    }

    private func sendRequest(_ request: AgentControlRequest) {
        if let encoded = try? request.encodedCommand() { send(encoded) }
    }

    private func confirmStop(_ title: String, workers: [AgentWorkerStatus]) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = "Work on \(workers.map { $0.repository ?? $0.id }.joined(separator: ", ")) may be interrupted and need a manual rerun in GitHub."
        alert.addButton(withTitle: "Cancel"); alert.addButton(withTitle: "Stop")
        NSApp.activate()
        return alert.runModal() == .alertSecondButtonReturn
    }

    @objc private func sendControl(_ item: NSMenuItem) {
        if let cmd = item.representedObject as? String { send(cmd) }
        else if let req = item.representedObject as? AgentControlRequest { sendRequest(req) }
    }

    @objc private func reclaimCompute() {
        guard let workers = model.snapshot?.workers.filter(\.canStop), !workers.isEmpty,
              confirmStop("Reclaim compute and stop active runners?", workers: workers) else { return }
        send("reclaim")
    }

    @objc private func abortWorkerJob(_ item: NSMenuItem) {
        guard let target = item.representedObject as? WorkerTarget,
              let worker = model.snapshot?.workers.first(where: { $0.id == target.worker && $0.runner == target.runner }),
              worker.canStop, confirmStop("Stop this runner?", workers: [worker]) else { return }
        sendRequest(AgentControlRequest(action: "abort-job", worker: target.worker, runner: target.runner))
    }

    @objc private func openURL(_ item: NSMenuItem) { if let url = item.representedObject as? URL { NSWorkspace.shared.open(url) } }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc private func copyText(_ item: NSMenuItem) {
        guard let details = item.representedObject as? String else { return }
        NSPasteboard.general.clearContents(); NSPasteboard.general.setString(details, forType: .string)
    }

    private func presentWindow(_ slot: ReferenceWritableKeyPath<CompanionDelegate, NSWindowController?>,
                               make: () -> NSWindow) {
        if self[keyPath: slot] == nil {
            let window = make()
            window.delegate = self; window.isReleasedWhenClosed = false; window.center()
            self[keyPath: slot] = NSWindowController(window: window)
        }
        NSApp.activate()
        self[keyPath: slot]?.showWindow(nil)
        self[keyPath: slot]?.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func showAgentLog() {
        presentWindow(\.logWindow) {
            let window = NSWindow(contentViewController: NSHostingController(rootView: CompanionLog()))
            window.title = "yieldd Agent Log"; window.setContentSize(NSSize(width: 700, height: 360))
            return window
        }
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if window === logWindow?.window { logWindow = nil }
        if window === settings?.window { settings = nil }
    }

    @objc func showSettings() { presentSettings() }

    private func presentSettings() {
        presentWindow(\.settings) {
            let controller = NSHostingController(rootView: CompanionSettings(
                model: model,
                setBatteryPolicy: { [weak self] in self?.send($0 ? "pause-on-battery" : "allow-on-battery") },
                setMeetingCPUs: { [weak self] in self?.sendRequest(AgentControlRequest(action: "meeting-mode", cpus: $0)) }
            ))
            controller.sizingOptions = .preferredContentSize
            let window = NSWindow(contentViewController: controller)
            window.title = "yieldd Settings"; window.styleMask = [.titled, .closable]
            return window
        }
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
