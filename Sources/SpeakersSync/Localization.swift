import Foundation

enum AppLanguage: String, CaseIterable, Identifiable {
    case system, english, chinese
    static let key = "language"
    var id: String { rawValue }
    var usesChinese: Bool {
        switch self {
        case .system: return Self.isChinese(Locale.preferredLanguages)
        case .english: return false
        case .chinese: return true
        }
    }
    /// Chinese when it is the first system language, English for everything else.
    static func isChinese(_ preferred: [String]) -> Bool {
        preferred.first?.lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first == "zh"
    }
    static var current: AppLanguage {
        get { UserDefaults.standard.string(forKey: key).flatMap(AppLanguage.init) ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: key) }
    }
}

/// Picks the text for the current app language.
func L(_ english: String, _ chinese: String) -> String {
    AppLanguage.current.usesChinese ? chinese : english
}
