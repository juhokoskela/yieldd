import Foundation
import Testing
@testable import Yieldd

@Test
func findsExecutableInSearchPath() throws {
    let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("yieldd-locator-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }

    let executable = directory.appendingPathComponent("tool")
    #expect(FileManager.default.createFile(atPath: executable.path, contents: Data()))
    try FileManager.default.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: executable.path
    )

    let located = try ExecutableLocator(searchPath: ".:relative/bin:" + directory.path).locate("tool")

    #expect(located == executable)
}

@Test
func reportsSearchedDirectoriesWhenExecutableIsMissing() {
    let searchPath = ".:/first:relative/bin:./bin:/\u{0301}tools:/second"

    do {
        _ = try ExecutableLocator(searchPath: searchPath).locate("missing")
        Issue.record("Expected lookup to fail")
    } catch let error as ExecutableLocatorError {
        #expect(error == .notFound(name: "missing", searchedDirectories: ["/first", "/\u{0301}tools", "/second"]))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test(arguments: [
    "",
    ":/usr/bin",
    ":\u{0301}relative:/usr/bin",
    "/usr/bin:",
    "/usr/bin::/bin",
])
func rejectsEmptySearchPathComponents(_ searchPath: String) {
    #expect(throws: ExecutableLocatorError.emptySearchPathComponent) {
        try ExecutableLocator(searchPath: searchPath).locate("tool")
    }
}

@Test
func skipsExecutableInWorkingDirectory() async {
    await #expect(processExitsWith: .success) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("yieldd-locator-cwd-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        guard FileManager.default.changeCurrentDirectoryPath(directory.path) else { exit(2) }
        let name = "local-tool"
        let file = directory.appendingPathComponent(name)
        try Data().write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        do {
            _ = try ExecutableLocator(searchPath: ".:relative/bin").locate(name)
            exit(3)
        } catch ExecutableLocatorError.notFound(name: name, searchedDirectories: []) {
            // Expected: non-absolute PATH entries are skipped without searching CWD.
        }
    }
}

@Test(arguments: [
    "bin/tool",
    "bin/\u{0301}tool",
    "bad\0name",
])
func rejectsNamesContainingAPathSeparator(_ name: String) {
    #expect(throws: ExecutableLocatorError.invalidName(name)) {
        try ExecutableLocator(searchPath: "/usr/bin").locate(name)
    }
}
