import Testing
@testable import EmberSyncKit

/// EP231: the line that says which build is installed.
struct InstalledBuildTests {
    private static let hash = "0123abc4567890def0123abc4567890def012345"

    private func build(_ commit: Any?) -> InstalledBuild {
        var info: [String: Any] = ["CFBundleShortVersionString": "0.1.0", "CFBundleVersion": "1"]
        info[InstalledBuild.commitKey] = commit
        return InstalledBuild(info: info)
    }

    @Test func aKnownCommitShowsItsFirstSevenCharacters() {
        #expect(build(Self.hash).line == "Version 0.1.0 (1) · commit 0123abc")
        #expect(build("0123abc").line == "Version 0.1.0 (1) · commit 0123abc")
    }

    @Test func aChangedSourceIsMarked() {
        #expect(build(Self.hash + "-dirty").line == "Version 0.1.0 (1) · commit 0123abc with uncommitted changes")
    }

    @Test func aBuildThatDoesNotKnowItsCommitSaysSo() {
        // No key, an empty setting, an unfilled one, a branch name, a hash cut too short, one too long, and other text.
        let unknown: [Any?] = [nil, "", "-dirty", "$(EMBERPAD_COMMIT)", "main", "0123ab", Self.hash + "0", "0123ABC",
                               "0123abc-changed", " 0123abc", "0123abc\n", 1_234_567]
        for value in unknown {
            #expect(build(value).line == "Version 0.1.0 (1) · commit not recorded", "\(String(describing: value))")
        }
    }
}
