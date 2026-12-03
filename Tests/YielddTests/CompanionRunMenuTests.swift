import AppKit
import Testing
@testable import Yieldd

@MainActor private final class SelectingRunMenu: NSMenu {
    nonisolated static let selectedTag = 123
    override var highlightedItem: NSMenuItem? { item(withTag: Self.selectedTag) }
}

@MainActor private extension NSMenuItem {
    func selectSubmenu() throws -> SelectingRunMenu {
        let original = try #require(submenu)
        let detail = SelectingRunMenu()
        for item in original.items {
            original.removeItem(item)
            detail.addItem(item)
        }
        submenu = detail
        tag = SelectingRunMenu.selectedTag
        return detail
    }
}

@MainActor @Test
func companionLinksDistinctRunsAndKeepsSelectionOnTheSameURL() async throws {
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: 5)
    for (slot, repo, run): (Int, String, Int64) in [(0, "owner/render", 729), (1, "owner/render", 729), (2, "owner/tests", 730)] {
        let runner = "yieldd-bootstrap-" + UUID().uuidString.lowercased()
        let offer = testOffer(runner: runner, slot: slot, repository: repo), worker = "linux-\(slot)"
        try #require(fixture.control.beginAssignment(worker: worker, offer: offer))
        fixture.control.session(worker: worker, state: .jobStarted(RunnerID(value: offer.runner), workflowRunID: run))
    }
    let model = CompanionModel { try fixture.control.request($0) }
    await model.update()
    let menu = SelectingRunMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let links = menu.items.filter { $0.representedObject is URL }
    try #require(links.count == 2)
    #expect(links[0].title.contains("owner/render") && links[0].subtitle == "Run 729 · 2 slots")
    #expect(links[1].title.contains("owner/tests") && links[1].accessibilityLabel()?.contains("Linux Slot 3") == true)
    #expect(menu.item(withTitle: "Idle Runners (2)")?.submenu?.items.count == 2)
    let detail = try #require(menu.item(withTitle: "Linux · Slot 3")?.submenu)
    #expect(detail.item(withTitle: "Abort Job") != nil)
    #expect(detail.item(withTitle: "Open GitHub Run…")?.representedObject as? URL == links[1].representedObject as? URL)

    let selected = links[1], url = try #require(selected.representedObject as? URL)
    selected.tag = SelectingRunMenu.selectedTag
    fixture.control.finishAssignment(worker: "linux-2")
    await model.update(); delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: "Open Last Run…") === selected && selected.representedObject as? URL == url)
    fixture.control.finishAssignment(worker: "linux-0")
    await model.update(); delegate.menuNeedsUpdate(menu)
    #expect(selected.menu == nil && selected.representedObject as? URL == url)
    #expect(menu.item(withTitle: "Open Last Run…") == nil && menu.items.count(where: { $0.representedObject is URL }) == 1)
}

@MainActor @Test(arguments: [false, true])
func companionCanOpenTheLastRunOnItsFirstRefresh(interrupted: Bool) async throws {
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: 1)
    let offer = testOffer(repository: "owner/render"), runner = RunnerID(value: offer.runner)
    try #require(fixture.control.beginAssignment(worker: "linux-0", offer: offer))
    fixture.control.session(worker: "linux-0", state: .jobStarted(runner, workflowRunID: 729))
    if interrupted { fixture.control.session(worker: "linux-0", state: .interrupted(runner, reason: .operatorAborted)) }
    fixture.control.finishAssignment(worker: "linux-0")

    let model = CompanionModel { try fixture.control.request($0) }
    await model.update()
    let menu = NSMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let last = try #require(menu.item(withTitle: "Open Last Run…"))
    #expect((last.representedObject as? URL)?.absoluteString == "https://github.com/owner/render/actions/runs/729")
    let label = try #require(last.accessibilityLabel())
    #expect(label.contains("owner/render") && label.contains("Run 729") && label.contains("Stopped on this Mac") == interrupted)
    let interruption = menu.item(withTitle: "Linux")?.submenu?.item(withTitle: "Open Interrupted Run…")
    #expect(interruption?.representedObject as? URL == (interrupted ? last.representedObject as? URL : nil))
}

@MainActor @Test
func companionKeepsAFullMatrixRunLabelShortAndEachSlotLinkAvailable() async throws {
    let slots = RunnerPlatform.linux.maximumSlots
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: slots)
    for slot in 0..<slots {
        let runner = "yieldd-bootstrap-" + UUID().uuidString.lowercased()
        let offer = testOffer(runner: runner, slot: slot, repository: "owner/render")
        let worker = "linux-\(slot)"
        try #require(fixture.control.beginAssignment(worker: worker, offer: offer))
        fixture.control.session(worker: worker, state: .jobStarted(RunnerID(value: runner), workflowRunID: 729))
    }
    let model = CompanionModel { try fixture.control.request($0) }
    await model.update()
    let menu = NSMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let shortcuts = menu.items.filter { $0.representedObject is URL }
    try #require(shortcuts.count == 1)
    let url = try #require(shortcuts[0].representedObject as? URL)
    #expect(shortcuts[0].subtitle == "Run 729 · \(slots) slots")
    for slot in 0..<slots {
        let link = menu.item(withTitle: "Linux · Slot \(slot + 1)")?.submenu?.item(withTitle: "Open GitHub Run…")
        #expect(link?.representedObject as? URL == url)
    }
}

@MainActor @Test
func companionRefreshesOpenWorkerDetailsWithoutRetargetingTheSlot() async throws {
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: 2), control = fixture.control
    let neighbor = testOffer(repository: "owner/other"), waiting = testOffer(runner: testRunnerSecond, slot: 1)
    try #require(control.beginAssignment(worker: "linux-0", offer: neighbor))
    control.session(worker: "linux-0", state: .jobStarted(RunnerID(value: neighbor.runner), workflowRunID: 655))
    try #require(control.beginAssignment(worker: "linux-1", offer: waiting))
    control.session(worker: "linux-1", state: .listenerStarted(RunnerID(value: waiting.runner)))
    let model = CompanionModel { try control.request($0) }
    await model.update()
    let menu = SelectingRunMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let row = try #require(menu.item(withTitle: "Linux · Slot 2")), detail = try #require(row.submenu)
    row.tag = SelectingRunMenu.selectedTag
    #expect(detail.item(withTitle: "Stop Runner") != nil && detail.item(withTitle: "Open GitHub Run…") == nil)

    control.session(worker: "linux-1", state: .jobStarted(RunnerID(value: waiting.runner), workflowRunID: 729))
    await model.update(); delegate.menuNeedsUpdate(menu)
    #expect(row.menu === menu && row.submenu === detail && detail.supermenu === menu)
    let link = try #require(detail.item(withTitle: "Open GitHub Run…")), abort = try #require(detail.item(withTitle: "Abort Job"))
    #expect((link.representedObject as? URL)?.lastPathComponent == "729" && detail.item(withTitle: "Stop Runner") == nil)

    control.finishAssignment(worker: "linux-1")
    let replacement = testOffer(runner: "yieldd-bootstrap-31234567-89ab-4def-8123-456789abcdef", slot: 1)
    try #require(control.beginAssignment(worker: "linux-1", offer: replacement))
    control.session(worker: "linux-1", state: .jobStarted(RunnerID(value: replacement.runner), workflowRunID: 999))
    await model.update(); delegate.menuNeedsUpdate(menu)
    let newDetail = try #require(menu.item(withTitle: "Linux · Slot 2")?.submenu)
    #expect(row.menu == nil && detail.supermenu == nil)
    #expect((link.representedObject as? URL)?.lastPathComponent == "729")
    #expect((newDetail.item(withTitle: "Open GitHub Run…")?.representedObject as? URL)?.lastPathComponent == "999")
    #expect(try #require(newDetail.item(withTitle: "Abort Job")) !== abort)
}

@MainActor @Test(arguments: ["Idle Runners (2)", "Linux · Slot 2", "Meeting Mode", "Pause Temporarily"])
func companionKeepsOpenSubmenusAcrossSiblingJobPickup(title: String) async throws {
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: title == "Idle Runners (2)" ? 3 : 2)
    let offer = testOffer(), runner = RunnerID(value: offer.runner)
    try #require(fixture.control.beginAssignment(worker: "linux-0", offer: offer))
    let model = CompanionModel { try fixture.control.request($0) }
    await model.update()
    let menu = SelectingRunMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let row = try #require(menu.item(withTitle: title)), detail = try row.selectSubmenu()
    let child = try #require(detail.items.first(where: { $0.submenu != nil || $0.action != nil }))
    let childMenu = child.submenu
    child.tag = SelectingRunMenu.selectedTag

    fixture.control.session(worker: "linux-0", state: .jobStarted(runner, workflowRunID: 729))
    await model.update()
    delegate.menuNeedsUpdate(menu)
    #expect(menu.item(withTitle: title) === row && detail.supermenu === menu)
    #expect(child.menu === detail && child.submenu === childMenu)
    if title == "Pause Temporarily" {
        #expect(child.representedObject as? AgentControlRequest == AgentControlRequest(action: "pause", durationSeconds: 30 * 60))
    }
    #expect(menu.item(withTitle: "Open Run for \(offer.repository)…") != nil)
}

@MainActor @Test(arguments: [true, false])
func companionKeepsIdleRunnerDetailsOpenWhenTheIdleCountCrossesTwo(initiallyGrouped: Bool) async throws {
    let fixture = try AgentControlFixture(liveClock: true, linuxSlots: 2), control = fixture.control
    let neighbor = testOffer()
    if !initiallyGrouped { try #require(control.beginAssignment(worker: "linux-0", offer: neighbor)) }
    let model = CompanionModel { try control.request($0) }
    await model.update()
    let menu = SelectingRunMenu(), delegate = CompanionDelegate(model: model)
    delegate.menuNeedsUpdate(menu)
    let workers = if initiallyGrouped {
        try #require(menu.item(withTitle: "Idle Runners (2)")).selectSubmenu()
    } else {
        menu
    }
    let row = try #require(workers.item(withTitle: "Linux · Slot 2")), detail = try row.selectSubmenu()
    let copy = try #require(detail.item(withTitle: "Copy Runner Details"))
    copy.tag = SelectingRunMenu.selectedTag

    if initiallyGrouped {
        try #require(control.beginAssignment(worker: "linux-0", offer: neighbor))
    } else {
        control.finishAssignment(worker: "linux-0")
    }
    await model.update(); delegate.menuNeedsUpdate(menu)
    if initiallyGrouped {
        #expect(menu.item(withTitle: "Idle Runners (1)")?.submenu === workers)
        #expect(workers.items == [row])
    }
    #expect(row.menu === workers && row.submenu === detail && detail.item(withTitle: "Copy Runner Details") === copy)

    let reopened = NSMenu()
    delegate.menuNeedsUpdate(reopened)
    if initiallyGrouped {
        #expect(reopened.item(withTitle: "Linux · Slot 2") != nil)
    } else {
        #expect(reopened.item(withTitle: "Idle Runners (2)")?.submenu?.item(withTitle: "Linux · Slot 2") != nil)
    }

    let assignment = testOffer(runner: testRunnerSecond, slot: 1)
    try #require(control.beginAssignment(worker: "linux-1", offer: assignment))
    await model.update(); delegate.menuNeedsUpdate(menu)
    let active = try #require(menu.item(withTitle: "Linux · Slot 2"))
    let newCopy = try #require(active.submenu?.item(withTitle: "Copy Runner Details"))
    #expect(menu.highlightedItem == nil && active !== row && newCopy !== copy)
    #expect((newCopy.representedObject as? String)?.contains(assignment.runner) == true)
}
