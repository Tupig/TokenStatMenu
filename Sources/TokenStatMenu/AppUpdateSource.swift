import Foundation

/// The default, unconfigured update channel is deliberately informational:
/// it opens the project's official Releases page and never installs anything.
enum AppUpdateSource {
    static let projectReleasesURL = URL(string: "https://github.com/Tupig/TokenStatMenu/releases")

    static func openProjectReleases(using handler: (URL) -> Void) {
        guard let projectReleasesURL else { return }
        handler(projectReleasesURL)
    }
}
