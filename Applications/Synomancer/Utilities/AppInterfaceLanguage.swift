import Foundation
import Observation
import SwiftUI

enum AppInterfaceLanguage: String, CaseIterable {
    case simplifiedChinese = "zh-Hans"
    case english = "en"

    static let preferenceKey = "interfaceLanguage"
    static let defaultValue = AppInterfaceLanguage.simplifiedChinese
    var locale: Locale { Locale(identifier: rawValue) }

    var displayName: String {
        switch self {
        case .simplifiedChinese: "简体中文"
        case .english: "English"
        }
    }

    func applyPlatformLanguage() {
        let defaults = UserDefaults.standard
        let languages = [rawValue]
        if defaults.stringArray(forKey: "AppleLanguages") != languages {
            defaults.set(languages, forKey: "AppleLanguages")
        }
    }
}

final class AppInterfaceLanguageSettings: Observable, Sendable {
    static let shared = AppInterfaceLanguageSettings()
    private let observation = ObservationRegistrar()

    var language: AppInterfaceLanguage {
        observation.access(self, keyPath: \.language)
        return UserDefaults.standard.string(forKey: AppInterfaceLanguage.preferenceKey)
            .flatMap(AppInterfaceLanguage.init(rawValue:)) ?? .defaultValue
    }

    @MainActor
    func select(_ language: AppInterfaceLanguage) {
        guard language != self.language else { return }
        observation.withMutation(of: self, keyPath: \.language) {
            UserDefaults.standard.set(language.rawValue, forKey: AppInterfaceLanguage.preferenceKey)
            language.applyPlatformLanguage()
        }
    }
}

extension String {
    init(appLocalized resource: LocalizedStringResource) {
        var resource = resource
        resource.locale = AppInterfaceLanguageSettings.shared.language.locale
        self.init(localized: resource)
    }
}

private struct AppInterfaceLocaleModifier: ViewModifier {
    let onChange: (AppInterfaceLanguage) -> Void

    func body(content: Content) -> some View {
        let language = AppInterfaceLanguageSettings.shared.language
        content
            .environment(\.locale, language.locale)
            .onChange(of: language) { _, language in onChange(language) }
    }
}

extension View {
    // Used by content hosted outside a SwiftUI scene.
    func appInterfaceLocale(onChange: @escaping (AppInterfaceLanguage) -> Void = { _ in }) -> some View {
        modifier(AppInterfaceLocaleModifier(onChange: onChange))
    }
}
