/// The languages Polylens offers as translation targets, sorted by name.
/// `WebExtension/popup.html` carries the same list for the popup's picker; a
/// test keeps the two in step.
public struct TargetLanguage: Sendable, Equatable, Identifiable {
    public let code: String
    public let name: String

    public var id: String { code }

    public static let all: [TargetLanguage] = [
        TargetLanguage(code: "BG", name: "Bulgarian"),
        TargetLanguage(code: "ZH-HANS", name: "Chinese (Simplified)"),
        TargetLanguage(code: "ZH-HANT", name: "Chinese (Traditional)"),
        TargetLanguage(code: "CS", name: "Czech"),
        TargetLanguage(code: "DA", name: "Danish"),
        TargetLanguage(code: "NL", name: "Dutch"),
        TargetLanguage(code: "EN-US", name: "English (American)"),
        TargetLanguage(code: "EN-GB", name: "English (British)"),
        TargetLanguage(code: "ET", name: "Estonian"),
        TargetLanguage(code: "FI", name: "Finnish"),
        TargetLanguage(code: "FR", name: "French"),
        TargetLanguage(code: "DE", name: "German"),
        TargetLanguage(code: "EL", name: "Greek"),
        TargetLanguage(code: "HU", name: "Hungarian"),
        TargetLanguage(code: "ID", name: "Indonesian"),
        TargetLanguage(code: "IT", name: "Italian"),
        TargetLanguage(code: "JA", name: "Japanese"),
        TargetLanguage(code: "KO", name: "Korean"),
        TargetLanguage(code: "LV", name: "Latvian"),
        TargetLanguage(code: "LT", name: "Lithuanian"),
        TargetLanguage(code: "NB", name: "Norwegian Bokmål"),
        TargetLanguage(code: "PL", name: "Polish"),
        TargetLanguage(code: "PT-BR", name: "Portuguese (Brazilian)"),
        TargetLanguage(code: "PT-PT", name: "Portuguese (European)"),
        TargetLanguage(code: "RO", name: "Romanian"),
        TargetLanguage(code: "RU", name: "Russian"),
        TargetLanguage(code: "SK", name: "Slovak"),
        TargetLanguage(code: "SL", name: "Slovenian"),
        TargetLanguage(code: "ES", name: "Spanish"),
        TargetLanguage(code: "SV", name: "Swedish"),
        TargetLanguage(code: "TR", name: "Turkish"),
        TargetLanguage(code: "UK", name: "Ukrainian")
    ]
}
