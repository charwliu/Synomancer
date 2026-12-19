import Foundation

enum AppInterfaceLanguage: String, CaseIterable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    static let preferenceKey = "interfaceLanguage"
    static let defaultValue = AppInterfaceLanguage.simplifiedChinese
    static let launchLanguage = UserDefaults.standard.string(forKey: preferenceKey)
        .flatMap(AppInterfaceLanguage.init(rawValue:)) ?? defaultValue

    var displayName: String {
        switch self {
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }

    func prepareForNextLaunch() {
        let defaults = UserDefaults.standard
        let languages = [rawValue]
        if defaults.stringArray(forKey: "AppleLanguages") != languages {
            defaults.set(languages, forKey: "AppleLanguages")
        }
    }
}
