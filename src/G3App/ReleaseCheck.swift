import Foundation
import Combine
#if canImport(Sparkle)
import Sparkle
#endif

final class ReleaseCheck: ObservableObject {
    static let current = Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "0.3.1"
    static func parts(_ value:String) -> [Int]? {
        let fields = value.split(separator:".",omittingEmptySubsequences:false)
        let numbers = fields.compactMap { Int($0) }
        guard fields.count == 3, numbers.count == 3,
              numbers.map(String.init).joined(separator:".") == value,
              numbers.allSatisfy({ $0 >= 0 }) else { return nil }
        return numbers
    }
    #if canImport(Sparkle)
    private var controller: SPUStandardUpdaterController?
    #endif

    func check(automatic:Bool = false) {
        #if canImport(Sparkle)
        if controller == nil {
            let prefs = UserDefaults.standard
            if prefs.object(forKey:"SUEnableAutomaticChecks") == nil,
               let previous = prefs.object(forKey:"g3.checkUpdates") as? Bool {
                prefs.set(previous,forKey:"SUEnableAutomaticChecks")
            }
            controller = SPUStandardUpdaterController(startingUpdater:true,updaterDelegate:nil,userDriverDelegate:nil)
        }
        guard let updater = controller?.updater else { return }
        if automatic {
            if updater.automaticallyChecksForUpdates { updater.checkForUpdatesInBackground() }
        } else {
            updater.checkForUpdates()
        }
        #endif
    }

    func setAutomatic(_ enabled:Bool) {
        #if canImport(Sparkle)
        controller?.updater.automaticallyChecksForUpdates = enabled
        #endif
    }
}

// Resolve dynamic AppKit strings as well as SwiftUI labels.
func g3Text(_ russian:String,_ english:String) -> String {
    UserDefaults.standard.string(forKey:"g3.language") == "en" ? english : russian
}
