import Foundation

/// Which build of Ember Slate or Ember Companion is installed (EP231): the version, then the commit it was built from.
/// The build setting `EMBERPAD_COMMIT` puts the commit in the app's Info.plist; `scripts/build-commit.sh` prints it for a
/// git checkout. Anything that is not a commit hash counts as not recorded, so the app never names a wrong one.
public struct InstalledBuild: Equatable, Sendable {
    /// The Info.plist key both apps fill from `EMBERPAD_COMMIT`.
    public static let commitKey = "EmberCommit"

    /// For example "0.1.0 (1)".
    public let version: String
    /// The first seven characters of the commit, or nil when the build did not record one.
    public let commit: String?
    /// The source held changes that were not committed, so the commit alone does not describe the build.
    public let hasUncommittedChanges: Bool

    public init(info: [String: Any]) {
        version = "\(info["CFBundleShortVersionString"] as? String ?? "?") (\(info["CFBundleVersion"] as? String ?? "?"))"
        let match = (info[Self.commitKey] as? String)?.wholeMatch(of: #/([0-9a-f]{7,40})(-dirty)?/#)
        commit = match.map { String($0.output.1.prefix(7)) }
        hasUncommittedChanges = match?.output.2 != nil
    }

    /// The line both apps show.
    public var line: String {
        guard let commit else { return "Version \(version) · commit not recorded" }
        return "Version \(version) · commit \(commit)" + (hasUncommittedChanges ? " with uncommitted changes" : "")
    }
}
