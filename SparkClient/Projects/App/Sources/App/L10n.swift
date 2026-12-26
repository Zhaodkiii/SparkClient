import Foundation

/// 集中管理文案 Key，避免 UI 层散落硬编码字符串。
/// `nonisolated`：工程启用 `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` 时，仍允许域模型 / 合并逻辑在非 UI 隔离域读取文案。
nonisolated enum L10n {
    nonisolated static func text(_ key: String, fallback: String? = nil, comment: StaticString = "") -> String {
        _ = comment

        for bundle in bundles {
            let value = bundle.localizedString(forKey: key, value: "__MISSING__", table: nil)
            if value != "__MISSING__" {
                return value
            }
        }

        return fallback ?? key
    }

    /// 带占位符的本地化文案，统一使用 `Locale.current` 格式化。
    nonisolated static func format(
        _ key: String,
        fallback: String? = nil,
        comment: StaticString = "",
        _ args: CVarArg...
    ) -> String {
        String(
            format: text(key, fallback: fallback, comment: comment),
            locale: Locale.current,
            arguments: args
        )
    }

    /// 读取编号后缀的本地化数组，例如 `prefix.1`、`prefix.2`。
    nonisolated static func numberedTexts(prefix: String, count: Int) -> [String] {
        guard count > 0 else { return [] }
        return (1...count).map { index in
            text("\(prefix).\(index)")
        }
    }

    nonisolated static func homeGreeting(_ name: String) -> String {
        format("home.greeting", name)
    }

    private static let bundles = preferredLocalizations().compactMap { localization -> Bundle? in
        guard let path = Bundle.main.path(forResource: localization, ofType: "lproj") else { return nil }
        return Bundle(path: path)
    }

    // The preferred language includes the script, even when the regional
    // locale is only zh_SG. Resolve against the actual installed bundles.
    private nonisolated static func preferredLocalizations() -> [String] {
        let supported = Bundle.main.localizations.filter { $0 != "Base" }
        let matches = Bundle.preferredLocalizations(from: supported, forPreferences: Locale.preferredLanguages)
        return matches.contains("en") ? matches : matches + ["en"]
    }
}
