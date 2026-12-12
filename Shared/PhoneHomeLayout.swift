import Foundation

/// The Home presentations a person can choose in Settings. Every layout reads
/// the same `PhoneHomeSnapshot` and calls the same `PhoneHomeActions`, so a
/// switch changes only what is drawn. Raw values are stored: never rename one,
/// and add new layouts as new cases.
enum PhoneHomeLayout: String, CaseIterable, Identifiable {
    case studio, classic

    static let defaultsKey = "sideextend.home.layout"
    /// What a person who never chose, or whose stored layout no longer
    /// exists in this build, sees.
    static let standard: Self = .studio

    init(stored: String?) {
        self = stored.flatMap(Self.init(rawValue:)) ?? Self.standard
    }

    var id: Self { self }

    var title: String {
        switch self {
        case .studio: return "Studio"
        case .classic: return "Classic"
        }
    }

    var summary: String {
        switch self {
        case .studio: return "A still preview of your Mac’s screen, with Quick Connect and shortcuts below."
        case .classic: return "The original Home with the Mac card, shortcut tiles and the connection strip."
        }
    }
}
