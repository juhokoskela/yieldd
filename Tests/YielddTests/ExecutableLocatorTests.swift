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
    let searchPath = ".:/first:relative/bin:./bin:/second"

    do {
        _ = try ExecutableLocator(searchPath: searchPath).locate("missing")
        Issue.record("Expected lookup to fail")
    } catch let error as ExecutableLocatorError {
        #expect(error == .notFound(name: "missing", searchedDirectories: ["/first", "/second"]))
    } catch {
        Issue.record("Unexpected error: \(error)")
    }
}

@Test(arguments: [
    "",
    ":/usr/bin",
    "/usr/bin:",
    "/usr/bin::/bin",
])
func rejectsEmptySearchPathComponents(_ searchPath: String) {
    #expect(throws: ExecutableLocatorError.emptySearchPathComponent) {
        try ExecutableLocator(searchPath: searchPath).locate("tool")
    }
}

@Test
func skipsExecutableInWorkingDirectory() throws {
    let name = ".yieldd-locator-" + UUID().uuidString
    let file = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(name)
    try Data().write(to: file, options: .withoutOverwriting)
    defer { try? FileManager.default.removeItem(at: file) }
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    #expect(throws: ExecutableLocatorError.notFound(name: name, searchedDirectories: [])) {
        try ExecutableLocator(searchPath: ".:relative/bin").locate(name)
    }
}

@Test
func rejectsNamesContainingAPathSeparator() {
    #expect(throws: ExecutableLocatorError.invalidName("bin/tool")) {
        try ExecutableLocator(searchPath: "/usr/bin").locate("bin/tool")
    }
}
