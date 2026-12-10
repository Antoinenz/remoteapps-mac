import Foundation

/// Where this build of the app lives online. Every link and the updater read from here, so
/// moving the project (or renaming it) is a one-file change.
enum Project {
    /// GitHub "owner/name" of the repository that publishes releases of this build.
    static let repo = "Antoinenz/kkguai"

    static let repoURL = URL(string: "https://github.com/\(repo)")!
    static let releasesAPI = URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!
    /// Setup instructions for the Windows side (English section of the README).
    static let setupGuideURL = URL(string: "https://github.com/\(repo)#english")!
    /// The registry file that turns on RemoteApp, as shipped in the repository.
    static let remoteAppRegURL = URL(string: "https://github.com/\(repo)/blob/main/remote/enable-remoteapp.reg")!

    /// A new GitHub issue with the app and macOS versions already filled in. Nothing is sent
    /// until the user reviews the form and submits it in their browser.
    static func newIssueURL() -> URL {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"
        let body = """
        **What happened?**


        **What did you expect?**


        **Steps to reproduce**
        1.

        ---
        App: \(version)
        macOS: \(ProcessInfo.processInfo.operatingSystemVersionString)

        <!-- Diagnostics (app menu → Save Diagnostics…) can help. They include host names and recent log lines, so check them before attaching: issues are public. -->
        """
        var components = URLComponents(string: "https://github.com/\(repo)/issues/new")!
        components.queryItems = [URLQueryItem(name: "body", value: body)]
        return components.url ?? repoURL
    }
}
