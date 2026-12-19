import Foundation

/// What Settings says after a model update check, and whether it offers a re-download (#349).
/// Every message names an action the app actually has — a re-download where one would change the
/// files Parley loads — or says there is nothing to do. Files Hugging Face added beside the ones Parley
/// loads are named, never promised to a Parley update: no version of Parley loads them
/// (`Encoder_v2.mlmodelc` is an SDK opt-in; owner feedback, 0.13.0-beta.1).
public enum ModelUpdateNotice {
    public static func message(for status: ManifestUpdateStatus) -> String {
        switch status {
        case .upToDate(let sha):
            return "Up to date (\(short(sha)))."
        case .loadedFilesUnchanged(let local, let remote, let allAdded):
            // Only model files and their JSON are worth naming; a README is not.
            let added = allAdded.filter { name in
                [".mlmodelc", ".mlpackage", ".json"].contains { name.hasSuffix($0) }
            }
            guard !added.isEmpty else {
                return "Up to date (\(short(local))). Hugging Face has a newer commit (\(short(remote))), "
                    + "but none of the files Parley uses changed."
            }
            return "Up to date (\(short(local))). Hugging Face has added \(list(added)), which this "
                + "version of Parley doesn’t use. Nothing to do."
        case .updateAvailable(let local, let remote, let when, let changed):
            let date = when.map { ", \($0.prefix(10))" } ?? ""
            return "Update available: \(list(changed)) changed on Hugging Face (\(short(local)) → \(short(remote))\(date)). "
                + "Re-download the model to apply it."
        case .noBaseline:
            return "No record yet of which model version is on this Mac. Re-download the model to record one."
        case .checkFailed(let reason):
            return "Check failed: \(reason)"
        }
    }

    /// What Settings says when a re-download fails. `afterSwap`: the new model was already in place (a later
    /// step, the diarizer download, failed). "Unchanged" is said only when it is known to be true.
    public static func redownloadFailed(_ error: Error, afterSwap: Bool) -> String {
        let kept = !afterSwap && ((error as? ModelRedownloadError)?.keptCurrentModel ?? true)
        return "Re-download failed: \(error.localizedDescription)" + (kept ? " The current model is unchanged." : "")
    }

    /// Whether a re-download would do something: apply changed files, or record the missing baseline.
    public static func offersRedownload(for status: ManifestUpdateStatus) -> Bool {
        switch status {
        case .updateAvailable, .noBaseline: return true
        case .upToDate, .loadedFilesUnchanged, .checkFailed: return false
        }
    }

    private static func short(_ sha: String) -> String { String(sha.prefix(7)) }

    private static func list(_ names: [String]) -> String {
        switch names.count {
        case 0: return "files"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        default: return names.dropLast().joined(separator: ", ") + " and " + names[names.count - 1]
        }
    }
}
