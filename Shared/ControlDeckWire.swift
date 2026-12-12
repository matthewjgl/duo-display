// Control Deck wire: Mac media/brightness keys and Dock app shortcuts
// (PROTOCOL.md 6.12 and 6.13). Compiled into the Mac, iOS and test targets.
// Foundation-only so both ends parse the same closed allowlists.

import Foundation

/// A Mac system key the phone may ask for. A closed allowlist: anything
/// else on the wire parses to nil and is ignored.
enum MacSystemKey: String, CaseIterable {
    case brightnessDown, brightnessUp, previous, playPause, next, mute, volumeDown, volumeUp

    static let type = "systemKey"
    /// `welcome.systemKeys`: true when this Mac posts these keys on this session.
    static let welcomeKey = "systemKeys"

    /// NX_KEYTYPE_* (IOKit/hidsystem/ev_keymap.h).
    var keyType: Int {
        switch self {
        case .volumeUp: return 0
        case .volumeDown: return 1
        case .brightnessUp: return 2
        case .brightnessDown: return 3
        case .mute: return 7
        case .playPause: return 16
        case .next: return 17
        case .previous: return 18
        }
    }

    /// `data1` of the NSSystemDefined event (subtype 8) for a press or release.
    func data1(down: Bool) -> Int { (keyType << 16) | (down ? 0xA00 : 0xB00) }

    /// Volume and brightness repeat while held, as on a Mac keyboard.
    var repeats: Bool {
        switch self {
        case .brightnessDown, .brightnessUp, .volumeDown, .volumeUp: return true
        default: return false
        }
    }

    init?(_ obj: [String: Any]) {
        guard obj["type"] as? String == Self.type, let raw = obj["key"] as? String,
              let key = Self(rawValue: raw) else { return nil }
        self = key
    }

    var message: [String: Any] { ["type": Self.type, "key": rawValue] }

    /// The welcome fragment (leading comma included).
    static func welcomeField(authorized: Bool) -> String { ",\"\(welcomeKey)\":\(authorized)" }

    static func offered(by welcome: [String: Any]) -> Bool { welcome[welcomeKey] as? Bool == true }
}

/// The Mac's gate for `systemKey`: authorized keyboard input only, and a
/// bounded rate so a flood cannot hammer the volume or brightness.
struct MacSystemKeyAdmission {
    static let interval: Double = 0.04
    private var last = -Double.infinity

    mutating func admit(_ obj: [String: Any], authorized: Bool, now: Double) -> MacSystemKey? {
        guard authorized, now.isFinite, now - last >= Self.interval, let key = MacSystemKey(obj) else { return nil }
        last = now
        return key
    }
}

/// One app pinned in the Mac's Dock, offered to the phone as a shortcut.
struct MacAppShortcut: Equatable, Identifiable {
    /// The bundle identifier; also the launch allowlist key.
    let id: String
    let name: String
    /// PNG, at most `MacAppWire.maxIconBytes`. nil until its icon message arrives.
    var icon: Data?
}

enum MacAppWire {
    static let list = "macApps"
    static let icon = "macAppIcon"
    static let launch = "launchApp"
    static let limit = 8
    static let iconPixels = 64
    /// Each icon rides its own control frame, which must stay under 32768
    /// bytes after base64 (PROTOCOL.md section 4), as for `cursorImg`.
    static let maxIconBytes = 24_000
    static let maxNameLength = 64

    /// Reverse-DNS bundle identifiers only: no paths, URLs or spaces.
    static func isValidID(_ id: String) -> Bool {
        guard (1...255).contains(id.utf8.count), id.contains("."), !id.hasPrefix("."), !id.hasSuffix(".") else { return false }
        return id.unicodeScalars.allSatisfy { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "-_.".unicodeScalars.contains($0) }
    }

    /// Bundle identifiers of the pinned Dock apps, in Dock order, from the
    /// `persistent-apps` array of the `com.apple.dock` defaults. Malformed
    /// and duplicate entries are skipped.
    static func dockBundleIDs(_ persistentApps: Any?) -> [String] {
        var seen = Set<String>()
        return (persistentApps as? [Any] ?? []).compactMap { entry in
            guard let tile = (entry as? [String: Any])?["tile-data"] as? [String: Any],
                  let id = tile["bundle-identifier"] as? String, isValidID(id), seen.insert(id).inserted else { return nil }
            return id
        }
    }

    /// The list without icons. Names are trimmed to `maxNameLength`.
    static func listMessage(_ apps: [MacAppShortcut]) -> [String: Any] {
        ["type": list, "apps": apps.prefix(limit).map { ["id": $0.id, "name": String($0.name.prefix(maxNameLength))] }]
    }

    /// nil when the PNG is too large for one control frame.
    static func iconMessage(id: String, png: Data) -> [String: Any]? {
        guard isValidID(id), isPNG(png), png.count <= maxIconBytes else { return nil }
        return ["type": icon, "id": id, "png": png.base64EncodedString()]
    }

    /// The offered apps, at most `limit`, without duplicates. Malformed
    /// entries are dropped; a malformed message is nil.
    static func parseList(_ obj: [String: Any]) -> [MacAppShortcut]? {
        guard obj["type"] as? String == list, let entries = obj["apps"] as? [Any] else { return nil }
        var seen = Set<String>()
        var apps: [MacAppShortcut] = []
        for entry in entries {
            guard apps.count < limit, let fields = entry as? [String: Any],
                  let id = fields["id"] as? String, isValidID(id), seen.insert(id).inserted,
                  let name = fields["name"] as? String else { continue }
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            apps.append(MacAppShortcut(id: id, name: String(trimmed.prefix(maxNameLength)), icon: nil))
        }
        return apps
    }

    /// An icon for an offered app. Oversized or non-PNG icons are dropped.
    static func parseIcon(_ obj: [String: Any]) -> (id: String, png: Data)? {
        guard obj["type"] as? String == icon, let id = obj["id"] as? String, isValidID(id),
              let text = obj["png"] as? String, text.utf8.count <= (maxIconBytes + 2) / 3 * 4,
              let png = Data(base64Encoded: text), png.count <= maxIconBytes, isPNG(png) else { return nil }
        return (id, png)
    }

    static func launchMessage(id: String) -> [String: Any] { ["type": launch, "id": id] }

    /// The bundle ID to launch, only when the Mac offered it on this session.
    static func parseLaunch(_ obj: [String: Any], offered: Set<String>) -> String? {
        guard obj["type"] as? String == launch, let id = obj["id"] as? String, offered.contains(id) else { return nil }
        return id
    }

    private static func isPNG(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
    }
}

/// The Mac's gate for `launchApp`: authorized input, an app it offered on
/// this session, at most one launch per second.
struct MacAppLaunchAdmission {
    static let interval: Double = 1
    private var last = -Double.infinity

    mutating func admit(_ obj: [String: Any], offered: Set<String>, authorized: Bool, now: Double) -> String? {
        guard authorized, now.isFinite, now - last >= Self.interval,
              let id = MacAppWire.parseLaunch(obj, offered: offered) else { return nil }
        last = now
        return id
    }
}
