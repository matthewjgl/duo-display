import Foundation
import WidgetKit

extension MacWidgetStore {
    static let shared = MacWidgetStore(defaults: MacHomeWidgetState.store, directory: MacScreenPreview.sharedDirectory,
                                       reloadPicture: {
                                           WidgetCenter.shared.reloadTimelines(ofKind: MacHomeWidgetState.previewWidgetKind)
                                           WidgetCenter.shared.reloadTimelines(ofKind: MacHomeWidgetState.actionsWidgetKind)
                                       },
                                       reload: { WidgetCenter.shared.reloadAllTimelines() })

    #if DEBUG
    /// The offline UI fixture: ready on Wi-Fi and Away from Home, with the
    /// screen setting on and a drawn stand-in picture, so each widget can be
    /// checked on a simulator. The picture goes through the normal commit.
    func writeFixture(macID: String?, name: String) {
        guard let macID else { return write(nil) }
        let now = Date()
        UserDefaults.standard.set(true, forKey: MacHomeWidgetState.showScreenKey)
        let token = stored?.peerID == macID ? stored?.token : nil
        write(MacHomeWidgetState(peerID: macID, name: name, token: token ?? UUID(), lastSeen: now, route: .wifi,
                                 wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now),
                                 relaySetUp: true, screenPreviews: true))
        if let job = begin(sessionMac: macID), let image = MacScreenPreview.fixtureImage(),
           let jpeg = MacScreenPreview.jpeg(image) {
            commit(jpeg, for: job)
        }
    }
    #endif
}
