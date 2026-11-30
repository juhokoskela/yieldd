import ServiceManagement
import SwiftUI
import Synchronization

struct CompanionSettings: View {
    let model: CompanionModel
    let setBatteryPolicy: @MainActor @Sendable (Bool) -> Void
    let setMeetingCPUs: @MainActor @Sendable (Int) -> Void
    @State private var showingError = false
    @State private var showingHistory = false
    @State private var loginStatus: SMAppService.Status?
    @State private var loginItemError: String?

    private func errorDetails(_ failure: AgentReportedError) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(failure.occurredAt, format: .dateTime.hour().minute().day().month()).foregroundStyle(.secondary)
            ScrollView { Text(failure.message).textSelection(.enabled) }.frame(maxHeight: 88)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Pause new jobs on battery power", isOn: Binding(
                    get: { model.snapshot?.pauseOnBattery ?? false },
                    set: { setBatteryPolicy($0) }
                ))
                .toggleStyle(.checkbox)
                .disabled(model.snapshot?.pauseOnBattery == nil || model.changing)
                .accessibilityHint("Running jobs finish on both macOS and Linux.")
                Text("Applies to all runners on this Mac. Running jobs finish.")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.leading, 22)
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text("Meeting mode CPU limit:"); Spacer()
                    Picker("Meeting mode CPU limit", selection: Binding(
                        get: { model.snapshot?.meetingModeConfiguredCPUs ?? model.snapshot?.meetingModeCPUs ?? HostHardwareProfile.current.defaultMeetingModeCPUs },
                        set: { setMeetingCPUs($0) }
                    )) {
                        Text("2 vCPUs").tag(2); Text("4 vCPUs").tag(4)
                    }
                    .labelsHidden().pickerStyle(.segmented).frame(width: 150)
                    .disabled(model.snapshot?.meetingModeCPUs == nil || model.changing)
                }
                Text("Four vCPUs use the full Linux guest allocation. Both settings admit one Linux runner on AC power. macOS jobs use configured hosted overflow or wait for local capacity.")
                    .font(.subheadline).foregroundStyle(.secondary)
                if model.snapshot?.meetingMode == true,
                   let configured = model.snapshot?.meetingModeConfiguredCPUs,
                   let effective = model.snapshot?.meetingModeCPUs, effective < configured {
                    Text("Thermal target is \(effective) vCPUs until the Mac cools down.").font(.caption).foregroundStyle(.secondary)
                }
            }
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Open menu bar companion at login", isOn: Binding(
                    get: { loginStatus == .enabled || loginStatus == .requiresApproval },
                    set: { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            loginItemError = nil
                        } catch { loginItemError = describeError(error) }
                        loginStatus = SMAppService.mainApp.status
                    }
                ))
                .toggleStyle(.checkbox).disabled(loginStatus == nil)
                Text("Shows the yieldd icon automatically at login. Separate from the background runner agent.")
                    .font(.subheadline).foregroundStyle(.secondary).padding(.leading, 22)
                if loginStatus == .requiresApproval {
                    Button("Approve the companion in Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                }
                if let loginItemError { Text(loginItemError).font(.caption).foregroundStyle(.secondary).padding(.leading, 22) }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow { Text("Agent:").gridColumnAlignment(.trailing).foregroundStyle(.secondary); Text(model.admission) }
                if let address = model.snapshot?.server, let host = URL(string: address)?.host {
                    GridRow { Text("Coordinator:").foregroundStyle(.secondary); Text(host).textSelection(.enabled) }
                }
                if let memory = model.snapshot?.memory {
                    GridRow {
                        Text("Memory:").foregroundStyle(.secondary)
                        Text(String(format: "%.1f / %.1f GiB reserved (%@)", memory.reservedGiB, memory.budgetGiB, memory.pressure.rawValue))
                    }
                }
                if let power = model.snapshot?.hostPower {
                    GridRow { Text("Power:").foregroundStyle(.secondary); Text(powerDescription(power, thermal: model.snapshot?.thermalState)) }
                }
                if model.snapshot == nil, let report = model.unavailableReport {
                    GridRow { Text("Login Item:").foregroundStyle(.secondary); Text(report.registration.rawValue) }
                }
            }
            if let current = model.snapshot?.lastError {
                DisclosureGroup("Last agent error", isExpanded: $showingError) { errorDetails(current) }
            }
            if let previous = model.visibleFailure {
                DisclosureGroup("Recorded agent failure", isExpanded: $showingHistory) {
                    errorDetails(previous)
                    Button("Dismiss this failure") { model.dismissFailure() }
                }
            }
            if let error = model.error {
                Text(error).foregroundStyle(.secondary).textSelection(.enabled)
                if error == model.rejectedChange { Button("Dismiss") { model.dismissRejection() } }
            }
            if model.snapshot == nil && !model.checking {
                HStack {
                    Button("Open Login Items…") { SMAppService.openSystemSettingsLoginItems() }
                    Link("Agent setup guide", destination: URL(string: "https://github.com/juhokoskela/yieldd/blob/main/Docs/connected-mac-prototype.md#connected-agent-at-login")!)
                }
            } else if let snapshot = model.snapshot, snapshot.pauseOnBattery == nil {
                Text("Update the installed agent to use the battery setting.").foregroundStyle(.secondary)
            }
        }
        .onAppear { loginStatus = SMAppService.mainApp.status }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            loginStatus = SMAppService.mainApp.status
        }
        .padding(24).frame(width: 400).fixedSize(horizontal: false, vertical: true)
    }

    private func powerDescription(_ power: HostPowerStatus, thermal: HostThermalState?) -> String {
        var parts = [power.source == .ac ? "AC power" : (power.source == .battery ? "Battery" : "Unknown")]
        if let percent = power.batteryPercent { parts[0] += " (\(percent)%)" }
        if power.drainingOnAC { parts.append("draining") }
        if power.lowPowerMode { parts.append("Low Power Mode") }
        if let thermal { parts.append("thermal \(thermal.rawValue)") }
        return parts.joined(separator: " · ")
    }
}

struct CompanionLog: View {
    @State private var text = ""
    @State private var loading = true
    @State private var refresh = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Last 15 minutes").foregroundStyle(.secondary); Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { refresh += 1 }.disabled(loading)
            }.padding(12)
            Divider()
            ScrollView([.horizontal, .vertical]) {
                Text(loading ? "Loading agent log…" : text)
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled).padding(12)
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 400, minHeight: 180)
        .task(id: refresh) {
            loading = true
            let output = await Self.readLog()
            guard !Task.isCancelled else { return }
            text = output; loading = false
        }
    }

    private nonisolated static func readLog() async -> String {
        let cancelled = Mutex(false)
        return await withTaskCancellationHandler {
            await runBlocking(qos: .utility) {
                let executor = ProcessExecutor(checkCancellation: { if cancelled.withLock({ $0 }) { throw CancellationError() } })
                do {
                    let output = try executor.run(
                        URL(fileURLWithPath: "/usr/bin/log"),
                        ["show", "--last", "15m", "--style", "compact", "--info", "--predicate",
                         #"subsystem == "dev.yieldd" AND category == "agent""#],
                        timeout: 15, outputCapture: .tail(maxBytes: 128 * 1024)
                    ).stdoutText
                    let lines = output.trimmingCharacters(in: .newlines).split(separator: "\n", maxSplits: 1)
                    let empty = lines.isEmpty || (lines.count == 1 && lines[0].hasPrefix("Timestamp"))
                    return empty ? "No recent agent messages." : output
                } catch { return error.localizedDescription }
            }
        } onCancel: { cancelled.withLock { $0 = true } }
    }
}
