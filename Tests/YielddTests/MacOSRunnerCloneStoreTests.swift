import Foundation
import Testing
@testable import Yieldd

@Test
func cloneSweepRemovesOnlyUnleasedDirectoriesAndNeverFollowsSymlinks() throws {
    let f1 = try ProbeBundleFixture(), s1 = MacOSRunnerCloneStore(rootURL: f1.cloneRootURL)
    let retained = ["notes.bundle", "yieldd-invalid_name.bundle", "yieldd-macos-other.backup"]
    for name in retained + ["yieldd-macos-incomplete.creating", "yieldd-macos-abandoned.bundle"] {
        try FileManager.default.createDirectory(at: f1.cloneRootURL.appendingPathComponent(name), withIntermediateDirectories: true)
    }
    let file = f1.cloneRootURL.appendingPathComponent("yieldd-regular-file.bundle")
    try Data("keep".utf8).write(to: file)
    let link = f1.cloneRootURL.appendingPathComponent("yieldd-external.bundle")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: f1.templateURL)
    try s1.removeUnleased(); try s1.removeUnleased()
    try #expect(Set(FileManager.default.contentsOfDirectory(atPath: f1.cloneRootURL.path)) == Set(retained + [file.lastPathComponent, link.lastPathComponent])
        && Data(contentsOf: f1.templateURL.appendingPathComponent("Disk.img")) == f1.disk)

    let f2 = try ProbeBundleFixture(), s2 = MacOSRunnerCloneStore(rootURL: f2.cloneRootURL)
    let clone = try s2.bundleURL(for: RunnerID(value: "yieldd-macos-abandoned"))
    try FileManager.default.createDirectory(at: clone, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: clone.appendingPathComponent("shared"), withDestinationURL: f2.templateURL)
    try s2.removeUnleased()
    try #expect(f2.cloneRootContents().isEmpty && Data(contentsOf: f2.templateURL.appendingPathComponent("Disk.img")) == f2.disk)

    let f3 = try ProbeBundleFixture()
    try FileManager.default.createSymbolicLink(at: f3.cloneRootURL, withDestinationURL: f3.templateURL)
    let s3 = MacOSRunnerCloneStore(rootURL: f3.cloneRootURL), id3 = RunnerID(value: "yieldd-macos-protected")
    let target = f3.templateURL.appendingPathComponent("\(id3.value).bundle")
    try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
    #expect(throws: MacOSRunnerCloneStoreError.self) { try s3.removeUnleased() }
    #expect(throws: MacOSRunnerCloneStoreError.self) { try s3.remove(id3) }
    #expect(FileManager.default.fileExists(atPath: target.path))

    let f4 = try ProbeBundleFixture()
    try MacOSRunnerCloneStore(rootURL: f4.cloneRootURL).removeUnleased()
    #expect(!FileManager.default.fileExists(atPath: f4.cloneRootURL.path))

    let f5 = try ProbeBundleFixture()
    let legacyProbes = f5.rootURL.appendingPathComponent("macos-probes", isDirectory: true)
    let abandonedProbe = legacyProbes.appendingPathComponent("yieldd-net-\(UUID().uuidString.lowercased()).bundle", isDirectory: true)
    let sentinel = legacyProbes.appendingPathComponent("keep-sentinel.bundle", isDirectory: true)
    try FileManager.default.createDirectory(at: abandonedProbe, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: sentinel, withIntermediateDirectories: true)
    try MacOSRunnerCloneStore(rootURL: f5.cloneRootURL, legacyProbeRootURL: legacyProbes).removeUnleased()
    #expect(!FileManager.default.fileExists(atPath: abandonedProbe.path) && FileManager.default.fileExists(atPath: sentinel.path))
}

@Test
func cloneSweepAndRemovalContinueAcrossPartialFailures() throws {
    let f1 = try ProbeBundleFixture(), s1 = MacOSRunnerCloneStore(rootURL: f1.cloneRootURL)
    let blocked = try s1.bundleURL(for: RunnerID(value: "yieldd-macos-blocked")), removable = try s1.creatingURL(for: RunnerID(value: "yieldd-macos-removable"))
    for url in [blocked, removable] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("state".utf8).write(to: url.appendingPathComponent("state"))
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
    #expect(throws: MacOSRunnerCloneStoreError.self) { try s1.removeUnleased() }
    #expect(FileManager.default.fileExists(atPath: blocked.path) && !FileManager.default.fileExists(atPath: removable.path))

    let f2 = try ProbeBundleFixture(), s2 = MacOSRunnerCloneStore(rootURL: f2.cloneRootURL), id2 = RunnerID(value: "yieldd-macos-partial")
    let incomplete = try s2.creatingURL(for: id2), published = try s2.bundleURL(for: id2)
    for url in [incomplete, published] {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try Data("state".utf8).write(to: url.appendingPathComponent("state"))
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: incomplete.path)
    defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: incomplete.path) }
    #expect(throws: MacOSRunnerCloneStoreError.self) { try s2.remove(id2) }
    #expect(!FileManager.default.fileExists(atPath: published.path))
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: incomplete.path)
    try s2.remove(id2)
    #expect(try f2.cloneRootContents().isEmpty)
}
