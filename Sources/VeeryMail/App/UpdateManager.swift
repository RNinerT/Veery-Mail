import Foundation
import Observation
import Sparkle

/// Software updates for the signed download, through Sparkle.
///
/// Only active when the app was built by scripts/release.sh, which writes the update-signing
/// public key into Info.plist. Copies built from source have no key, so they never replace
/// themselves with a release.
@MainActor
@Observable
final class UpdateManager {
    static let shared = UpdateManager()

    /// False for copies built from source: Settings explains, and the menu item is hidden.
    let isAvailable: Bool
    private(set) var canCheck = false
    private(set) var lastChecked: Date?

    var checksAutomatically = false {
        didSet { if isAvailable { updater?.automaticallyChecksForUpdates = checksAutomatically } }
    }
    var downloadsAutomatically = false {
        didSet { if isAvailable { updater?.automaticallyDownloadsUpdates = downloadsAutomatically } }
    }

    var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    @ObservationIgnored private let controller: SPUStandardUpdaterController?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    private var updater: SPUUpdater? { controller?.updater }

    private init() {
        let key = (Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String ?? ""
        isAvailable = !key.isEmpty && !feed.isEmpty && Bundle.main.bundleIdentifier != nil
        guard isAvailable else { controller = nil; return }

        let controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil,
                                                      userDriverDelegate: nil)
        self.controller = controller
        let updater = controller.updater
        checksAutomatically = updater.automaticallyChecksForUpdates
        downloadsAutomatically = updater.automaticallyDownloadsUpdates
        lastChecked = updater.lastUpdateCheckDate
        observations = [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] u, _ in
                let value = u.canCheckForUpdates
                Task { @MainActor in self?.canCheck = value }
            },
            updater.observe(\.lastUpdateCheckDate, options: [.new]) { [weak self] u, _ in
                let value = u.lastUpdateCheckDate
                Task { @MainActor in self?.lastChecked = value }
            },
        ]
    }

    /// Veery Mail → Check for Updates…: shows progress and the release notes if there's an update.
    func checkForUpdates() {
        controller?.checkForUpdates(nil)
    }
}
