import Foundation
import WidgetKit

extension Notification.Name {
    /// The stored Mac or its screen picture changed. Home reloads its preview.
    static let macScreenPreviewChanged = Notification.Name("SideExtend.macScreenPreviewChanged")
}

extension MacWidgetStore {
    static let shared = MacWidgetStore(defaults: MacHomeWidgetState.store, directory: MacScreenPreview.sharedDirectory,
                                       reloadPicture: {
                                           WidgetCenter.shared.reloadTimelines(ofKind: MacHomeWidgetState.previewWidgetKind)
                                           WidgetCenter.shared.reloadTimelines(ofKind: MacHomeWidgetState.actionsWidgetKind)
                                           NotificationCenter.default.post(name: .macScreenPreviewChanged, object: nil)
                                       },
                                       reload: {
                                           WidgetCenter.shared.reloadAllTimelines()
                                           NotificationCenter.default.post(name: .macScreenPreviewChanged, object: nil)
                                       })

    #if DEBUG
    /// The offline UI fixture: ready on Wi-Fi and Away from Home, with the
    /// screen setting on and a drawn stand-in picture, so each widget can be
    /// checked on a simulator. The picture goes through the normal commit.
    func writeFixture(macID: String?, name: String, picture: Bool = true) {
        guard let macID else { return write(nil) }
        UserDefaults.standard.set(true, forKey: MacHomeWidgetState.showScreenKey)
        writeFixtureState(macID: macID, name: name, screenPreviews: true)
        if picture, let job = begin(sessionMac: macID), let image = MacScreenPreview.fixtureImage(),
           let jpeg = MacScreenPreview.jpeg(image) {
            commit(jpeg, for: job)
        }
    }

    private static var previewsOffFixtureStarted = false

    /// The previews-off fixture: the setting starts off once per launch and
    /// the Mac has no picture. Once the person turns previews on from Home,
    /// its refresh succeeds through `writeFixture`, and later writes keep
    /// that picture.
    func writePreviewsOffFixture(macID: String?, name: String) {
        guard let macID else { return write(nil) }
        if !Self.previewsOffFixtureStarted {
            Self.previewsOffFixtureStarted = true
            UserDefaults.standard.set(false, forKey: MacHomeWidgetState.showScreenKey)
        }
        writeFixtureState(macID: macID, name: name, screenPreviews: screenPreviewsOn)
    }

    /// The fixture Mac, ready on Wi-Fi and Away from Home. The same Mac keeps
    /// its token and, while previews stay on, its picture.
    private func writeFixtureState(macID: String, name: String, screenPreviews: Bool) {
        let now = Date()
        let same = stored?.peerID == macID ? stored : nil
        var state = MacHomeWidgetState(peerID: macID, name: name, token: same?.token ?? UUID(), lastSeen: now, route: .wifi,
                                       wifi: .init(ready: true, at: now), relay: .init(ready: true, at: now),
                                       relaySetUp: true, screenPreviews: screenPreviews)
        if screenPreviews { state.preview = same?.preview }
        write(state)
    }
    #endif
}
