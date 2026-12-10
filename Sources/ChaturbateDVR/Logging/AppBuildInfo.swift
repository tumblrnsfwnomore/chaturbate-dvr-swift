import Foundation

enum AppBuildInfo {
    static var diagnosticLabel: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "dev"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown"
        return "\(version)-\(build)".replacingOccurrences(of: " ", with: "_")
    }

    static var label: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else {
            return "dev build"
        }
        return "v\(version) · \(build)"
    }
}
