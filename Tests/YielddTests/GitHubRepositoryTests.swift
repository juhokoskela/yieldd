import Foundation
import Testing
@testable import Yieldd

@Test(arguments: [
    "juhokoskela/yieldd", "a/repo", "a-b/-repo-", String(repeating: "a", count: 39) + "/repo",
    "owner/" + String(repeating: "r", count: 100),
])
func acceptsRepositoryFullName(_ value: String) throws {
    try validateGitHubRepository(value)
}

@Test(arguments: [
    "owner",
    "owner/",
    "/repository",
    "-owner/repository",
    "owner-/repository",
    "owner/.", "owner/..", "K/repo",
    String(repeating: "a", count: 40) + "/repo",
    "owner/" + String(repeating: "r", count: 101),
    "owner/repository/extra",
    "owner/repo name",
])
func rejectsInvalidRepositoryFullName(_ value: String) {
    #expect(throws: GitHubRepositoryError.invalidFormat(value)) {
        try validateGitHubRepository(value)
    }
}
