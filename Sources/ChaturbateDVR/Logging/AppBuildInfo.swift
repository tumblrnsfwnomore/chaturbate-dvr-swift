import Foundation

enum AppBuildInfo {
    static var label: String {
        let info = Bundle.main.infoDictionary
        guard let version = info?["CFBundleShortVersionString"] as? String,
              let build = info?["CFBundleVersion"] as? String else {
            return "dev build"
        }
        return "v\(version) · \(build)"
    }
}
