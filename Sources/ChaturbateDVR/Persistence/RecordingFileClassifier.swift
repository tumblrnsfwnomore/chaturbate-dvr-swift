import Foundation

enum RecordingFileClassifier {
    static func isTemporaryFileName(_ fileName: String) -> Bool {
        let lowerName = fileName.lowercased()
        if lowerName.hasPrefix(".cbdvr_work_")
            || lowerName.hasPrefix("cbdvr_inprogress_")
            || lowerName.contains("_finalizing_")
            || lowerName.contains("_audiosync_")
            || lowerName.contains(".sb-") {
            return true
        }

        let stem = URL(fileURLWithPath: fileName).deletingPathExtension().lastPathComponent
        return hasUUIDSuffix(in: stem, after: "_trim_")
            || hasUUIDSuffix(in: stem, after: "_trim_backup_")
    }

    private static func hasUUIDSuffix(in stem: String, after marker: String) -> Bool {
        let lowerStem = stem.lowercased()
        guard let range = lowerStem.range(of: marker, options: .backwards) else {
            return false
        }
        return UUID(uuidString: String(lowerStem[range.upperBound...])) != nil
    }
}
