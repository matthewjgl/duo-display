import Foundation

enum DesktopConnectionRoute: String, CaseIterable, Identifiable {
    case usb, wifi, awayFromHome

    var id: Self { self }
    var title: String {
        switch self {
        case .usb: return "USB"
        case .wifi: return "Wi-Fi / LAN"
        case .awayFromHome: return "Away from Home"
        }
    }

    var symbol: String {
        switch self {
        case .usb: return "cable.connector"
        case .wifi: return "wifi"
        case .awayFromHome: return "globe"
        }
    }
}
