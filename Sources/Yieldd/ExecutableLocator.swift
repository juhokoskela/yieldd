import Foundation

struct ExecutableLocator {
    let searchPath: String
    private let fileManager: FileManager

    init(
        searchPath: String = ProcessInfo.processInfo.environment["PATH"] ?? "",
        fileManager: FileManager = .default
    ) {
        self.searchPath = searchPath
        self.fileManager = fileManager
    }

    func locate(_ name: String) throws -> URL {
        guard !name.isEmpty,
              !name.utf8.contains(UInt8(ascii: "/")),
              !name.utf8.contains(0) else {
            throw ExecutableLocatorError.invalidName(name)
        }

        // POSIX splits PATH on raw ":" bytes and tests absolute paths by leading "/" byte.
        let entries = searchPath.utf8
            .split(separator: UInt8(ascii: ":"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard entries.allSatisfy({ !$0.isEmpty }) else {
            throw ExecutableLocatorError.emptySearchPathComponent
        }
        let directories = entries.filter { $0.utf8.first == UInt8(ascii: "/") }
        for directory in directories {
            let candidate = URL(fileURLWithPath: directory, isDirectory: true)
                .appendingPathComponent(name, isDirectory: false)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory) else {
                continue
            }
            if !isDirectory.boolValue, fileManager.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }

        throw ExecutableLocatorError.notFound(name: name, searchedDirectories: directories)
    }
}

enum ExecutableLocatorError: Error, Equatable {
    case invalidName(String)
    case emptySearchPathComponent
    case notFound(name: String, searchedDirectories: [String])
}

extension ExecutableLocatorError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case let .invalidName(name):
            "Invalid executable name: \(name)"
        case .emptySearchPathComponent:
            "PATH must not contain empty components; yieldd does not interpret them as the working directory."
        case let .notFound(name, searchedDirectories):
            "Could not find executable \(name) in PATH directories: \(searchedDirectories.joined(separator: ", "))"
        }
    }
}
