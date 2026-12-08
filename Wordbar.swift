import AppKit
import Carbon
import CryptoKit
import ImageIO
import SQLite3
import SwiftUI
import UniformTypeIdentifiers
import WebKit

private struct AccentPreset: Identifiable {
    let name: String
    let hex: String
    var id: String { hex }
    static let choices = [
        AccentPreset(name: "esai 绿", hex: "#0A8552"),
        AccentPreset(name: "经典蓝", hex: "#2878ED"),
        AccentPreset(name: "鸢尾紫", hex: "#8054D6"),
        AccentPreset(name: "琥珀橙", hex: "#C66A08"),
        AccentPreset(name: "玫瑰红", hex: "#D5446F"),
        AccentPreset(name: "湖水青", hex: "#008A93")
    ]
}

private struct AccentRGB {
    let red: Double
    let green: Double
    let blue: Double

    init?(hex: String) {
        let value = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = value.hasPrefix("#") ? String(value.dropFirst()) : value
        guard digits.count == 6, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
              let bits = UInt32(digits, radix: 16) else { return nil }
        red = Double((bits >> 16) & 255) / 255
        green = Double((bits >> 8) & 255) / 255
        blue = Double(bits & 255) / 255
    }

    init(red: Double, green: Double, blue: Double) {
        self.red = min(1, max(0, red))
        self.green = min(1, max(0, green))
        self.blue = min(1, max(0, blue))
    }

    var hex: String {
        String(format: "#%02X%02X%02X", Int((red * 255).rounded()),
            Int((green * 255).rounded()), Int((blue * 255).rounded()))
    }

    private var luminance: Double {
        func linear(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(red) + 0.7152 * linear(green) + 0.0722 * linear(blue)
    }

    func readable(onDark: Bool) -> AccentRGB {
        var value = self
        for _ in 0..<32 {
            if onDark ? value.luminance >= 0.32 : value.luminance <= 0.17 { break }
            let target = onDark ? 1.0 : 0.0
            value = AccentRGB(red: value.red * 0.94 + target * 0.06,
                green: value.green * 0.94 + target * 0.06,
                blue: value.blue * 0.94 + target * 0.06)
        }
        return value
    }
}

// Surface levels and hairlines follow esai's panel design tokens.
private enum WordSurface {
    static let raised = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.065) : NSColor.black.withAlphaComponent(0.045)
    })
    static let sunken = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? NSColor.white.withAlphaComponent(0.045) : NSColor.black.withAlphaComponent(0.03)
    })
    static let hairline = Color(nsColor: .separatorColor)
}

private enum SearchBarMetrics {
    static let iconWidth: CGFloat = 16
    static let leadingPadding: CGFloat = 10
    static let trailingPadding: CGFloat = 8
    static let iconTextGap: CGFloat = 6
    static let compactWidth: CGFloat = 156
    static let compactHeight: CGFloat = 28
    static let expandedHeight: CGFloat = 32
    static var textLeadingInset: CGFloat { leadingPadding + iconWidth + iconTextGap }

    static func textDoesNotOverlapIcon(textOriginX: CGFloat) -> Bool {
        textOriginX >= textLeadingInset
    }
}

private enum SearchNavigation {
    static func page(forQuery query: String, currentPage: String) -> String {
        if !query.isEmpty { return "search" }
        if currentPage == "search" { return "study" }
        return currentPage
    }
}

private enum PanelKeyPolicy {
    enum EscapeAction: Equatable {
        case passThrough
        case resignFocus
        case clearQuery
        case closePanel
    }

    static func escapeAction(hasMarkedText: Bool, searchFieldFocused: Bool, queryIsEmpty: Bool) -> EscapeAction {
        if hasMarkedText { return .passThrough }
        if searchFieldFocused && !queryIsEmpty { return .clearQuery }
        if searchFieldFocused { return .resignFocus }
        return .closePanel
    }

    static func shouldHijackTypedCharacter(hasMarkedText: Bool, textFieldFocused: Bool) -> Bool {
        !(hasMarkedText || textFieldFocused)
    }

    /// Return on the finished study panel starts another batch. It stays out of search and out of an open card.
    static func shouldContinueOnReturn(page: String, hasCurrentWord: Bool, searchQueryEmpty: Bool, hasMarkedText: Bool) -> Bool {
        page == "study" && !hasCurrentWord && searchQueryEmpty && !hasMarkedText
    }

    enum StudyKeyAction: Equatable {
        case revealMeaning
        case previous
        case next
        case grade(Int)
    }

    /// Plain 1/2/3 and Q/W/E while the panel is open. Key codes only, so Option cannot turn them into å or ∑. No modifiers, and not while a text field is focused.
    static func studyKeyAction(keyCode: UInt16, modifierFlags: NSEvent.ModifierFlags, textFieldFocused: Bool, hasMarkedText: Bool) -> StudyKeyAction? {
        if textFieldFocused || hasMarkedText { return nil }
        if !modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty { return nil }
        switch Int(keyCode) {
        case kVK_ANSI_1: return .revealMeaning
        case kVK_ANSI_2: return .previous
        case kVK_ANSI_3: return .next
        case kVK_ANSI_Q: return .grade(0)
        case kVK_ANSI_W: return .grade(1)
        case kVK_ANSI_E: return .grade(2)
        default: return nil
        }
    }
}

enum PracticeAction: Equatable {
    case reveal
    case grade
    case wrong
}

struct PracticeDrill: Equatable {
    var revealed = false
    var finished = false
    var hint: String?
    var pulseReveal = false
    var pulseGrades = false

    /// Grading before the answer is showing only reveals it. Nothing here is a real review.
    mutating func apply(_ action: PracticeAction) -> Bool {
        switch action {
        case .reveal:
            revealed = true
            hint = nil
            pulseReveal = false
            pulseGrades = false
            return false
        case .grade:
            if !revealed {
                revealed = true
                hint = nil
                pulseReveal = false
                pulseGrades = false
                return false
            }
            finished = true
            return true
        case .wrong:
            if revealed {
                hint = "按彩色键"
                pulseGrades = true
                pulseReveal = false
            } else {
                hint = "按这个"
                pulseReveal = true
                pulseGrades = false
            }
            return false
        }
    }
}

enum CoachTip: String, Equatable {
    case goal
    case export
    case hotkey

    var line: String {
        switch self {
        case .goal: return "今天的目标完成了。想再背就按「继续背」。"
        case .export: return "已经背了不少。可以「导出」给 AI 出题。"
        case .hotkey: return "快捷键没注册上。到设置里按「恢复默认快捷键」。"
        }
    }
}

enum CoachTips {
    static func pick(goalDone: Bool, learned: Int, hotkeyFailed: Bool, dismissed: Set<String>) -> CoachTip? {
        if hotkeyFailed, !dismissed.contains(CoachTip.hotkey.rawValue) { return .hotkey }
        if goalDone, !dismissed.contains(CoachTip.goal.rawValue) { return .goal }
        if learned >= 20, !dismissed.contains(CoachTip.export.rawValue) { return .export }
        return nil
    }
}

enum OnboardingBanner: Equatable {
    case whatsNew
    case tip(CoachTip)

    static func current(showWhatsNew: Bool, tip: CoachTip?) -> OnboardingBanner? {
        if showWhatsNew { return .whatsNew }
        if let tip { return .tip(tip) }
        return nil
    }
}

/// Grade shortcuts apply to the current status-bar word even if the panel has never been opened.
private enum GradeHotKeyPolicy {
    static func shouldApply(hasCurrentWord: Bool) -> Bool { hasCurrentWord }

    static func label(forQuality quality: Int) -> String {
        switch quality {
        case 0: return "忘了"
        case 1: return "模糊"
        case 2: return "认识"
        default: return ""
        }
    }

    static func statusFeedback(forQuality quality: Int) -> String {
        let label = self.label(forQuality: quality)
        return label.isEmpty ? "已评分" : "已记：\(label)"
    }
}


/// Menu-bar status item: size to the current word (clamped), and when the meaning
/// hotkey is held, fill that same width with as much of the gloss as will fit.
private enum StatusItemLayout {
    static let minLength: CGFloat = 150
    static let maxLength: CGFloat = 230
    static let horizontalPadding: CGFloat = 16
    static let titlePrefix = "  "
    static let ellipsis = "…"

    static func font(size: Double) -> NSFont {
        NSFont.systemFont(ofSize: CGFloat(size), weight: .medium)
    }

    static func measure(_ text: String, font: NSFont) -> CGFloat {
        ceil((text as NSString).size(withAttributes: [.font: font]).width)
    }

    static func itemLength(forTitle title: String, font: NSFont) -> CGFloat {
        max(minLength, min(maxLength, measure(title, font: font) + horizontalPadding))
    }

    static func availableTextWidth(itemLength: CGFloat) -> CGFloat {
        max(0, itemLength - horizontalPadding)
    }

    /// Join non-empty Chinese glosses; do not pre-cut on ；/、 — truncation is width-based only.
    static func meaningSource(senses: [WordSense]) -> String {
        senses.map { $0.zh.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }.joined(separator: "；")
    }

    /// Prefix + text, with a typographic ellipsis only if the full string cannot fit in `itemLength`.
    static func fittingTitle(_ text: String, itemLength: CGFloat, font: NSFont) -> String {
        let width = availableTextWidth(itemLength: itemLength)
        let full = titlePrefix + text
        if measure(full, font: font) <= width { return full }
        var lo = 0, hi = text.count, best = 0
        while lo <= hi {
            let mid = (lo + hi) / 2
            let candidate = titlePrefix + String(text.prefix(mid)) + ellipsis
            if measure(candidate, font: font) <= width {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        if best == 0 { return titlePrefix + ellipsis }
        return titlePrefix + String(text.prefix(best)) + ellipsis
    }
}


private struct WordCardSurface: ViewModifier {
    let raised: Bool
    @Environment(\.colorScheme) private var colorScheme

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        content
            .background(raised ? WordSurface.raised : WordSurface.sunken, in: shape)
            .overlay {
                if colorScheme == .dark { shape.strokeBorder(WordSurface.hairline, lineWidth: 1) }
            }
    }
}

private extension View {
    func wordCard(raised: Bool = true) -> some View { modifier(WordCardSurface(raised: raised)) }
}

private struct WordFooterAction: View {
    let title: String
    let symbol: String
    let destructive: Bool
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.callout.weight(.medium))
                .foregroundStyle(hovered ? (destructive ? Color.red : Color.primary) : Color.secondary)
                .padding(.horizontal, 9).padding(.vertical, 5)
                .background(hovered ? Color.primary.opacity(0.06) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

private struct WordGradeAction: View {
    let title: String
    let shortcut: String
    let hoverColor: Color
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.callout.weight(.medium))
                .foregroundStyle(hovered ? hoverColor : Color.secondary)
                .padding(.horizontal, 13).padding(.vertical, 6)
                .background(hovered ? hoverColor.opacity(0.10) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(shortcut)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

struct WordSense: Codable {
    let pos: String
    let zh: String
    let en: String
}

struct WordExample: Codable {
    let en: String
    let zh: String
}

struct WordEntry: Codable, Identifiable {
    let w: String
    let uk: String
    let us: String
    let senses: [WordSense]
    let ex: [WordExample]
    let col: [String]
    let fam: [String]
    let syn: [String]
    let ant: [String]
    let tip: String
    let cefr: String
    let topic: String
    let note: String
    let id: String
}

struct CustomBook: Codable, Identifiable {
    let id: String
    let title: String
    let words: [WordEntry]
}

private struct FreemdictBook: Identifiable {
    let id: String
    let title: String
    let detail: String
    let filename: String
    let sha256: String

    var url: URL {
        let base = "https://downloads.freemdict.com/100G_Super_Big_Collection/%E8%8B%B1%E8%AF%AD/%E6%99%AE%E9%80%9A%E8%AF%8D%E5%85%B8/%5B%E8%8B%B1-%E6%B1%89%5D/"
        return URL(string: base + filename.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!)!
    }

    static let choices = [
        FreemdictBook(id: "freemdict.exam900", title: "英语考点 900", detail: "入门巩固 · 英汉释义与例句 · 约 240 KB",
            filename: "[英-汉] ◆考点900词典【匿名原创】【版本日期未注明】.mdx",
            sha256: "a75a2355d7e20108ea86fab2a2c36a41c8ca4b02bd8e281620789322770934f0"),
        FreemdictBook(id: "freemdict.kaoyan", title: "考研核心", detail: "考研高频 · 英汉释义 · 约 380 KB",
            filename: "[英-汉] ◆考研核心词典【匿名原创】【版本日期未注明】.mdx",
            sha256: "6956865db5df487b2e0d67b614915d1ac6376161703856003cc3f8842872e1e8"),
        FreemdictBook(id: "freemdict.toefl", title: "托福专题", detail: "托福备考 · 含音标与英汉释义 · 约 200 KB",
            filename: "[英-汉] 《TOEFL iBT -新托福词汇专题突破》[2145](090428).mdx",
            sha256: "38f239e480e0d52255cf0f9303b5bd74b3fc08d0b9edabab02ed94de674597c3"),
        FreemdictBook(id: "freemdict.sat", title: "SAT 基础 3500", detail: "SAT 备考 · 英汉释义与英文解释 · 约 410 KB",
            filename: "[英-汉] 《Barron's SAT 3500 巴朗SAT基础词汇》[3366](090730).mdx",
            sha256: "a90d7c019834d9c395f52e487dd67f9771d0622baa1f3ba6ec857307568fc7cd")
    ]
}

private struct PopularBook: Identifiable {
    let id: String
    let title: String
    let detail: String
    let filename: String
    let sha256: String
    var url: URL { URL(string: "https://raw.githubusercontent.com/grhliu/wordtyper-vocabularies/b5790cafcad1795873410e984c834ef1ddac20ac/vocabularies/\(filename).json")! }
    static let choices = [
        PopularBook(id: "popular.cet4", title: "大学英语四级", detail: "CET-4 · 约 3,815 词", filename: "cet4", sha256: "568b5203eb6b48bdecf8deb8d5ad3bc6546b7960c72e9eafcd877242b6b70105"),
        PopularBook(id: "popular.cet6", title: "大学英语六级", detail: "CET-6 · 约 5,371 词", filename: "cet6", sha256: "216de305c1838b7dd5d473d80e5606838abdc8d2780509893bf623d37ad60dd5"),
        PopularBook(id: "popular.ielts", title: "雅思高频词汇", detail: "IELTS · 约 4,974 词", filename: "ielts_core", sha256: "faf6705f919ae9a6cd6270bdcf6ce47bab314f8d91a74dae6b6d7bac0c76bf3c"),
        PopularBook(id: "popular.gre", title: "GRE 词汇", detail: "GRE · 约 7,485 词", filename: "gre", sha256: "2bb3065cb6f47ee3cf12c4ea87abfcdf2ff7f2e11dd184af208bbeec7e355b25"),
        PopularBook(id: "popular.gmat", title: "GMAT 学术词汇", detail: "GMAT 方向 · 约 2,996 词", filename: "gmat", sha256: "7f77a31a304cf860deb6be4e255c60e856c184627cd2d3a770ca45c4a9c79454")
    ]
}

private struct PopularBookFile: Decodable {
    struct Item: Decodable {
        let word: String
        let phonetic: String
        let translations: [String]
    }
    let words: [Item]
}

struct ReviewState: Codable {
    var interval: Int
    var due: Date
    var seen: Int
    var last: Date
    /// 0 忘了、1 模糊、2 认识，从早到晚。旧进度文件没有这个字段。
    var grades: [Int]

    enum CodingKeys: String, CodingKey {
        case interval, due, seen, last, grades
    }

    init(interval: Int, due: Date, seen: Int, last: Date, grades: [Int] = []) {
        self.interval = interval
        self.due = due
        self.seen = seen
        self.last = last
        self.grades = grades
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        interval = try container.decode(Int.self, forKey: .interval)
        due = try container.decode(Date.self, forKey: .due)
        seen = try container.decode(Int.self, forKey: .seen)
        last = try container.decode(Date.self, forKey: .last)
        grades = try container.decodeIfPresent([Int].self, forKey: .grades) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(interval, forKey: .interval)
        try container.encode(due, forKey: .due)
        try container.encode(seen, forKey: .seen)
        try container.encode(last, forKey: .last)
        try container.encode(grades, forKey: .grades)
    }

    /// 0.9.5 及更早只保存间隔。0 是忘了，1 是模糊，其余是认识。
    static func inferredGrade(interval: Int) -> Int {
        if interval <= 0 { return 0 }
        if interval == 1 { return 1 }
        return 2
    }
}

struct WordHotKey: Codable, Equatable {
    let code: UInt32
    let modifiers: UInt32
    let label: String
    /// 默认只用 Option，避开 Control+Shift。按键用键码注册，避免 Option 打出特殊字符。
    static var defaultModifiers: UInt32 { UInt32(optionKey) }
    static let next = WordHotKey(code: UInt32(kVK_ANSI_3), modifiers: UInt32(optionKey), label: "⌥ 3")
    static let previous = WordHotKey(code: UInt32(kVK_ANSI_2), modifiers: UInt32(optionKey), label: "⌥ 2")
    static let meaning = WordHotKey(code: UInt32(kVK_ANSI_1), modifiers: UInt32(optionKey), label: "⌥ 1")
    static let forgot = WordHotKey(code: UInt32(kVK_ANSI_Q), modifiers: UInt32(optionKey), label: "⌥ Q")
    static let uncertain = WordHotKey(code: UInt32(kVK_ANSI_W), modifiers: UInt32(optionKey), label: "⌥ W")
    static let known = WordHotKey(code: UInt32(kVK_ANSI_E), modifiers: UInt32(optionKey), label: "⌥ E")
    /// 0.9.8 及更早写进偏好的默认组合。只有和这些完全一致时才换成现在的 Option 默认。
    static let legacyChord = UInt32(controlKey | shiftKey)
    static let legacyNext = WordHotKey(code: UInt32(kVK_ANSI_N), modifiers: legacyChord, label: "⌃ ⇧ N")
    static let legacyPrevious = WordHotKey(code: UInt32(kVK_ANSI_P), modifiers: legacyChord, label: "⌃ ⇧ P")
    static let legacyMeaning = WordHotKey(code: UInt32(kVK_ANSI_M), modifiers: legacyChord, label: "⌃ ⇧ M")
    static let legacyForgot = WordHotKey(code: UInt32(kVK_ANSI_1), modifiers: legacyChord, label: "⌃ ⇧ 1")
    static let legacyUncertain = WordHotKey(code: UInt32(kVK_ANSI_2), modifiers: legacyChord, label: "⌃ ⇧ 2")
    static let legacyKnown = WordHotKey(code: UInt32(kVK_ANSI_3), modifiers: legacyChord, label: "⌃ ⇧ 3")
    static let keyNames: [UInt32: String] = [
        UInt32(kVK_F1): "F1", UInt32(kVK_F2): "F2", UInt32(kVK_F3): "F3", UInt32(kVK_F4): "F4",
        UInt32(kVK_F5): "F5", UInt32(kVK_F6): "F6", UInt32(kVK_F7): "F7", UInt32(kVK_F8): "F8",
        UInt32(kVK_F9): "F9", UInt32(kVK_F10): "F10", UInt32(kVK_F11): "F11", UInt32(kVK_F12): "F12",
        UInt32(kVK_F13): "F13", UInt32(kVK_F14): "F14", UInt32(kVK_F15): "F15", UInt32(kVK_F16): "F16",
        UInt32(kVK_F17): "F17", UInt32(kVK_F18): "F18", UInt32(kVK_F19): "F19", UInt32(kVK_F20): "F20",
        UInt32(kVK_PageUp): "PgUp", UInt32(kVK_PageDown): "PgDn",
        UInt32(kVK_Home): "Home", UInt32(kVK_End): "End",
        UInt32(kVK_LeftArrow): "←", UInt32(kVK_RightArrow): "→",
        UInt32(kVK_UpArrow): "↑", UInt32(kVK_DownArrow): "↓",
        UInt32(kVK_Return): "↩", UInt32(kVK_ANSI_KeypadEnter): "小键盘 Enter",
        UInt32(kVK_Tab): "Tab", UInt32(kVK_Space): "空格", UInt32(kVK_Delete): "⌫",
        UInt32(kVK_ForwardDelete): "⌦", UInt32(kVK_Escape): "Esc", UInt32(kVK_Help): "Help",
        UInt32(kVK_ANSI_Keypad0): "小键盘 0", UInt32(kVK_ANSI_Keypad1): "小键盘 1",
        UInt32(kVK_ANSI_Keypad2): "小键盘 2", UInt32(kVK_ANSI_Keypad3): "小键盘 3",
        UInt32(kVK_ANSI_Keypad4): "小键盘 4", UInt32(kVK_ANSI_Keypad5): "小键盘 5",
        UInt32(kVK_ANSI_Keypad6): "小键盘 6", UInt32(kVK_ANSI_Keypad7): "小键盘 7",
        UInt32(kVK_ANSI_Keypad8): "小键盘 8", UInt32(kVK_ANSI_Keypad9): "小键盘 9",
        UInt32(kVK_ANSI_KeypadDecimal): "小键盘 .", UInt32(kVK_ANSI_KeypadPlus): "小键盘 +",
        UInt32(kVK_ANSI_KeypadMinus): "小键盘 −", UInt32(kVK_ANSI_KeypadMultiply): "小键盘 ×",
        UInt32(kVK_ANSI_KeypadDivide): "小键盘 ÷", UInt32(kVK_ANSI_KeypadEquals): "小键盘 =",
        UInt32(kVK_ANSI_KeypadClear): "小键盘 Clear",
        UInt32(kVK_ANSI_A): "A", UInt32(kVK_ANSI_B): "B", UInt32(kVK_ANSI_C): "C", UInt32(kVK_ANSI_D): "D",
        UInt32(kVK_ANSI_E): "E", UInt32(kVK_ANSI_F): "F", UInt32(kVK_ANSI_G): "G", UInt32(kVK_ANSI_H): "H",
        UInt32(kVK_ANSI_I): "I", UInt32(kVK_ANSI_J): "J", UInt32(kVK_ANSI_K): "K", UInt32(kVK_ANSI_L): "L",
        UInt32(kVK_ANSI_M): "M", UInt32(kVK_ANSI_N): "N", UInt32(kVK_ANSI_O): "O", UInt32(kVK_ANSI_P): "P",
        UInt32(kVK_ANSI_Q): "Q", UInt32(kVK_ANSI_R): "R", UInt32(kVK_ANSI_S): "S", UInt32(kVK_ANSI_T): "T",
        UInt32(kVK_ANSI_U): "U", UInt32(kVK_ANSI_V): "V", UInt32(kVK_ANSI_W): "W", UInt32(kVK_ANSI_X): "X",
        UInt32(kVK_ANSI_Y): "Y", UInt32(kVK_ANSI_Z): "Z",
        UInt32(kVK_ANSI_0): "0", UInt32(kVK_ANSI_1): "1", UInt32(kVK_ANSI_2): "2", UInt32(kVK_ANSI_3): "3",
        UInt32(kVK_ANSI_4): "4", UInt32(kVK_ANSI_5): "5", UInt32(kVK_ANSI_6): "6", UInt32(kVK_ANSI_7): "7",
        UInt32(kVK_ANSI_8): "8", UInt32(kVK_ANSI_9): "9",
        UInt32(kVK_ANSI_Equal): "=", UInt32(kVK_ANSI_Minus): "-", UInt32(kVK_ANSI_RightBracket): "]",
        UInt32(kVK_ANSI_LeftBracket): "[", UInt32(kVK_ANSI_Quote): "'", UInt32(kVK_ANSI_Semicolon): ";",
        UInt32(kVK_ANSI_Backslash): "\\", UInt32(kVK_ANSI_Comma): ",", UInt32(kVK_ANSI_Slash): "/",
        UInt32(kVK_ANSI_Period): ".", UInt32(kVK_ANSI_Grave): "`"
    ]
    static let allDefaults: [WordHotKey] = [next, previous, meaning, forgot, uncertain, known]
    fileprivate static let storageKeys = ["nextShortcut", "previousShortcut", "meaningShortcut", "forgotShortcut", "uncertainShortcut", "knownShortcut"]

    var keyText: String? { Self.keyNames[code] }

    /// Words first, symbols in parentheses: Option + Q（⌥Q）.
    var displayLabel: String {
        guard let key = keyText else {
            return label.unicodeScalars.contains(where: { (0xE000...0xF8FF).contains($0.value) })
                ? "未识别按键，请重新录制" : label
        }
        var words: [String] = []
        var symbols = ""
        if modifiers & UInt32(controlKey) != 0 { words.append("Control"); symbols += "⌃" }
        if modifiers & UInt32(optionKey) != 0 { words.append("Option"); symbols += "⌥" }
        if modifiers & UInt32(shiftKey) != 0 { words.append("Shift"); symbols += "⇧" }
        if modifiers & UInt32(cmdKey) != 0 { words.append("Command"); symbols += "⌘" }
        words.append(key)
        let spoken = words.joined(separator: " + ")
        guard !symbols.isEmpty else { return spoken }
        return "\(spoken)（\(symbols)\(key)）"
    }

    func matches(_ other: WordHotKey) -> Bool {
        code == other.code && modifiers == other.modifiers
    }
}

/// 首次打开时的预设。已经写进系统偏好的值保持不变。
private enum LearnerDefaults {
    static let bookID = "core"
    static let dailyGoal = 15
    static let autoMinutes = 30
    static let statusFontSize = 14.0
    static let panelWordFontSize = 14.0

    static func resolvedDailyGoal(_ defaults: UserDefaults) -> Int {
        let raw = defaults.integer(forKey: "dailyGoal")
        return max(1, raw == 0 ? dailyGoal : raw)
    }

    static func resolvedAutoMinutes(_ defaults: UserDefaults) -> Int {
        guard defaults.object(forKey: "autoMinutes") != nil else { return autoMinutes }
        return max(0, defaults.integer(forKey: "autoMinutes"))
    }

    static func resolvedStatusFontSize(_ defaults: UserDefaults) -> Double {
        let saved = defaults.object(forKey: "statusFontSize") as? Double ?? statusFontSize
        return (9...18).contains(saved) ? saved : statusFontSize
    }

    static func resolvedPanelWordFontSize(_ defaults: UserDefaults) -> Double {
        let migrated = defaults.bool(forKey: "compactPanelWordV2Migrated")
        let saved = defaults.object(forKey: "panelWordFontSize") as? Double ?? 25
        let compacted = [21.0, 25.0].contains(saved) && !migrated ? panelWordFontSize : saved
        return (12...30).contains(compacted) ? compacted : panelWordFontSize
    }

    static func resolvedAppearance(_ defaults: UserDefaults) -> String {
        let saved = defaults.string(forKey: "appearanceMode") ?? "system"
        return ["system", "light", "dark"].contains(saved) ? saved : "system"
    }

    /// Unset keys and the old Control+Shift defaults become the Option layout. Anything the user chose is left alone, and the result is saved.
    static func migratedShortcut(_ defaults: UserDefaults, key: String, legacy: WordHotKey, updated: WordHotKey) -> WordHotKey {
        let resolved: WordHotKey
        if let data = defaults.data(forKey: key), let saved = try? JSONDecoder().decode(WordHotKey.self, from: data) {
            resolved = saved.matches(legacy) ? updated : saved
        } else {
            resolved = updated
        }
        if let data = defaults.data(forKey: key),
           let saved = try? JSONDecoder().decode(WordHotKey.self, from: data),
           saved.matches(resolved), saved.label == resolved.label {
            return resolved
        }
        defaults.set(try? JSONEncoder().encode(resolved), forKey: key)
        return resolved
    }
}

private enum ReleaseNotes {
    struct Release: Equatable {
        var version: String
        var lines: [String]
    }

    static func parse(_ markdown: String) -> [Release] {
        var releases: [Release] = []
        var version: String?
        var lines: [String] = []
        func flush() {
            if let version, !lines.isEmpty {
                releases.append(Release(version: version, lines: lines))
            }
            version = nil
            lines = []
        }
        for raw in markdown.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("## ") {
                flush()
                version = String(line.dropFirst(3)).trimmingCharacters(in: .whitespaces)
            } else if line.hasPrefix("- ") {
                lines.append(String(line.dropFirst(2)))
            }
        }
        flush()
        return releases
    }

    static func bundled() -> [Release] {
        guard let url = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parse(text)
    }

    static func shouldPrompt(current: String, seen: String?, releases: [Release]) -> Bool {
        guard !current.isEmpty, seen != current else { return false }
        return releases.contains { $0.version == current }
    }
}

private enum BookOrderMode: String, Codable, Hashable {
    case source
    case shuffle

    var title: String {
        switch self {
        case .source: return "按词书顺序"
        case .shuffle: return "打乱顺序"
        }
    }
}

/// 出新词的顺序。打乱只用词书 id 和单词 id，所以每次 rebuildQueue、以及学会一个词，都不会把后面的新词重新洗牌。
private enum NewWordOrder {
    /// 至少这么多词，并且相邻词头有这么大比例已经按 A→Z 排，才把默认出词改成打乱。
    static let alphabeticalMinimumCount = 8
    static let alphabeticalPairFraction = 0.9

    static func isEffectivelyAlphabetical(_ words: [WordEntry]) -> Bool {
        guard words.count >= alphabeticalMinimumCount else { return false }
        let heads = words.map { $0.w.lowercased() }
        var ascending = 0
        for index in 1..<heads.count where heads[index - 1] <= heads[index] {
            ascending += 1
        }
        return Double(ascending) / Double(heads.count - 1) >= alphabeticalPairFraction
    }

    static func defaultMode(for words: [WordEntry]) -> BookOrderMode {
        isEffectivelyAlphabetical(words) ? .shuffle : .source
    }

    /// `words` 必须已经是词书原顺序。按词书顺序时原样返回；打乱时用稳定散列。
    static func sequence(_ words: [WordEntry], bookID: String, mode: BookOrderMode) -> [WordEntry] {
        switch mode {
        case .source: return words
        case .shuffle: return ordered(words, bookID: bookID)
        }
    }

    struct SortKey: Comparable {
        var slice: UInt64
        var level: Int
        var hash: UInt64
        var id: String

        static func < (lhs: SortKey, rhs: SortKey) -> Bool {
            if lhs.slice != rhs.slice { return lhs.slice < rhs.slice }
            if lhs.level != rhs.level { return lhs.level < rhs.level }
            if lhs.hash != rhs.hash { return lhs.hash < rhs.hash }
            return lhs.id < rhs.id
        }
    }

    static func cefrRank(_ cefr: String) -> Int {
        switch cefr.uppercased() {
        case "A1": return 0
        case "A2": return 1
        case "B1": return 2
        case "B2": return 3
        case "C1": return 4
        case "C2": return 5
        default: return 6
        }
    }

    static func stableHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 1_099_511_628_211
        }
        return hash
    }

    static func sortKey(bookID: String, word: WordEntry) -> SortKey {
        let hash = stableHash(bookID + "\u{1f}" + word.id)
        return SortKey(slice: hash % 256, level: cefrRank(word.cefr), hash: hash, id: word.id)
    }

    static func ordered(_ words: [WordEntry], bookID: String) -> [WordEntry] {
        words.sorted { sortKey(bookID: bookID, word: $0) < sortKey(bookID: bookID, word: $1) }
    }
}

/// 一份可以直接粘贴给 ChatGPT / Claude 的学习记录。说明写给模型，界面文字仍是中文。
private enum LearningExport {
    struct Sense: Encodable {
        var pos: String
        var zh: String
        var en: String
    }

    struct Example: Encodable {
        var en: String
        var zh: String
    }

    struct Item: Encodable {
        var word: String
        var phoneticUK: String
        var phoneticUS: String
        var cefr: String
        var topic: String
        var senses: [Sense]
        var examples: [Example]
        var collocations: [String]
        var synonyms: [String]
        var tip: String
        var grades: [String]
        var gradesInferred: Bool
        var seen: Int
        var lastReviewed: Date?
        var priority: Int
    }

    struct Stats: Encodable {
        var bookCount: Int
        var learned: Int
        var known: Int
        var fuzzy: Int
        var forgot: Int
        var learnedToday: Int
        var dailyGoal: Int
        var reviewedToday: Int
        var dueNow: Int
        var scheduledLater: Int
        var streakDays: Int
    }

    struct Document: Encodable {
        var book: String
        var bookID: String
        var generatedAt: Date
        var levelRange: String
        var stats: Stats
        var recent: [Item]
        var weak: [Item]
        var dueNow: [Item]
        var upcoming: [Item]
        var recentOmitted: Int
        var weakOmitted: Int
        var dueOmitted: Int
    }

    static let recentLimit = 60
    static let weakLimit = 40
    static let dueLimit = 20
    static let upcomingLimit = 20
    static let recentDays = 14

    static func filename(on date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return "esai单词-学习记录-\(formatter.string(from: date)).md"
    }

    static func streak(reviewDates: [Date], now: Date, calendar: Calendar = .current) -> Int {
        let days = Set(reviewDates.map { calendar.startOfDay(for: $0) })
        guard !days.isEmpty else { return 0 }
        var day = calendar.startOfDay(for: now)
        if !days.contains(day) {
            guard let yesterday = calendar.date(byAdding: .day, value: -1, to: day), days.contains(yesterday) else { return 0 }
            day = yesterday
        }
        var count = 0
        while days.contains(day) {
            count += 1
            guard let previous = calendar.date(byAdding: .day, value: -1, to: day) else { break }
            day = previous
        }
        return count
    }

    static func gradeLabel(_ quality: Int) -> String {
        switch quality {
        case 0: return "忘了"
        case 1: return "模糊"
        case 2: return "认识"
        default: return "未知"
        }
    }

    static func latestGrade(grades: [Int], interval: Int) -> Int {
        grades.last ?? ReviewState.inferredGrade(interval: interval)
    }

    static func isWeak(grades: [Int], interval: Int) -> Bool {
        let effective = grades.isEmpty ? [ReviewState.inferredGrade(interval: interval)] : grades
        if effective.last != 2 { return true }
        return effective.filter { $0 == 0 }.count >= 2
    }

    static func priority(grades: [Int], interval: Int, seen: Int) -> Int {
        let effective = grades.isEmpty ? [ReviewState.inferredGrade(interval: interval)] : grades
        let forgot = effective.filter { $0 == 0 }.count
        let fuzzy = effective.filter { $0 == 1 }.count
        let last = effective.last ?? 2
        var score = forgot * 5 + fuzzy * 2 + min(seen, 6)
        if last == 0 { score += 4 }
        else if last == 1 { score += 2 }
        return score
    }

    static func markdown(_ document: Document) -> String {
        var lines = instruction()
        lines.append("## 学习摘要")
        lines.append("")
        lines.append("- 导出时间：\(displayTime(document.generatedAt))")
        lines.append("- 当前词书：\(document.book)（\(document.bookID)）")
        lines.append("- 词书词数：\(document.stats.bookCount)")
        lines.append("- 级别范围：\(document.levelRange)")
        lines.append("- 已学：\(document.stats.learned)（认识 \(document.stats.known) · 模糊 \(document.stats.fuzzy) · 忘了 \(document.stats.forgot)）")
        lines.append("- 今日新学：\(document.stats.learnedToday) / \(document.stats.dailyGoal)")
        lines.append("- 今日评分过的词：\(document.stats.reviewedToday)")
        lines.append("- 现在到期：\(document.stats.dueNow)")
        lines.append("- 已学但还没到复习时间：\(document.stats.scheduledLater)")
        lines.append("- 连续学习：\(document.stats.streakDays) 天")
        lines.append("")
        lines.append(contentsOf: section("最近在学（近 \(recentDays) 天）", items: document.recent,
            empty: "这 \(recentDays) 天还没有评分记录。",
            truncated: document.recentOmitted > 0 ? "还有 \(document.recentOmitted) 个近期词没列在这里，摘要里的数字仍然是全部。" : nil))
        lines.append(contentsOf: section("薄弱词", items: document.weak,
            empty: "目前没有明显的薄弱词。认识得很稳的词不会出现在这里。",
            truncated: document.weakOmitted > 0 ? "还有 \(document.weakOmitted) 个薄弱词没列在这里，优先列出更容易忘的。" : nil))
        lines.append(contentsOf: section("现在到期", items: document.dueNow,
            empty: "现在没有到期该复习的词。",
            truncated: document.dueOmitted > 0 ? "还有 \(document.dueOmitted) 个到期词没列在这里，摘要里的数字是全部。" : nil))
        lines.append(contentsOf: section("接下来的新词（还没评过分）", items: document.upcoming,
            empty: "这本词书里还没学的新词已经没有了。",
            truncated: nil))
        lines.append("## 机器可读数据")
        lines.append("")
        lines.append("下面的 JSON 和上面是同一份记录。`grades` 用「忘了 / 模糊 / 认识」按时间从早到晚排列；`gradesInferred` 为 true 时，更早的逐次评分没有记录。`priority` 越大越该先复习。`lastReviewed` 为 null 表示还没评过。")
        lines.append("")
        lines.append("```json")
        lines.append(json(document))
        lines.append("```")
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func instruction() -> [String] {
        [
            "# esai单词 · 学习记录",
            "",
            "> 把这一整份文件发给 AI 即可，不必再解释背景。你是学习者本人；下面第一段是写给模型的。",
            "",
            "## 给 AI 的说明",
            "",
            "你是一位耐心的英语私教。学习者的母语是中文。下面是从 macOS 菜单栏背词应用「esai单词」导出的真实学习记录，不是示例词表。",
            "",
            "### 数据含义",
            "- **学习摘要**：当前词书、已学数量、今天的新词和评分、现在到期的词、连续学习天数，以及这本词书的级别范围。请把练习难度放在这个范围里，不要突然换成更难的词。",
            "- **最近在学**：近 \(recentDays) 天里学过或复习过的词，带音标、中文释义和例句。评分从早到晚：`忘了` 表示当时没记住，`模糊` 表示见过但不稳，`认识` 表示当时记得。最后一次代表目前的掌握。若写着「按复习间隔推断」，说明更早的逐次评分没有留下，只能确定最近这一次。",
            "- **薄弱词**：经常忘了或仍然模糊的词，按该先复习的程度排列，可能和「最近在学」重叠。抽查和间隔复习都先照顾这里。",
            "- **现在到期**：今天就该复习的词。**接下来的新词**还没有评分；用户没指定范围时，以最近在学和薄弱词为主，新词只作补充。",
            "",
            "解释用简体中文，例句和题目用英文。每次只练一小轮，不要把整份词表一次倒出来。答错时先给提示，再给答案、一句中文讲解和一个英文例句。",
            "",
            "### 练习菜单",
            "如果用户没有指定玩法，先用三句话总结进度和最该补的薄弱点，然后请他从下面选一项。也可以直接建议最合适的一项，并马上开始一小轮。",
            "",
            "1. **抽查测验**：先给英文让他回忆中文，再给中文让他回忆英文和拼写。优先薄弱词。答错再讲。",
            "2. **阅读理解**：用最近在学的词写一篇约 160–220 词的短文，难度贴合摘要里的级别，文后 4 道理解题。答案和简短解析单独放在文末。",
            "3. **完形填空**：用最近在学的词做 8 道选词填空或完形，挖空的是这些目标词。文末给答案。",
            "4. **造句批改**：每次给 5 个词（至少 2 个来自薄弱词），请学习者各写一个英文句子。然后逐句纠正语法、搭配和是否自然，给出修改后的句子和一句中文说明。",
            "5. **间隔复习**：按遗忘风险排今天的复习顺序，薄弱词和现在到期的词在前。每个词用「提示 → 等他回忆 → 再揭晓」三步，不要一开始就显示释义。",
            "6. **搭配与同义**：挑薄弱词和最近的词，练搭配、同义替换和易混词。每组给中文说明和两个英文例句。",
            "7. **中文讲解**：针对他指出的词，用中文讲词义差别、常见搭配和用法陷阱，并配英文例句。",
            "",
            "开始前先看摘要里的级别。认识得很稳的词少考，忘了和模糊的词多考。如果「最近在学」和「薄弱词」都是空的，就用「接下来的新词」开始。",
            ""
        ]
    }

    private static func section(_ title: String, items: [Item], empty: String, truncated: String?) -> [String] {
        var lines = ["## \(title)", ""]
        if items.isEmpty {
            lines.append(empty)
            lines.append("")
            return lines
        }
        if let truncated {
            lines.append(truncated)
            lines.append("")
        }
        for item in items {
            lines.append(contentsOf: render(item))
        }
        return lines
    }

    private static func render(_ item: Item) -> [String] {
        var lines = ["### \(oneLine(item.word))", ""]
        let uk = item.phoneticUK.isEmpty ? "—" : oneLine(item.phoneticUK)
        let us = item.phoneticUS.isEmpty ? "—" : oneLine(item.phoneticUS)
        lines.append("- 音标：英 \(uk) · 美 \(us)")
        var meta: [String] = []
        if !item.cefr.isEmpty { meta.append("级别 \(item.cefr)") }
        if !item.topic.isEmpty { meta.append("话题 \(topicName(item.topic))") }
        if !meta.isEmpty { lines.append("- \(meta.joined(separator: " · "))") }
        if item.senses.isEmpty {
            lines.append("- 释义：词书没有留下释义")
        } else {
            for sense in item.senses {
                let pos = sense.pos.isEmpty ? "释义" : oneLine(sense.pos)
                lines.append("- \(pos)：\(oneLine(sense.zh))")
                if !sense.en.isEmpty { lines.append("  - 英文：\(oneLine(sense.en))") }
            }
        }
        for example in item.examples {
            let zh = example.zh.isEmpty ? "" : " \(oneLine(example.zh))"
            lines.append("- 例句：\(oneLine(example.en))\(zh)")
        }
        if !item.collocations.isEmpty {
            lines.append("- 搭配：\(item.collocations.map(oneLine).joined(separator: "；"))")
        }
        if !item.synonyms.isEmpty {
            lines.append("- 近义词：\(item.synonyms.map(oneLine).joined(separator: "、"))")
        }
        if !item.tip.isEmpty { lines.append("- 用法提示：\(oneLine(item.tip))") }
        lines.append("- \(gradeLine(item))")
        lines.append("")
        return lines
    }

    private static func gradeLine(_ item: Item) -> String {
        guard item.seen > 0 || !item.grades.isEmpty else { return "评分：还没有" }
        let sequence = item.grades.isEmpty ? "未知" : item.grades.joined(separator: " → ")
        var line = "评分：\(sequence)（见过 \(item.seen) 次"
        if let last = item.lastReviewed { line += "，最近 \(displayTime(last))" }
        line += "）"
        if item.gradesInferred { line += "。更早的逐次评分没有记录，这一次按复习间隔推断" }
        return line
    }

    private static func topicName(_ topic: String) -> String {
        let names = [
            "daily": "日常生活", "travel": "出行", "city": "城市", "education": "教育",
            "work": "工作", "health": "健康", "science": "科学", "technology": "科技",
            "society": "社会", "government": "政府与公共事务", "economy": "经济",
            "environment": "环境", "history": "历史", "thinking": "思维", "emotion": "情感",
            "freemdict": "下载词书", "popular": "考试词书", "custom": "自定义"
        ]
        return names[topic] ?? topic
    }

    private static func displayTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date)
    }

    private static func oneLine(_ text: String) -> String {
        text.replacingOccurrences(of: "```", with: "'''")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private static func json(_ document: Document) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        guard let data = try? encoder.encode(document), let text = String(data: data, encoding: .utf8) else { return "{}" }
        return text.replacingOccurrences(of: "```", with: "'''").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func levelRange(of words: [WordEntry]) -> String {
        let order = ["A1", "A2", "B1", "B2", "C1", "C2"]
        let present = order.filter { level in words.contains { $0.cefr.uppercased() == level } }
        if present.isEmpty { return "未标注" }
        if present.count == 1 { return present[0] }
        let indexes = present.compactMap { order.firstIndex(of: $0) }
        if let first = indexes.first, let last = indexes.last, indexes == Array(first...last) {
            return "\(present[0])–\(present[present.count - 1])"
        }
        return present.joined(separator: "、")
    }

    static func item(word: WordEntry, review: ReviewState?) -> Item {
        let gradesInferred = review != nil && (review?.grades.isEmpty ?? true)
        let codes: [Int]
        if let review {
            codes = review.grades.isEmpty ? [ReviewState.inferredGrade(interval: review.interval)] : review.grades
        } else {
            codes = []
        }
        return Item(
            word: word.w,
            phoneticUK: word.uk,
            phoneticUS: word.us,
            cefr: word.cefr,
            topic: word.topic,
            senses: word.senses.prefix(4).map { Sense(pos: $0.pos, zh: $0.zh, en: $0.en) },
            examples: word.ex.prefix(2).map { Example(en: $0.en, zh: $0.zh) },
            collocations: Array(word.col.prefix(3)),
            synonyms: Array(word.syn.prefix(4)),
            tip: word.tip,
            grades: codes.map(gradeLabel),
            gradesInferred: gradesInferred,
            seen: review?.seen ?? 0,
            lastReviewed: review?.last,
            priority: review.map { priority(grades: $0.grades, interval: $0.interval, seen: $0.seen) } ?? 0
        )
    }
}

@MainActor final class WordModel: ObservableObject {
    let updates = UpdateService(enabled: !CommandLine.arguments.contains("--preview"))
    @Published private(set) var selectedBookID: String
    @Published private(set) var selectedDictionaryID: String
    @Published private(set) var queue: [WordEntry] = []
    @Published private(set) var queueIndex = 0
    @Published private(set) var learnedToday = 0
    @Published var revealed = false
    @Published var collinsHTML = ""
    @Published var definitionText = ""
    @Published var collinsMessage = ""
    @Published var collinsExpanded = true
    @Published var speechMessage = ""
    @Published var hotKeyMessage = ""
    @Published var onboardingStep = 1
    @Published var onboardingVisible = false
    @Published var drill = PracticeDrill()
    var forceReveal = false
    var onPresentOnboarding: (() -> Void)?
    var onDismissOnboarding: (() -> Void)?
    private var dismissedCoachTips: Set<String> = []
    @Published var nextShortcut: WordHotKey
    @Published var previousShortcut: WordHotKey
    @Published var meaningShortcut: WordHotKey
    @Published var forgotShortcut: WordHotKey
    @Published var uncertainShortcut: WordHotKey
    @Published var knownShortcut: WordHotKey
    @Published var page = "study"
    @Published var importMessage = ""
    @Published var exportMessage = ""
    @Published private(set) var bookOrderModes: [String: String] = [:]
    @Published var downloadBookID: String?
    @Published var downloadMessage = ""
    @Published var downloadDictionaryID: String?
    @Published var dictionaryDownloadMessage = ""
    @Published var searchQuery = ""
    @Published private(set) var searchMatches: [String] = []
    @Published private(set) var searchWord = ""
    @Published var searchFocusToken = 0
    @Published var dailyGoal: Int {
        didSet { defaults.set(dailyGoal, forKey: "dailyGoal"); rebuildQueue() }
    }
    @Published var autoMinutes: Int {
        didSet { defaults.set(autoMinutes, forKey: "autoMinutes"); onTimerChange?() }
    }
    @Published var recallFirst: Bool {
        didSet { defaults.set(recallFirst, forKey: "recallFirst") }
    }
    @Published var appearanceMode: String {
        didSet {
            guard appearanceMode != oldValue else { return }
            if persistAppearance { defaults.set(appearanceMode, forKey: "appearanceMode") }
            onAppearanceChange?()
        }
    }
    var persistAppearance = true
    @Published var glassBackground: Bool {
        didSet { defaults.set(glassBackground, forKey: "glassBackground") }
    }
    @Published var statusFontSize: Double {
        didSet {
            defaults.set(statusFontSize, forKey: "statusFontSize")
            onStatusFontChange?()
        }
    }
    @Published var panelWordFontSize: Double {
        didSet { defaults.set(panelWordFontSize, forKey: "panelWordFontSize") }
    }
    @Published private(set) var accentHex: String {
        didSet { defaults.set(accentHex, forKey: "accentHex") }
    }
    var onWordChange: (() -> Void)?
    var onTimerChange: (() -> Void)?
    var onAppearanceChange: (() -> Void)?
    var onHotKeyChange: (() -> Bool)?
    var onStatusFontChange: (() -> Void)?

    private let atlas: [WordEntry]
    private lazy var builtInWords: [String: [WordEntry]] = [
        "core": atlas.filter { ["B1", "B2", "C1"].contains($0.cefr) },
        "reading": atlas.filter { ["B2", "C1", "C2"].contains($0.cefr) &&
            ["science", "technology", "society", "government", "economy", "environment", "history"].contains($0.topic) },
        "listening": atlas.filter { ["A2", "B1", "B2"].contains($0.cefr) &&
            ["daily", "travel", "city", "education", "work", "health"].contains($0.topic) },
        "speaking": atlas.filter { ["B1", "B2", "C1"].contains($0.cefr) &&
            ["education", "environment", "health", "society", "technology", "thinking", "emotion"].contains($0.topic) }
    ]
    private var reviews: [String: ReviewState]
    private var customBooks: [CustomBook]
    /// How many new words this book may introduce today. Raised by 「继续背」. Not written to the review file.
    private var committedNewWords: [String: (day: Date, target: Int)] = [:]
    private var pendingAccentHex: String?
    private var accentCommitTask: Task<Void, Never>?
    private let speech = NSSpeechSynthesizer()
    private let storage: URL
    private let defaults: UserDefaults
    let appVersion: String
    fileprivate let releaseNotes: [ReleaseNotes.Release]
    @Published var showWhatsNew: Bool
    var onGrade: ((Int) -> Void)?

    static var defaultStorage: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("esai-wordbar", isDirectory: true)
    }

    convenience init() {
        self.init(storage: WordModel.defaultStorage)
    }

    init(storage: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storage = storage
        let notes = ReleaseNotes.bundled()
        releaseNotes = notes
        appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        showWhatsNew = ReleaseNotes.shouldPrompt(current: appVersion, seen: defaults.string(forKey: "seenChangelogVersion"), releases: notes)
        atlas = Bundle.main.url(forResource: "word-atlas", withExtension: "json")
            .flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([WordEntry].self, from: $0) } ?? []
        selectedBookID = defaults.string(forKey: "selectedBookID") ?? LearnerDefaults.bookID
        selectedDictionaryID = defaults.string(forKey: "selectedDictionaryID") ?? "collins"
        dailyGoal = LearnerDefaults.resolvedDailyGoal(defaults)
        autoMinutes = LearnerDefaults.resolvedAutoMinutes(defaults)
        recallFirst = defaults.object(forKey: "recallFirst") as? Bool ?? true
        if let savedTips = defaults.stringArray(forKey: "dismissedCoachTips") {
            dismissedCoachTips = Set(savedTips)
        }
        appearanceMode = LearnerDefaults.resolvedAppearance(defaults)
        glassBackground = defaults.object(forKey: "glassBackground") as? Bool ?? true
        statusFontSize = LearnerDefaults.resolvedStatusFontSize(defaults)
        panelWordFontSize = LearnerDefaults.resolvedPanelWordFontSize(defaults)
        accentHex = AccentRGB(hex: defaults.string(forKey: "accentHex") ?? "")?.hex ?? "#0A8552"
        nextShortcut = LearnerDefaults.migratedShortcut(defaults, key: "nextShortcut", legacy: .legacyNext, updated: .next)
        previousShortcut = LearnerDefaults.migratedShortcut(defaults, key: "previousShortcut", legacy: .legacyPrevious, updated: .previous)
        meaningShortcut = LearnerDefaults.migratedShortcut(defaults, key: "meaningShortcut", legacy: .legacyMeaning, updated: .meaning)
        forgotShortcut = LearnerDefaults.migratedShortcut(defaults, key: "forgotShortcut", legacy: .legacyForgot, updated: .forgot)
        uncertainShortcut = LearnerDefaults.migratedShortcut(defaults, key: "uncertainShortcut", legacy: .legacyUncertain, updated: .uncertain)
        knownShortcut = LearnerDefaults.migratedShortcut(defaults, key: "knownShortcut", legacy: .legacyKnown, updated: .known)
        reviews = (try? Data(contentsOf: storage.appendingPathComponent("reviews.json")))
            .flatMap { try? JSONDecoder().decode([String: ReviewState].self, from: $0) } ?? [:]
        customBooks = (try? Data(contentsOf: storage.appendingPathComponent("custom-books.json")))
            .flatMap { try? JSONDecoder().decode([CustomBook].self, from: $0) } ?? []
        if let stored = defaults.dictionary(forKey: "bookOrderModes") {
            bookOrderModes = stored.compactMapValues { $0 as? String }
        }
        let personalCollins = storage.appendingPathComponent("dictionaries/collins.sqlite")
        if storage == WordModel.defaultStorage,
           !FileManager.default.fileExists(atPath: personalCollins.path),
           let bundledCollins = Bundle.main.url(forResource: "collins", withExtension: "sqlite") {
            try? FileManager.default.createDirectory(at: personalCollins.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: bundledCollins, to: personalCollins)
        }
        if !["book", "collins", "ecdict.zh", "ecdict.en"].contains(selectedDictionaryID)
            || (selectedDictionaryID == "collins" && !FileManager.default.fileExists(atPath: personalCollins.path))
            || (selectedDictionaryID.hasPrefix("ecdict.") && !FileManager.default.fileExists(atPath: storage.appendingPathComponent("dictionaries/ecdict.sqlite").path)) {
            selectedDictionaryID = "book"
        }
        defaults.set(panelWordFontSize, forKey: "panelWordFontSize")
        defaults.set(true, forKey: "compactPanelWordMigrated")
        defaults.set(true, forKey: "compactPanelWordV2Migrated")
        rebuildQueue()
    }

    var books: [(id: String, title: String, detail: String, count: Int)] {
        [
            ("core", "雅思核心", "B1–C1 · 日常与学术高频", builtInWords["core"]!.count),
            ("reading", "阅读学术", "科学、社会、经济与环境", builtInWords["reading"]!.count),
            ("listening", "听力场景", "生活、校园、工作与出行", builtInWords["listening"]!.count),
            ("speaking", "口语写作", "话题表达与观点论述", builtInWords["speaking"]!.count)
        ] + customBooks.map { ($0.id, $0.title,
            $0.id.hasPrefix("freemdict.") ? "FreeMdict 下载" : $0.id.hasPrefix("popular.") ? "热门考试词书" : "自定义词书", $0.words.count) }
    }

    func downloaded(_ id: String) -> Bool { customBooks.contains { $0.id == id } }

    fileprivate func downloadBook(_ choice: FreemdictBook) {
        guard downloadBookID == nil else { return }
        downloadBookID = choice.id
        downloadMessage = "正在下载 \(choice.title)…"
        Task {
            do {
                let book = try await Task.detached(priority: .userInitiated) { () throws -> CustomBook in
                    var request = URLRequest(url: choice.url)
                    request.setValue("Mozilla/5.0 esai-wordbar/0.7", forHTTPHeaderField: "User-Agent")
                    let (source, response) = try await URLSession.shared.download(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw NSError(domain: "esai-wordbar", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "下载站没有返回词书文件，请稍后再试。"])
                    }
                    let digest = SHA256.hash(data: try Data(contentsOf: source))
                        .map { String(format: "%02x", $0) }.joined()
                    guard digest == choice.sha256 else {
                        throw NSError(domain: "esai-wordbar", code: 2,
                            userInfo: [NSLocalizedDescriptionKey: "下载文件与已验证版本不同，暂未导入。"])
                    }
                    let destination = FileManager.default.temporaryDirectory
                        .appendingPathComponent("esai-words-\(UUID().uuidString).jsonl")
                    defer { try? FileManager.default.removeItem(at: destination) }
                    let process = Process()
                    process.executableURL = Bundle.main.executableURL?.deletingLastPathComponent()
                        .appendingPathComponent("esai-mdx-importer")
                    process.arguments = [source.path, destination.path]
                    process.standardError = Pipe()
                    try process.run()
                    process.waitUntilExit()
                    guard process.terminationStatus == 0 else {
                        throw NSError(domain: "esai-wordbar", code: 3,
                            userInfo: [NSLocalizedDescriptionKey: "词书解析失败，请稍后重试。"])
                    }
                    let content = try String(contentsOf: destination, encoding: .utf8)
                    let words = content.split(separator: "\n").compactMap { line -> WordEntry? in
                        guard let pair = try? JSONDecoder().decode([String].self, from: Data(line.utf8)),
                              pair.count == 2 else { return nil }
                        let headword = pair[0].trimmingCharacters(in: .whitespacesAndNewlines)
                            .replacingOccurrences(of: #"\s+\d+$"#, with: "", options: .regularExpression)
                        guard !headword.isEmpty, headword.count < 45,
                              headword.unicodeScalars.allSatisfy({ CharacterSet.letters.union(.whitespaces).contains($0) || $0 == "-" || $0 == "'" }) else { return nil }
                        let plain = pair[1]
                            .replacingOccurrences(of: #"(?i)<br\s*/?>|</p>"#, with: "\n", options: .regularExpression)
                            .replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
                            .replacingOccurrences(of: #"^`\d+`[^`]*`\d+`"#, with: "", options: .regularExpression)
                            .replacingOccurrences(of: "&quot;", with: "\"")
                            .replacingOccurrences(of: "&amp;", with: "&")
                            .replacingOccurrences(of: "&nbsp;", with: " ")
                        let lines = plain.components(separatedBy: .newlines)
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        guard let meaningIndex = lines.firstIndex(where: {
                            $0.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) }
                        }) else { return nil }
                        var meaning = lines[meaningIndex]
                        let english = choice.id == "freemdict.sat"
                            ? lines[meaningIndex].range(of: #"(?<=[\p{Han}，。；、])\s+[A-Za-z]{2,}"#,
                                options: .regularExpression).map {
                                    String(lines[meaningIndex][$0.lowerBound...].split(separator: ".", maxSplits: 1)[0])
                                        .trimmingCharacters(in: .whitespacesAndNewlines)
                                } ?? "" : ""
                        meaning = meaning.components(separatedBy: "【")[0]
                            .replacingOccurrences(of: #"(?<=[\p{Han}，。；、])\s+[A-Za-z]{2,}.*$"#,
                                with: "", options: .regularExpression)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !meaning.isEmpty else { return nil }
                        let phonetic = lines.first(where: { $0.hasPrefix("[") && $0.contains("]") }) ?? ""
                        let examples: [WordExample]
                        if choice.id == "freemdict.exam900", lines.count > meaningIndex + 2,
                           !lines[meaningIndex + 1].unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }),
                           lines[meaningIndex + 2].unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) {
                            examples = [WordExample(en: lines[meaningIndex + 1], zh: lines[meaningIndex + 2])]
                        } else { examples = [] }
                        return WordEntry(w: headword, uk: phonetic, us: phonetic,
                            senses: [WordSense(pos: "", zh: String(meaning.prefix(100)), en: english)],
                            ex: examples, col: [], fam: [], syn: [], ant: [], tip: "", cefr: "",
                            topic: "freemdict", note: "", id: "\(choice.id).\(headword.lowercased())")
                    }
                    var seenHeadwords = Set<String>()
                    var unique: [WordEntry] = []
                    for word in words where seenHeadwords.insert(word.w.lowercased()).inserted {
                        unique.append(word)
                    }
                    guard unique.count >= 100 else {
                        throw NSError(domain: "esai-wordbar", code: 4,
                            userInfo: [NSLocalizedDescriptionKey: "词书内容不足，暂未导入。"])
                    }
                    return CustomBook(id: choice.id, title: choice.title, words: unique)
                }.value
                customBooks.removeAll { $0.id == choice.id }
                customBooks.append(book)
                persist(customBooks, to: "custom-books.json")
                downloadMessage = "已导入 \(book.words.count) 个单词，开始学习。"
                selectBook(book.id)
                page = "study"
            } catch {
                downloadMessage = "下载失败：\(error.localizedDescription)"
            }
            downloadBookID = nil
        }
    }

    fileprivate func downloadBook(_ choice: PopularBook) {
        guard downloadBookID == nil else { return }
        downloadBookID = choice.id
        downloadMessage = "正在下载 \(choice.title)…"
        Task {
            do {
                let book = try await Task.detached(priority: .userInitiated) { () throws -> CustomBook in
                    let (source, response) = try await URLSession.shared.download(from: choice.url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw NSError(domain: "esai-wordbar", code: 1, userInfo: [NSLocalizedDescriptionKey: "词书下载失败，请稍后重试。"])
                    }
                    let data = try Data(contentsOf: source)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    guard digest == choice.sha256 else {
                        throw NSError(domain: "esai-wordbar", code: 2, userInfo: [NSLocalizedDescriptionKey: "下载文件与已验证版本不同，暂未导入。"])
                    }
                    let decoded = try JSONDecoder().decode(PopularBookFile.self, from: data)
                    let words = decoded.words.compactMap { item -> WordEntry? in
                        let headword = item.word.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !headword.isEmpty, !item.translations.isEmpty else { return nil }
                        let senses = item.translations.map { translation -> WordSense in
                            let parts = translation.split(separator: " ", maxSplits: 1).map(String.init)
                            return WordSense(pos: parts.count == 2 && parts[0].hasSuffix(".") ? parts[0] : "",
                                zh: parts.count == 2 && parts[0].hasSuffix(".") ? parts[1] : translation, en: "")
                        }
                        return WordEntry(w: headword, uk: item.phonetic, us: item.phonetic,
                            senses: senses, ex: [], col: [], fam: [], syn: [], ant: [], tip: "", cefr: "",
                            topic: "popular", note: "", id: "\(choice.id).\(headword.lowercased())")
                    }
                    guard words.count >= 100 else {
                        throw NSError(domain: "esai-wordbar", code: 3, userInfo: [NSLocalizedDescriptionKey: "词书内容不足，暂未导入。"])
                    }
                    return CustomBook(id: choice.id, title: choice.title, words: words)
                }.value
                customBooks.removeAll { $0.id == choice.id }
                customBooks.append(book)
                persist(customBooks, to: "custom-books.json")
                downloadMessage = "已导入 \(book.words.count) 个单词，开始学习。"
                selectBook(book.id)
                page = "study"
            } catch {
                downloadMessage = "下载失败：\(error.localizedDescription)"
            }
            downloadBookID = nil
        }
    }

    var current: WordEntry? { queue.indices.contains(queueIndex) ? queue[queueIndex] : nil }
    var atlasCount: Int { atlas.count }
    var bookTitle: String {
        switch selectedBookID {
        case "core": return "雅思核心"
        case "reading": return "阅读学术"
        case "listening": return "听力场景"
        case "speaking": return "口语写作"
        default: return customBooks.first(where: { $0.id == selectedBookID })?.title ?? "雅思核心"
        }
    }
    var dueCount: Int { queue.filter { reviews[$0.id] != nil }.count }
    var reviewedToday: Int { reviews.values.filter { Calendar.current.isDateInToday($0.last) }.count }
    var accentColor: Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let dark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let color = AccentRGB(hex: self.accentHex)!.readable(onDark: dark)
            return NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1)
        })
    }
    var selectedAccent: Color {
        let color = AccentRGB(hex: pendingAccentHex ?? accentHex)!
        return Color(red: color.red, green: color.green, blue: color.blue)
    }

    func setAccent(_ hex: String) {
        pendingAccentHex = nil
        if let color = AccentRGB(hex: hex), color.hex != accentHex { accentHex = color.hex }
    }

    func setAccentColor(_ color: Color) {
        if let value = NSColor(color).usingColorSpace(.sRGB) {
            let hex = AccentRGB(red: value.redComponent, green: value.greenComponent,
                blue: value.blueComponent).hex
            guard hex != (pendingAccentHex ?? accentHex) else { return }
            pendingAccentHex = hex
            guard accentCommitTask == nil else { return }
            accentCommitTask = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 33_000_000)
                accentCommitTask = nil
                if let hex = pendingAccentHex {
                    pendingAccentHex = nil
                    if hex != accentHex { accentHex = hex }
                }
            }
        }
    }

    fileprivate func words(for id: String) -> [WordEntry] {
        builtInWords[id] ?? customBooks.first(where: { $0.id == id })?.words ?? []
    }

    func selectBook(_ id: String, persistSelection: Bool = true) {
        selectedBookID = id
        if persistSelection { defaults.set(id, forKey: "selectedBookID") }
        queueIndex = 0
        rebuildQueue()
    }

    func refreshDay() { rebuildQueue() }

    func dismissWhatsNew() {
        defaults.set(appVersion, forKey: "seenChangelogVersion")
        showWhatsNew = false
    }

    var shouldShowOnboarding: Bool {
        defaults.string(forKey: "onboardingSeenVersion") != appVersion && !appVersion.isEmpty
    }

    var practiceWord: WordEntry? {
        current ?? words(for: selectedBookID).first
    }

    var learnedWordCount: Int {
        words(for: selectedBookID).filter { reviews[$0.id] != nil }.count
    }

    var dailyGoalReached: Bool {
        learnedToday >= dailyGoal && current == nil && hasMoreNewWords && !hasDueWords
    }

    var hotkeyRegistrationFailed: Bool {
        hotKeyMessage.hasPrefix("这些快捷键没能注册") || hotKeyMessage.hasPrefix("默认快捷键没能注册")
    }

    var coachTip: CoachTip? {
        CoachTips.pick(goalDone: dailyGoalReached, learned: learnedWordCount,
            hotkeyFailed: hotkeyRegistrationFailed, dismissed: dismissedCoachTips)
    }

    func dismissCoachTip() {
        guard let tip = coachTip else { return }
        objectWillChange.send()
        dismissedCoachTips.insert(tip.rawValue)
        defaults.set(Array(dismissedCoachTips), forKey: "dismissedCoachTips")
    }

    func chooseOnboardingBook(_ id: String) {
        selectBook(id)
        drill = PracticeDrill()
        onboardingStep = 2
    }

    /// Practice keypresses never call grade(), so they do not change today's count or the review file.
    func practice(_ action: PracticeAction) {
        if drill.apply(action) { onboardingStep = 3 }
    }

    func replayOnboarding() {
        drill = PracticeDrill()
        onboardingStep = 1
        onboardingVisible = true
        onPresentOnboarding?()
    }

    func finishOnboarding() {
        defaults.set(appVersion, forKey: "onboardingSeenVersion")
        onboardingVisible = false
        drill = PracticeDrill()
        onboardingStep = 1
        onDismissOnboarding?()
    }

    var whatsNewLines: [String] {
        releaseNotes.first { $0.version == appVersion }?.lines ?? []
    }

    fileprivate func orderMode(for bookID: String) -> BookOrderMode {
        if let raw = bookOrderModes[bookID], let mode = BookOrderMode(rawValue: raw) { return mode }
        return NewWordOrder.defaultMode(for: words(for: bookID))
    }

    fileprivate func setOrderMode(_ mode: BookOrderMode, for bookID: String) {
        guard orderMode(for: bookID) != mode else { return }
        bookOrderModes[bookID] = mode.rawValue
        defaults.set(bookOrderModes, forKey: "bookOrderModes")
        guard selectedBookID == bookID else { return }
        queueIndex = 0
        rebuildQueue()
    }

    private func newWordTarget() -> Int {
        let goal = max(1, dailyGoal)
        guard let stored = committedNewWords[selectedBookID],
              Calendar.current.isDate(stored.day, inSameDayAs: Date()) else { return goal }
        return max(goal, stored.target)
    }

    var hasMoreNewWords: Bool {
        words(for: selectedBookID).contains { reviews[$0.id] == nil }
    }

    var hasDueWords: Bool {
        words(for: selectedBookID).contains { reviews[$0.id].map { $0.due <= .now } ?? false }
    }

    var nextNewBatchCount: Int {
        let remaining = words(for: selectedBookID).filter { reviews[$0.id] == nil }.count
        return min(max(dailyGoal, 1), remaining)
    }

    /// Another batch of new words for today, the same size as the daily goal, in this book's order.
    func continueStudying() {
        guard hasMoreNewWords else { return }
        if queue.contains(where: { reviews[$0.id] == nil }) { return }
        let remaining = words(for: selectedBookID).filter { reviews[$0.id] == nil }.count
        let batch = min(max(1, dailyGoal), remaining)
        let raised = learnedToday + batch
        committedNewWords[selectedBookID] = (Date(), max(newWordTarget(), raised))
        queueIndex = 0
        rebuildQueue()
    }

    /// Due cards are not capped. If the panel is empty while any are due, put them back in front.
    func continueReviewing() {
        guard hasDueWords else { return }
        queueIndex = 0
        rebuildQueue()
    }

    private func rebuildQueue() {
        let candidates = words(for: selectedBookID)
        learnedToday = candidates.reduce(0) { count, word in
            guard let review = reviews[word.id], review.seen == 1,
                  Calendar.current.isDateInToday(review.last) else { return count }
            return count + 1
        }
        let due = candidates.filter { reviews[$0.id].map { $0.due <= .now } ?? false }
            .sorted { (reviews[$0.id]?.due ?? .distantFuture) < (reviews[$1.id]?.due ?? .distantFuture) }
        let unseen = candidates.filter { reviews[$0.id] == nil }
        let orderedNew = NewWordOrder.sequence(unseen, bookID: selectedBookID, mode: orderMode(for: selectedBookID))
        let new = Array(orderedNew.prefix(max(0, newWordTarget() - learnedToday)))
        queue = due + new
        queueIndex = min(queueIndex, max(0, queue.count - 1))
        revealed = false
        collinsHTML = ""
        definitionText = ""
        collinsMessage = ""
        collinsExpanded = true
        speechMessage = ""
        onWordChange?()
    }

    func move(_ direction: Int) {
        guard !queue.isEmpty else { return }
        let keepDefinitionVisible = revealed
        queueIndex = (queueIndex + direction + queue.count) % queue.count
        revealed = keepDefinitionVisible
        collinsHTML = ""
        definitionText = ""
        collinsMessage = ""
        collinsExpanded = true
        speechMessage = ""
        if keepDefinitionVisible { loadCollins() }
        onWordChange?()
    }

    func speakCurrent() {
        guard let word = current else { return }
        speech.stopSpeaking()
        speechMessage = speech.startSpeaking(word.w) ? "已开始朗读 \(word.w)" : "无法朗读，请检查系统语音设置。"
    }

    func revealCurrent() {
        revealed = true
        loadCollins()
    }

    func grade(_ quality: Int) {
        guard let word = current else { return }
        let previous = reviews[word.id]
        let interval = quality == 0 ? 0 : quality == 1 ? 1 : min(60, max(3, (previous?.interval ?? 0) * 2))
        var history = previous?.grades ?? []
        if history.isEmpty, let previous {
            history = [ReviewState.inferredGrade(interval: previous.interval)]
        }
        history.append(quality)
        if history.count > 12 { history.removeFirst(history.count - 12) }
        reviews[word.id] = ReviewState(interval: interval,
            due: Calendar.current.date(byAdding: .minute, value: interval == 0 ? 10 : interval * 1440, to: .now) ?? .now,
            seen: (previous?.seen ?? 0) + 1, last: .now, grades: history)
        persist(reviews, to: "reviews.json")
        rebuildQueue()
        onGrade?(quality)
    }

    func review(forWordID id: String) -> ReviewState? { reviews[id] }

    func importBook() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url,
              let content = try? String(contentsOf: url, encoding: .utf8) else { return }
        let separator: Character = url.pathExtension.lowercased() == "tsv" ? "\t" : ","
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        let characters = Array(content.replacingOccurrences(of: "\r\n", with: "\n"))
        var index = 0
        while index < characters.count {
            let character = characters[index]
            if character == "\"" {
                if quoted && index + 1 < characters.count && characters[index + 1] == "\"" {
                    field.append("\"")
                    index += 2
                    continue
                } else { quoted.toggle() }
            } else if character == separator && !quoted {
                row.append(field.trimmingCharacters(in: .whitespacesAndNewlines)); field = ""
            } else if character == "\n" && !quoted {
                row.append(field.trimmingCharacters(in: .whitespacesAndNewlines))
                if row.contains(where: { !$0.isEmpty }) { rows.append(row) }
                row = []; field = ""
            } else { field.append(character) }
            index += 1
        }
        row.append(field.trimmingCharacters(in: .whitespacesAndNewlines))
        if row.contains(where: { !$0.isEmpty }) { rows.append(row) }
        guard let header = rows.first?.map({ $0.lowercased() }),
              let wordColumn = header.firstIndex(where: { ["word", "单词"].contains($0) }),
              let meaningColumn = header.firstIndex(where: { ["meaning", "释义"].contains($0) }) else {
            importMessage = "表头需要 word, meaning；可选 phonetic, example, example_zh。"
            return
        }
        let phoneticColumn = header.firstIndex(where: { ["phonetic", "音标"].contains($0) })
        let exampleColumn = header.firstIndex(where: { ["example", "例句"].contains($0) })
        let translationColumn = header.firstIndex(where: { ["example_zh", "例句翻译"].contains($0) })
        let imported = rows.dropFirst().compactMap { fields -> WordEntry? in
            guard fields.indices.contains(wordColumn), fields.indices.contains(meaningColumn),
                  !fields[wordColumn].isEmpty else { return nil }
            let word = fields[wordColumn]
            let phonetic = phoneticColumn.flatMap { fields.indices.contains($0) ? fields[$0] : nil } ?? ""
            let example = exampleColumn.flatMap { fields.indices.contains($0) ? fields[$0] : nil } ?? ""
            let translation = translationColumn.flatMap { fields.indices.contains($0) ? fields[$0] : nil } ?? ""
            return WordEntry(w: word, uk: phonetic, us: phonetic,
                senses: [WordSense(pos: "", zh: fields[meaningColumn], en: "")],
                ex: example.isEmpty ? [] : [WordExample(en: example, zh: translation)],
                col: [], fam: [], syn: [], ant: [], tip: "", cefr: "", topic: "custom", note: "",
                id: "custom.\(url.deletingPathExtension().lastPathComponent).\(word.lowercased())")
        }
        guard !imported.isEmpty else { importMessage = "没有找到可导入的单词。"; return }
        var seenHeadwords = Set<String>()
        var uniqueImported: [WordEntry] = []
        for word in imported where seenHeadwords.insert(word.w.lowercased()).inserted {
            uniqueImported.append(word)
        }
        let book = CustomBook(id: UUID().uuidString, title: url.deletingPathExtension().lastPathComponent,
            words: uniqueImported)
        customBooks.append(book)
        persist(customBooks, to: "custom-books.json")
        importMessage = "已导入 \(book.words.count) 个单词。"
        selectBook(book.id)
        page = "study"
    }

    var collinsURL: URL {
        let personal = storage.appendingPathComponent("dictionaries/collins.sqlite")
        if FileManager.default.fileExists(atPath: personal.path) { return personal }
        return Bundle.main.url(forResource: "collins", withExtension: "sqlite")
            ?? URL(fileURLWithPath: "/Library/Application Support/esai-wordbar/dictionaries/collins.sqlite")
    }
    var collinsReady: Bool { FileManager.default.fileExists(atPath: collinsURL.path) }
    var dictionaryFolderURL: URL { storage.appendingPathComponent("dictionaries", isDirectory: true) }
    var ecdictURL: URL { storage.appendingPathComponent("dictionaries/ecdict.sqlite") }
    var ecdictReady: Bool { FileManager.default.fileExists(atPath: ecdictURL.path) }
    var dictionaryTitle: String {
        switch selectedDictionaryID {
        case "collins": "柯林斯 COBUILD"
        case "ecdict.zh": "ECDICT 英汉"
        case "ecdict.en": "ECDICT 英英"
        default: "词书自带释义"
        }
    }

    func selectDictionary(_ id: String) {
        guard id == "book" || (id == "collins" && collinsReady) || (id.hasPrefix("ecdict.") && ecdictReady) else { return }
        selectedDictionaryID = id
        defaults.set(id, forKey: "selectedDictionaryID")
        collinsHTML = ""
        definitionText = ""
        collinsMessage = ""
        if revealed { loadCollins() }
    }

    private var searchDictionaryID: String {
        if selectedDictionaryID != "book" { return selectedDictionaryID }
        if ecdictReady { return "ecdict.zh" }
        return collinsReady ? "collins" : "book"
    }

    var searchEntry: WordEntry? {
        let word = searchWord.lowercased()
        return words(for: selectedBookID).first { $0.w.lowercased() == word }
            ?? atlas.first { $0.w.lowercased() == word }
    }

    func updateSearchQuery(_ query: String) {
        if searchQuery != query {
            searchQuery = query
            refreshSearch()
        }
        page = SearchNavigation.page(forQuery: query, currentPage: page)
    }

    func refreshSearch() {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            searchMatches = []
            searchWord = ""
            return
        }
        let prefix = String(query.prefix(60))
        let local = (words(for: selectedBookID) + atlas)
            .filter { $0.w.lowercased().hasPrefix(prefix.lowercased()) }
            .prefix(12).map(\.w)
        var dictionaryWords: [String] = []
        if searchDictionaryID != "book" {
            var database: OpaquePointer?
            let file = searchDictionaryID == "collins" ? collinsURL : ecdictURL
            if sqlite3_open_v2(file.path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
                var statement: OpaquePointer?
                if sqlite3_prepare_v2(database, "SELECT word FROM entries WHERE word LIKE ? ORDER BY word LIMIT 12", -1, &statement, nil) == SQLITE_OK {
                    sqlite3_bind_text(statement, 1, prefix + "%", -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    while sqlite3_step(statement) == SQLITE_ROW {
                        if let value = sqlite3_column_text(statement, 0) { dictionaryWords.append(String(cString: value)) }
                    }
                }
                sqlite3_finalize(statement)
            }
            sqlite3_close(database)
        }
        searchMatches = Array(Set(local + dictionaryWords))
            .sorted { lhs, rhs in
                if lhs.lowercased() == prefix.lowercased() { return true }
                if rhs.lowercased() == prefix.lowercased() { return false }
                return lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
            }
            .prefix(10).map { $0 }
        searchWord = ""
        if let exact = searchMatches.first(where: { $0.caseInsensitiveCompare(prefix) == .orderedSame }) {
            selectSearchWord(exact)
        }
    }

    func selectSearchWord(_ word: String) {
        searchWord = word
        loadCollins(word)
    }

    func downloadDictionary(_ id: String) {
        guard downloadDictionaryID == nil, ["collins", "ecdict"].contains(id) else { return }
        downloadDictionaryID = id
        dictionaryDownloadMessage = id == "collins" ? "正在下载柯林斯词典（约 50 MB）…" : "正在下载 ECDICT（约 66 MB）…"
        Task {
            do {
                let folder = storage.appendingPathComponent("dictionaries", isDirectory: true)
                let filename = id == "collins" ? "collins.sqlite" : "ecdict.sqlite"
                let url = id == "collins"
                    ? URL(string: "https://downloads.freemdict.com/uploads/tempertemper%27s%20collection/MD~/Collins/Collin%20Cobuild%20OH/CollinsCOBUILDOverhaul%20V%202-30.mdx")!
                    : URL(string: "https://raw.githubusercontent.com/skywind3000/ECDICT/39cfb9672c0906b63569e0453c2e6abfb9ab182a/ecdict.csv")!
                let expectedHash = id == "collins"
                    ? "2300431a0a1b748248fe8382b2917e550dbb0563c0ab6a60c1a563db71a7dafa"
                    : "d1ecbdf9ee2b920afb6f430ca6b6bb9f559588cf0dff86e04bd255f9390843cc"
                try await Task.detached(priority: .userInitiated) {
                    let (source, response) = try await URLSession.shared.download(from: url)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                        throw NSError(domain: "esai-wordbar", code: 1, userInfo: [NSLocalizedDescriptionKey: "下载站没有返回词典文件。"])
                    }
                    let digest = SHA256.hash(data: try Data(contentsOf: source))
                        .map { String(format: "%02x", $0) }.joined()
                    guard digest == expectedHash else {
                        throw NSError(domain: "esai-wordbar", code: 2, userInfo: [NSLocalizedDescriptionKey: "下载文件与已验证版本不同，暂未导入。"])
                    }
                    let temporary = FileManager.default.temporaryDirectory
                        .appendingPathComponent("esai-dictionary-\(UUID().uuidString).sqlite")
                    defer { try? FileManager.default.removeItem(at: temporary) }
                    let process = Process()
                    process.executableURL = Bundle.main.executableURL?.deletingLastPathComponent()
                        .appendingPathComponent("esai-mdx-importer")
                    process.arguments = [id == "collins" ? "--collins" : "--ecdict", source.path, temporary.path]
                    process.standardOutput = Pipe()
                    process.standardError = Pipe()
                    try process.run()
                    process.waitUntilExit()
                    let attributes = try? FileManager.default.attributesOfItem(atPath: temporary.path)
                    guard process.terminationStatus == 0,
                          (attributes?[.size] as? NSNumber)?.intValue ?? 0 > 1_000_000 else {
                        throw NSError(domain: "esai-wordbar", code: 3, userInfo: [NSLocalizedDescriptionKey: "词典转换失败，请稍后重试。"])
                    }
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    let destination = folder.appendingPathComponent(filename)
                    if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                    try FileManager.default.moveItem(at: temporary, to: destination)
                }.value
                selectDictionary(id == "collins" ? "collins" : "ecdict.zh")
                dictionaryDownloadMessage = "已安装 \(dictionaryTitle)，现在可以离线使用。"
            } catch {
                dictionaryDownloadMessage = "下载失败：\(error.localizedDescription)"
            }
            downloadDictionaryID = nil
        }
    }

    func setShortcut(_ shortcut: WordHotKey, action: Int) {
        let choices = [nextShortcut, previousShortcut, meaningShortcut, forgotShortcut, uncertainShortcut, knownShortcut]
        if choices.enumerated().contains(where: { $0.offset != action - 1 && $0.element.code == shortcut.code && $0.element.modifiers == shortcut.modifiers }) {
            hotKeyMessage = "不同操作不能使用同一个快捷键。"
            return
        }
        let old = choices[action - 1]
        switch action {
        case 1: nextShortcut = shortcut
        case 2: previousShortcut = shortcut
        case 3: meaningShortcut = shortcut
        case 4: forgotShortcut = shortcut
        case 5: uncertainShortcut = shortcut
        default: knownShortcut = shortcut
        }
        if onHotKeyChange?() != false {
            hotKeyMessage = "已设置 \(["下一词", "上一词", "显示中文", "忘了", "模糊", "认识"][action - 1])：\(shortcut.displayLabel)"
            defaults.set(try? JSONEncoder().encode(shortcut), forKey: ["nextShortcut", "previousShortcut", "meaningShortcut", "forgotShortcut", "uncertainShortcut", "knownShortcut"][action - 1])
        } else {
            switch action {
            case 1: nextShortcut = old
            case 2: previousShortcut = old
            case 3: meaningShortcut = old
            case 4: forgotShortcut = old
            case 5: uncertainShortcut = old
            default: knownShortcut = old
            }
            _ = onHotKeyChange?()
            hotKeyMessage = "该快捷键已被占用，请换一个组合。"
        }
    }

    var shortcutsAreDefault: Bool {
        zip([nextShortcut, previousShortcut, meaningShortcut, forgotShortcut, uncertainShortcut, knownShortcut], WordHotKey.allDefaults)
            .allSatisfy { $0.matches($1) }
    }

    func resetShortcut(action: Int) {
        guard WordHotKey.allDefaults.indices.contains(action - 1) else { return }
        setShortcut(WordHotKey.allDefaults[action - 1], action: action)
    }

    func resetShortcuts() {
        let previous = [nextShortcut, previousShortcut, meaningShortcut, forgotShortcut, uncertainShortcut, knownShortcut]
        applyShortcuts(WordHotKey.allDefaults)
        if onHotKeyChange?() != false {
            for (key, shortcut) in zip(WordHotKey.storageKeys, WordHotKey.allDefaults) {
                defaults.set(try? JSONEncoder().encode(shortcut), forKey: key)
            }
            hotKeyMessage = "已恢复默认快捷键：Option + 1 显示中文，2 上一词，3 下一词，Q 忘了，W 模糊，E 认识。"
        } else {
            applyShortcuts(previous)
            _ = onHotKeyChange?()
            hotKeyMessage = "默认快捷键没能注册，可能被其他应用占用。请到「设置 → 快捷键」换一个。"
        }
    }

    private func applyShortcuts(_ shortcuts: [WordHotKey]) {
        nextShortcut = shortcuts[0]
        previousShortcut = shortcuts[1]
        meaningShortcut = shortcuts[2]
        forgotShortcut = shortcuts[3]
        uncertainShortcut = shortcuts[4]
        knownShortcut = shortcuts[5]
    }

    func loadCollins(_ searchedWord: String? = nil) {
        guard let word = searchedWord ?? current?.w else { return }
        collinsHTML = ""
        definitionText = ""
        collinsMessage = ""
        let source = searchedWord == nil ? selectedDictionaryID : searchDictionaryID
        guard source != "book" else { return }
        let isCollins = source == "collins"
        guard isCollins ? collinsReady : ecdictReady else {
            collinsMessage = "释义库尚未安装，请到设置 → 释义下载。"
            return
        }
        var database: OpaquePointer?
        guard sqlite3_open_v2((isCollins ? collinsURL : ecdictURL).path, &database, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            collinsMessage = "无法打开本地释义库。"; return
        }
        defer { sqlite3_close(database) }
        var statement: OpaquePointer?
        let column = isCollins ? "html" : source == "ecdict.zh" ? "zh" : "en"
        guard sqlite3_prepare_v2(database, "SELECT \(column) FROM entries WHERE word = ? LIMIT 1", -1, &statement, nil) == SQLITE_OK else {
            collinsMessage = "本地词库查询失败。"; return
        }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, word, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if sqlite3_step(statement) == SQLITE_ROW, let bytes = sqlite3_column_text(statement, 0) {
            if isCollins { collinsHTML = String(cString: bytes) }
            else { definitionText = String(cString: bytes) }
            if collinsHTML.isEmpty && definitionText.isEmpty { collinsMessage = "这本释义库没有收录 \(word)。" }
            collinsExpanded = true
        } else {
            collinsMessage = "这本释义库没有收录 \(word)。"
        }
    }

    func openDictionaryFolder() {
        try? FileManager.default.createDirectory(at: dictionaryFolderURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(dictionaryFolderURL)
    }

    func learningExportMarkdown(now: Date = .now) -> String {
        LearningExport.markdown(learningExportDocument(now: now))
    }

    func copyLearningExport() {
        let markdown = learningExportMarkdown()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(markdown, forType: .string)
        exportMessage = "已复制到剪贴板，可以直接粘贴给 AI。"
    }

    func saveLearningExport() {
        let markdown = learningExportMarkdown()
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = false
        panel.isExtensionHidden = false
        var types: [UTType] = [.plainText]
        if let markdownType = UTType(filenameExtension: "md") { types.insert(markdownType, at: 0) }
        panel.allowedContentTypes = types
        panel.nameFieldStringValue = LearningExport.filename(on: Date())
        panel.title = "导出学习记录"
        panel.prompt = "导出"
        panel.message = "保存成一份 Markdown，整份发给 ChatGPT、Claude 等即可。"
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            exportMessage = "已保存「\(url.lastPathComponent)」。可以把文件发给 AI。"
        } catch {
            exportMessage = "保存失败：\(error.localizedDescription)"
        }
    }

    private func learningExportDocument(now: Date) -> LearningExport.Document {
        let calendar = Calendar.current
        let bookWords = words(for: selectedBookID)
        let cutoff = calendar.date(byAdding: .day, value: -(LearningExport.recentDays - 1), to: calendar.startOfDay(for: now)) ?? now
        func review(of word: WordEntry) -> ReviewState? { reviews[word.id] }
        let learned = bookWords.compactMap { word -> (WordEntry, ReviewState)? in
            guard let state = review(of: word) else { return nil }
            return (word, state)
        }
        let recentPairs = learned
            .filter { $0.1.last >= cutoff }
            .sorted { $0.1.last > $1.1.last }
        let weakPairs = learned
            .filter { LearningExport.isWeak(grades: $0.1.grades, interval: $0.1.interval) }
            .sorted {
                let left = LearningExport.priority(grades: $0.1.grades, interval: $0.1.interval, seen: $0.1.seen)
                let right = LearningExport.priority(grades: $1.1.grades, interval: $1.1.interval, seen: $1.1.seen)
                if left != right { return left > right }
                return $0.1.last > $1.1.last
            }
        let duePairs = learned
            .filter { $0.1.due <= now }
            .sorted { $0.1.due < $1.1.due }
        let unseen = bookWords.filter { reviews[$0.id] == nil }
        let upcoming = Array(NewWordOrder.sequence(unseen, bookID: selectedBookID, mode: orderMode(for: selectedBookID))
            .prefix(LearningExport.upcomingLimit))
        func counts(_ quality: Int) -> Int {
            learned.filter { LearningExport.latestGrade(grades: $0.1.grades, interval: $0.1.interval) == quality }.count
        }
        let recentItems = recentPairs.prefix(LearningExport.recentLimit).map { LearningExport.item(word: $0.0, review: $0.1) }
        let weakItems = weakPairs.prefix(LearningExport.weakLimit).map { LearningExport.item(word: $0.0, review: $0.1) }
        let dueItems = duePairs.prefix(LearningExport.dueLimit).map { LearningExport.item(word: $0.0, review: $0.1) }
        return LearningExport.Document(
            book: bookTitle,
            bookID: selectedBookID,
            generatedAt: now,
            levelRange: LearningExport.levelRange(of: bookWords),
            stats: LearningExport.Stats(
                bookCount: bookWords.count,
                learned: learned.count,
                known: counts(2),
                fuzzy: counts(1),
                forgot: counts(0),
                learnedToday: learnedToday,
                dailyGoal: dailyGoal,
                reviewedToday: learned.filter { calendar.isDate($0.1.last, inSameDayAs: now) }.count,
                dueNow: duePairs.count,
                scheduledLater: learned.filter { $0.1.due > now }.count,
                streakDays: LearningExport.streak(reviewDates: learned.map { $0.1.last }, now: now, calendar: calendar)
            ),
            recent: recentItems,
            weak: weakItems,
            dueNow: dueItems,
            upcoming: upcoming.map { LearningExport.item(word: $0, review: nil) },
            recentOmitted: max(0, recentPairs.count - recentItems.count),
            weakOmitted: max(0, weakPairs.count - weakItems.count),
            dueOmitted: max(0, duePairs.count - dueItems.count)
        )
    }

    private func persist<T: Encodable>(_ value: T, to name: String) {
        try? FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(value) {
            try? data.write(to: storage.appendingPathComponent(name), options: .atomic)
        }
    }
}

private struct CollinsEntryView: NSViewRepresentable {
    let html: String
    let accentHex: String
    let dark: Bool
    func makeNSView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.defaultWebpagePreferences.allowsContentJavaScript = false
        let view = WKWebView(frame: .zero, configuration: configuration)
        view.setValue(false, forKey: "drawsBackground")
        return view
    }
    func updateNSView(_ view: WKWebView, context: Context) {
        view.loadHTMLString("""
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <style>body{font:13px -apple-system,BlinkMacSystemFont,sans-serif;line-height:1.5;color:\(dark ? "#e7eee9" : "#26352d");margin:10px;background:transparent}
        .collins_en_cn{padding:10px 0;border-top:1px solid \(dark ? "#526359" : "#e2e9e4")}.num,.st{color:\(dark ? "#bcc8c0" : "#4c5650");font-weight:600;margin-right:5px}.def_cn{display:block;color:\(accentHex);margin:4px 0}.collins_content ul{padding-left:18px}.collins_content li{margin:8px 0}.collins_content li p{margin:2px 0}.chinese-text{color:\(accentHex)}a{color:\(accentHex)}</style>
        \(html)
        """, baseURL: nil)
    }
}

private final class HotKeyCaptureButton: NSButton {
    var onCapture: ((WordHotKey) -> Void)?
    var titleBeforeCapture = ""
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { title = titleBeforeCapture; window?.makeFirstResponder(nil); return }
        let flags = event.modifierFlags.intersection([.option, .shift, .control, .command])
        guard flags.contains(.option) || flags.contains(.control) || flags.contains(.command),
              event.keyCode != 56, event.keyCode != 58, event.keyCode != 59, event.keyCode != 55 else {
            NSSound.beep(); return
        }
        let modifiers = (flags.contains(.option) ? UInt32(optionKey) : 0)
            | (flags.contains(.shift) ? UInt32(shiftKey) : 0)
            | (flags.contains(.control) ? UInt32(controlKey) : 0)
            | (flags.contains(.command) ? UInt32(cmdKey) : 0)
        let key = WordHotKey.keyNames[UInt32(event.keyCode)] ?? (event.charactersIgnoringModifiers ?? "").uppercased()
        guard !key.isEmpty, !key.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || (0xE000...0xF8FF).contains($0.value)
        }) else { NSSound.beep(); return }
        onCapture?(WordHotKey(code: UInt32(event.keyCode), modifiers: modifiers,
            label: "\(flags.contains(.control) ? "⌃ " : "")\(flags.contains(.option) ? "⌥ " : "")\(flags.contains(.shift) ? "⇧ " : "")\(flags.contains(.command) ? "⌘ " : "")\(key)"))
        window?.makeFirstResponder(nil)
    }
}

private struct HotKeyRecorder: NSViewRepresentable {
    let title: String
    let shortcut: WordHotKey
    let onCapture: (WordHotKey) -> Void
    func makeNSView(context: Context) -> HotKeyCaptureButton {
        let button = HotKeyCaptureButton()
        button.bezelStyle = .rounded
        button.target = context.coordinator
        button.action = #selector(Coordinator.startCapture(_:))
        return button
    }
    func updateNSView(_ button: HotKeyCaptureButton, context: Context) {
        button.title = shortcut.displayLabel
        button.font = .systemFont(ofSize: 11)
        button.lineBreakMode = .byTruncatingTail
        button.toolTip = shortcut.displayLabel
        button.setAccessibilityLabel("\(title)：\(shortcut.displayLabel)")
        button.onCapture = onCapture
    }
    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator: NSObject {
        @objc func startCapture(_ button: HotKeyCaptureButton) {
            button.titleBeforeCapture = button.title
            button.title = "请按新快捷键…"
            button.window?.makeFirstResponder(button)
        }
    }
}

private struct ShortcutRow: View {
    let title: String
    let shortcut: WordHotKey
    let isDefault: Bool
    let onCapture: (WordHotKey) -> Void
    let onReset: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title).font(.callout.weight(.medium))
            Spacer(minLength: 8)
            if !isDefault {
                Button("恢复") { onReset() }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .help("把这项改回默认")
            }
            HotKeyRecorder(title: title, shortcut: shortcut, onCapture: onCapture)
                .frame(width: 196, height: 26)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .wordCard(raised: false)
    }
}

private struct SegmentChoice: Identifiable {
    let id: String
    let title: String
}

private struct WordSegments: View {
    @Binding var selection: String
    let options: [SegmentChoice]
    let accent: Color
    let label = "选项"
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    var body: some View {
        WordNativeSegments(selection:selection,options:options,accent:NSColor(accent),label:label,
            reduceMotion:reduceMotion,reduceTransparency:reduceTransparency,dark:colorScheme == .dark) { value in
            withTransaction(Transaction(animation:nil)) { selection = value }
        }
        .frame(height:34)
        .background(.thinMaterial,in:Capsule())
        .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor).opacity(0.35),lineWidth:0.5))
    }
}

private struct WordNativeSegments: NSViewRepresentable {
    let selection:String
    let options:[SegmentChoice]
    let accent:NSColor
    let label: String
    let reduceMotion:Bool
    let reduceTransparency:Bool
    let dark:Bool
    let onSelect:(String)->Void
    func makeNSView(context:Context) -> WordSegmentedView { WordSegmentedView(frame:.zero) }
    func updateNSView(_ view:WordSegmentedView,context:Context) {
        view.configure(selection:selection,options:options,accent:accent,label:label,
            reduceMotion:reduceMotion,reduceTransparency:reduceTransparency,dark:dark,onSelect:onSelect)
    }
    func sizeThatFits(_ proposal:ProposedViewSize,nsView:WordSegmentedView,context:Context) -> CGSize? {
        CGSize(width:proposal.width ?? 200,height:34)
    }
}

private final class WordSegmentedView: NSView {
    private var glass:NSView!
    private var buttons:[NSButton] = []
    private var ids:[String] = []
    private var selection = ""
    private var onSelect:(String)->Void = { _ in }
    private var lastSize = CGSize.zero
    override var intrinsicContentSize:NSSize { NSSize(width:NSView.noIntrinsicMetric,height:34) }
    override init(frame:NSRect) {
        super.init(frame:frame)
        wantsLayer = true
        if #available(macOS 26.0,*) {
            let native = NSGlassEffectView(); native.style = .regular; native.cornerRadius = 14
            native.contentView = NSView()
            glass = native
        } else { glass = NSView(); glass.wantsLayer = true; glass.layer?.cornerRadius = 14 }
        addSubview(glass)
        setAccessibilityElement(true); setAccessibilityRole(.group)
    }
    required init?(coder:NSCoder) { fatalError("init(coder:) has not been implemented") }
    func configure(selection:String,options:[SegmentChoice],accent:NSColor,label:String,
        reduceMotion:Bool,reduceTransparency:Bool,dark:Bool,onSelect:@escaping(String)->Void) {
        let changed = self.selection != selection && !self.selection.isEmpty
        self.selection = selection; self.onSelect = onSelect
        setAccessibilityLabel(label)
        if #available(macOS 26.0, *) {
            let native = glass is NSGlassEffectView
            if native == reduceTransparency {
                let oldFrame = glass.frame
                glass.removeFromSuperview()
                if reduceTransparency {
                    glass = NSView(); glass.wantsLayer = true; glass.layer?.cornerRadius = 14
                } else {
                    let effect = NSGlassEffectView(); effect.style = .regular; effect.cornerRadius = 14
                    effect.contentView = NSView(); glass = effect
                }
                glass.frame = oldFrame
                addSubview(glass,positioned:.below,relativeTo:buttons.first)
            }
        }
        if ids != options.map(\.id) {
            buttons.forEach { $0.removeFromSuperview() }; buttons = []; ids = options.map(\.id)
            for index in options.indices {
                let button = NSButton(title:"",target:self,action:#selector(select(_:)))
                button.tag = index; button.isBordered = false; button.focusRingType = .none
                addSubview(button,positioned:.above,relativeTo:glass); buttons.append(button)
            }
            lastSize = .zero; needsLayout = true
        }
        for (index,button) in buttons.enumerated() {
            let selected = ids[index] == selection
            let color = selected ? (dark ? NSColor.white : accent) : NSColor.labelColor
            button.attributedTitle = NSAttributedString(string:options[index].title,attributes:[
                .font:NSFont.systemFont(ofSize:13,weight:selected ? .semibold : .medium),.foregroundColor:color])
            button.setAccessibilityLabel(options[index].title)
            button.setAccessibilityValue(selected ? 1 : 0)
        }
        if #available(macOS 26.0,*), let native = glass as? NSGlassEffectView {
            native.tintColor = accent.withAlphaComponent(dark ? 0.32 : 0.18)
        } else { glass.layer?.backgroundColor = accent.withAlphaComponent(0.16).cgColor }
        if bounds.width > 0 && changed && window != nil && !reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.32
                context.timingFunction = CAMediaTimingFunction(controlPoints:0.35,0,0.25,1)
                glass.animator().frame = selectionFrame
            }
        } else if changed && lastSize == bounds.size { glass.frame = selectionFrame }
    }
    private var selectionFrame:NSRect {
        let width = max(0,bounds.width-6)/CGFloat(max(1,ids.count))
        let index = ids.firstIndex(of:selection) ?? 0
        return NSRect(x:3+CGFloat(index)*width,y:3,width:width,height:28)
    }
    override func layout() {
        super.layout()
        let width = max(0,bounds.width-6)/CGFloat(max(1,ids.count))
        for (index,button) in buttons.enumerated() {
            button.frame = NSRect(x:3+CGFloat(index)*width,y:3,width:width,height:28)
        }
        if lastSize != bounds.size { glass.frame = selectionFrame; lastSize = bounds.size }
    }
    @objc private func select(_ button:NSButton) { if ids.indices.contains(button.tag) { onSelect(ids[button.tag]) } }
}

// Adapted from esai's EsaiScrollChrome, which credits Licoy/Quosparr.
private struct EsaiScrollChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> EsaiScrollChromeProbe { EsaiScrollChromeProbe() }
    func updateNSView(_ view: EsaiScrollChromeProbe, context: Context) {}
}

private final class EsaiScrollChromeProbe: NSView {
    private var pending = false
    private var styleObserver: NSObjectProtocol?

    override init(frame: NSRect) {
        super.init(frame: frame)
        styleObserver = NotificationCenter.default.addObserver(
            forName: NSScroller.preferredScrollerStyleDidChangeNotification,
            object: nil, queue: .main) { [weak self] _ in self?.scheduleConfiguration() }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    deinit { if let styleObserver { NotificationCenter.default.removeObserver(styleObserver) } }
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); scheduleConfiguration() }
    override func viewDidMoveToSuperview() { super.viewDidMoveToSuperview(); scheduleConfiguration() }

    private func findScrollView() -> NSScrollView? {
        if let scroll = enclosingScrollView { return scroll }
        var view: NSView? = superview
        while let current = view {
            if let scroll = current as? NSScrollView { return scroll }
            view = current.superview
        }
        return nil
    }

    private func configure(_ scroll: NSScrollView) {
        scroll.scrollerStyle = .overlay
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.backgroundColor = .clear
        scroll.borderType = .noBorder
        scroll.hasHorizontalScroller = false
        scroll.contentView.drawsBackground = false
        scroll.contentView.backgroundColor = .clear
        if !(scroll.verticalScroller is EsaiThinOverlayScroller) {
            let scroller = EsaiThinOverlayScroller()
            scroller.scrollerStyle = .overlay
            scroller.controlSize = .small
            scroll.verticalScroller = scroller
        }
    }

    func scheduleConfiguration() {
        if let scroll = findScrollView() { configure(scroll) }
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            pending = false
            if let scroll = self.findScrollView() { self.configure(scroll) }
        }
    }
}

private final class EsaiThinOverlayScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { true }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize,
        scrollerStyle: NSScroller.Style) -> CGFloat { 7 }
    override var isOpaque: Bool { false }
    override func draw(_ dirtyRect: NSRect) { drawKnob() }
    override func drawKnobSlot(in slotRect: NSRect, highlight flag: Bool) {}
    override func drawKnob() {
        let nativeKnob = rect(for: .knob)
        guard nativeKnob.height > 2 else { return }
        let knob = NSRect(x: bounds.midX - 1.5, y: nativeKnob.minY + 1,
            width: 3, height: max(3, nativeKnob.height - 2))
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        (dark ? NSColor.white.withAlphaComponent(0.36)
            : NSColor.black.withAlphaComponent(0.22)).setFill()
        NSBezierPath(roundedRect: knob, xRadius: 1.5, yRadius: 1.5).fill()
    }
}

private final class WordPanelHostController: NSViewController {
    private let hosting: NSHostingView<WordPanel>
    init(model: WordModel) {
        hosting = NSHostingView(rootView: WordPanel(model: model))
        hosting.sizingOptions = []
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: 400, height: 560)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func loadView() {
        view = NSView(frame: NSRect(origin: .zero, size: preferredContentSize))
        view.wantsLayer = true
        view.layer?.isOpaque = false
        view.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.wantsLayer = true
        hosting.layer?.isOpaque = false
        hosting.layer?.backgroundColor = NSColor.clear.cgColor
        hosting.frame = view.bounds
        hosting.autoresizingMask = [.width, .height]
        view.addSubview(hosting)
    }
}

private struct EsaiSearchBar: View {
    let text: String
    let focusToken: Int
    var placeholder: String = "查词"
    let onChange: (String) -> Void
    let onSubmit: () -> Void

    var body: some View {
        HStack(spacing: SearchBarMetrics.iconTextGap) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: SearchBarMetrics.iconWidth, height: SearchBarMetrics.iconWidth)
                .accessibilityHidden(true)
            ImmediateTextField(text: text, focusToken: focusToken, placeholder: placeholder,
                onChange: onChange, onSubmit: onSubmit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if !text.isEmpty {
                Button {
                    onChange("")
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .focusable(false)
                .help("清除")
                .accessibilityLabel("清除")
            }
        }
        .padding(.leading, SearchBarMetrics.leadingPadding)
        .padding(.trailing, SearchBarMetrics.trailingPadding)
        .frame(height: SearchBarMetrics.expandedHeight)
        .background(WordSurface.sunken, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(WordSurface.hairline.opacity(0.55), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("查词")
    }
}

private struct ImmediateTextField: NSViewRepresentable {
    let text: String
    let focusToken: Int
    let placeholder: String
    let onChange: (String) -> Void
    let onSubmit: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = placeholder
        field.setAccessibilityLabel("查词")
        field.isBordered = false
        field.isBezeled = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = NSFont.systemFont(ofSize: 13)
        field.textColor = .labelColor
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        let editor = field.currentEditor() as? NSTextView
        let composing = editor?.hasMarkedText() == true
        if !composing, field.stringValue != text {
            field.stringValue = text
            if editor != nil {
                editor?.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            }
        }
        if field.placeholderString != placeholder { field.placeholderString = placeholder }
        if focusToken != context.coordinator.lastFocusToken {
            context.coordinator.lastFocusToken = focusToken
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: ImmediateTextField
        var lastFocusToken = 0
        init(parent: ImmediateTextField) { self.parent = parent }
        @objc func changed(_ field: NSTextField) {
            parent.onChange(field.stringValue)
        }
        func controlTextDidChange(_ notification: Notification) {
            if let field = notification.object as? NSTextField {
                parent.onChange(field.stringValue)
            }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

private struct ScrollBackgroundClear: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 14.0, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}

private struct OnboardingView: View {
    @ObservedObject var model: WordModel
    private var accent: Color { Color(red: 0.04, green: 0.52, blue: 0.32) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(title).font(.title.weight(.bold))
                Spacer()
                Button("跳过") { model.finishOnboarding() }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            switch model.onboardingStep {
            case 1: bookStep
            case 2: practiceStep
            default: doneStep
            }
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(width: 420, height: 540, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .tint(accent)
    }

    private var title: String {
        switch model.onboardingStep {
        case 1: return "选一本词书"
        case 2: return "试一下"
        default: return "好了！"
        }
    }

    private var bookStep: some View {
        VStack(spacing: 10) {
            ForEach(model.books.filter { ["core", "reading", "listening", "speaking"].contains($0.id) }, id: \.id) { book in
                Button { model.chooseOnboardingBook(book.id) } label: {
                    Text(book.title).font(.title2.weight(.semibold))
                        .frame(maxWidth: .infinity).padding(.vertical, 16)
                        .background(book.id == "core" ? accent.opacity(0.14) : Color.primary.opacity(0.04),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(book.id == "core" ? accent : Color.clear, lineWidth: 3))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var practiceStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.practiceWord?.w ?? "word")
                .font(.system(size: 40, weight: .medium))
                .frame(maxWidth: .infinity, alignment: .leading)
            if model.drill.revealed {
                Text(model.practiceWord?.senses.first?.zh ?? "中文")
                    .font(.title2.weight(.semibold)).foregroundStyle(accent)
            }
            if let hint = model.drill.hint {
                Text(hint).font(.title3.weight(.semibold)).foregroundStyle(accent)
            }
            Button { model.practice(.reveal) } label: {
                Text("Option + 1  看中文").font(.title3.weight(.bold))
                    .frame(maxWidth: .infinity).frame(height: 64)
                    .foregroundStyle(accent)
                    .background(accent.opacity(model.drill.pulseReveal ? 0.28 : 0.10),
                        in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(accent, lineWidth: model.drill.pulseReveal ? 4 : 1))
            }
            .buttonStyle(.plain)
            HStack(spacing: 8) {
                practiceKey("Q", "忘了", Color(red: 0.84, green: 0.22, blue: 0.18))
                practiceKey("W", "模糊", Color(red: 0.72, green: 0.48, blue: 0.02))
                practiceKey("E", "认识", accent)
            }
        }
    }

    private func practiceKey(_ key: String, _ name: String, _ tint: Color) -> some View {
        Button { model.practice(.grade) } label: {
            VStack(spacing: 4) {
                Text(key).font(.system(size: 28, weight: .bold))
                Text(name).font(.headline)
            }
            .frame(maxWidth: .infinity).frame(height: 84)
            .foregroundStyle(tint)
            .background(tint.opacity(model.drill.pulseGrades ? 0.28 : 0.10),
                in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tint, lineWidth: model.drill.pulseGrades ? 4 : 1))
        }
        .buttonStyle(.plain)
    }

    private var doneStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            menuBarPicture
            Text("平时点这里背单词，快捷键在任何软件里都能用")
                .font(.title3.weight(.semibold))
            Button("开始") { model.finishOnboarding() }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .frame(maxWidth: .infinity)
        }
    }

    private var menuBarPicture: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(model.practiceWord?.w ?? "word")
                    .font(.system(size: 13, weight: .semibold))
                    .padding(.horizontal, 10).padding(.vertical, 4)
                    .background(Capsule().fill(Color.white))
                    .foregroundStyle(.black)
                Spacer()
                Image(systemName: "wifi")
                Image(systemName: "battery.100")
                Text("9:41").font(.system(size: 12, weight: .semibold))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(Color(white: 0.90))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            Image(systemName: "arrow.up")
                .font(.system(size: 28, weight: .bold))
                .foregroundStyle(accent)
                .padding(.leading, 36)
        }
    }
}

struct WordPanel: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var model: WordModel
    @State private var customHex = ""
    @State private var hexError = false
    @State private var settingsTab = CommandLine.arguments.contains("--preview-settings=dictionaries") ? "dictionaries" : "books"
    @State private var bookTab = CommandLine.arguments.contains("--preview-settings=books") ? "discover" : "mine"
    @State private var showExportChoices = false
    private var word: WordEntry? { model.current }
    private var accent: Color { model.accentColor }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 17).padding(.top, 15).padding(.bottom, 13)
            WordSurface.hairline.frame(height: 1)
            if model.page == "settings" {
                settingsTabs.padding(.horizontal, 17).padding(.top, 12).padding(.bottom, 4)
            }
            if model.showWhatsNew && !model.whatsNewLines.isEmpty {
                whatsNewBanner.padding(.horizontal, 17).padding(.top, 10)
            } else if let tip = model.coachTip {
                coachTipBanner(tip).padding(.horizontal, 17).padding(.top, 10)
            }
            ScrollView {
                Group {
                    if model.page == "study" { study }
                    else if model.page == "search" { search }
                    else if model.page == "changelog" { changelogPage }
                    else { settingsContent }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(17)
                .background(EsaiScrollChrome().allowsHitTesting(false))
            }
            .modifier(ScrollBackgroundClear())
            .background(Color.clear)
            .id("\(model.page)-\(settingsTab)-\(model.current?.id ?? "")")
            WordSurface.hairline.frame(height: 1)
            if model.page == "study" && model.revealed && word != nil {
                HStack(spacing: 4) {
                    WordGradeAction(title: "忘了", shortcut: model.forgotShortcut.displayLabel,
                        hoverColor: .orange) { model.grade(0) }
                    WordGradeAction(title: "模糊", shortcut: model.uncertainShortcut.displayLabel,
                        hoverColor: .blue) { model.grade(1) }
                    WordGradeAction(title: "认识", shortcut: model.knownShortcut.displayLabel,
                        hoverColor: accent) { model.grade(2) }
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 17).padding(.top, 8).padding(.bottom, 1)
                Text("1 显示中文 · 2 上一词 · 3 下一词 · Q 忘了 · W 模糊 · E 认识")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, 6)
            }
            footer.padding(.horizontal, 17).padding(.vertical, 11)
        }
        .frame(width: 400, height: 560)
        .background { if !model.glassBackground || reduceTransparency { Color(nsColor: .windowBackgroundColor) } }
        .tint(accent)
        .preferredColorScheme(model.appearanceMode == "dark" ? .dark : model.appearanceMode == "light" ? .light : nil)
        .confirmationDialog("导出学习记录", isPresented: $showExportChoices, titleVisibility: .visible) {
            Button("保存为 Markdown…") { model.saveLearningExport() }
            Button("复制到剪贴板") { model.copyLearningExport() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("含进度、最近在学的词和薄弱词，以及写给 AI 的练习说明。")
        }
        .onChange(of: model.page) { page in
            if page == "study" {
                if model.forceReveal || !model.recallFirst {
                    if !model.revealed { model.revealCurrent() }
                    else { model.loadCollins() }
                }
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if model.page == "study" || model.page == "search" {
                    if let image = Bundle.main.url(forResource: "EsaiStatusTemplate", withExtension: "pdf")
                        .flatMap(NSImage.init(contentsOf:)) {
                        Image(nsImage: image).resizable().renderingMode(.template)
                            .foregroundStyle(accent).frame(width: 19, height: 19)
                    }
                    Text("esai单词").font(.title3.weight(.semibold))
                    Spacer(minLength: 8)
                    if model.page == "study" {
                        Button {
                            settingsTab = "books"
                            bookTab = "mine"
                            model.page = "settings"
                        } label: {
                            Text(model.bookTitle).font(.caption.weight(.medium)).lineLimit(1)
                                .padding(.horizontal, 9).padding(.vertical, 5)
                                .background(WordSurface.raised, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain).help("选择词书")
                    }
                } else if model.page == "changelog" {
                    Button { model.page = "settings" } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    Text("更新日志").font(.title3.weight(.semibold))
                    Spacer()
                } else {
                    Button { model.page = "study" } label: {
                        Label("返回", systemImage: "chevron.left")
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    Text("设置").font(.title3.weight(.semibold))
                    Spacer()
                }
            }
            if model.page == "study" || model.page == "search" {
                EsaiSearchBar(text: model.searchQuery, focusToken: model.searchFocusToken) { query in
                    model.updateSearchQuery(query)
                } onSubmit: {
                    if let first = model.searchMatches.first { model.selectSearchWord(first) }
                }
            }
            if model.page == "study" && word != nil {
                HStack(spacing: 7) {
                    Text("学习中").font(.caption.weight(.semibold)).foregroundStyle(accent)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(accent.opacity(0.12), in: Capsule())
                    Text("今日 \(model.learnedToday)/\(model.dailyGoal)")
                        .font(.callout.weight(.semibold)).foregroundStyle(accent)
                    Spacer()
                    Text("待复习 \(model.dueCount)").font(.caption).foregroundStyle(.secondary)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(WordSurface.sunken)
                        Capsule().fill(LinearGradient(colors: [accent, accent.opacity(0.65)],
                            startPoint: .leading, endPoint: .trailing))
                            .frame(width: proxy.size.width * min(1, Double(model.learnedToday) / Double(model.dailyGoal)))
                    }
                }
                .frame(height: 4)
            }
        }
    }

    private var study: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.hotKeyMessage.hasPrefix("这些快捷键没能注册") || model.hotKeyMessage.hasPrefix("默认快捷键没能注册") {
                Text(model.hotKeyMessage).font(.caption).foregroundStyle(.orange)
            }
            if let word {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(word.w).font(.system(size: model.panelWordFontSize, weight: .medium))
                            .minimumScaleFactor(0.75).lineLimit(1)
                        Spacer()
                        Button { model.speakCurrent() } label: {
                            Image(systemName: "speaker.wave.2.fill").font(.system(size: 13))
                        }.buttonStyle(.plain).foregroundStyle(accent).help("朗读单词")
                    }
                    if !model.speechMessage.isEmpty {
                        Text(model.speechMessage).font(.caption).foregroundStyle(accent)
                    }
                    HStack(spacing: 8) {
                        Text("英 \(word.uk)  美 \(word.us)")
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if !word.cefr.isEmpty {
                            Text(word.cefr).font(.caption2.weight(.medium)).foregroundStyle(accent)
                        }
                        Spacer(minLength: 8)
                        Button { model.move(-1) } label: {
                            Image(systemName: "chevron.left")
                                .frame(width: 24, height: 24)
                                .background(WordSurface.sunken, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .help("上一词 · \(model.previousShortcut.displayLabel)")
                        Button { model.move(1) } label: {
                            Image(systemName: "chevron.right")
                                .frame(width: 24, height: 24)
                                .background(WordSurface.sunken, in: RoundedRectangle(cornerRadius: 6))
                        }
                        .help("下一词 · \(model.nextShortcut.displayLabel)")
                    }
                    .buttonStyle(.plain)
                }
                .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                .wordCard()

                if !model.revealed {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("先在心里说出它的意思")
                            .font(.headline)
                        Text("像扇贝一样先回忆，再看答案；释义与例句会在揭晓后出现。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("显示释义") { model.revealCurrent() }
                            .buttonStyle(.borderedProminent).frame(maxWidth: .infinity)
                    }
                    .padding(16).frame(maxWidth: .infinity, alignment: .leading)
                    .wordCard(raised: false)
                } else {
                    if model.selectedDictionaryID != "book" {
                        VStack(alignment: .leading, spacing: 9) {
                            HStack {
                                Text(model.dictionaryTitle).font(.headline)
                                Text("本地").font(.caption.weight(.medium)).foregroundStyle(accent)
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(accent.opacity(0.1), in: Capsule())
                                Spacer()
                                Button(model.collinsExpanded ? "收起" : "展开") { model.collinsExpanded.toggle() }
                                    .buttonStyle(.plain).foregroundStyle(accent)
                            }
                            if !model.collinsMessage.isEmpty {
                                Text(model.collinsMessage).font(.caption).foregroundStyle(.secondary)
                            }
                            if model.collinsExpanded {
                                if !model.collinsHTML.isEmpty {
                                    CollinsEntryView(html: model.collinsHTML,
                                        accentHex: AccentRGB(hex: model.accentHex)!.readable(onDark: colorScheme == .dark).hex,
                                        dark: colorScheme == .dark).frame(height: 200)
                                }
                                if !model.definitionText.isEmpty {
                                    Text(model.definitionText).font(.callout).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                        .wordCard(raised: false)
                    }
                    VStack(alignment: .leading, spacing: 14) {
                        if model.selectedDictionaryID == "book" || (!model.collinsMessage.isEmpty && model.collinsHTML.isEmpty && model.definitionText.isEmpty) {
                            HStack {
                                Text("词书释义").font(.headline)
                                Spacer()
                                Text("\(word.senses.count) 条")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            ForEach(Array(word.senses.enumerated()), id: \.offset) { _, sense in
                                VStack(alignment: .leading, spacing: 5) {
                                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                                        Text(sense.pos.isEmpty ? "释义" : sense.pos)
                                            .font(.caption.weight(.semibold)).foregroundStyle(accent)
                                            .frame(width: 34, alignment: .leading)
                                        Text(sense.zh).font(.callout.weight(.medium))
                                    }
                                    if !sense.en.isEmpty {
                                        Text(sense.en).font(.caption).foregroundStyle(.secondary)
                                            .padding(.leading, 42)
                                    }
                                }
                            }
                        }
                        if let example = word.ex.last {
                            WordSurface.hairline.frame(height: 1)
                            Text("语境例句").font(.headline)
                            VStack(alignment: .leading, spacing: 7) {
                                Text(example.en).font(.callout)
                                Text(example.zh).font(.caption).foregroundStyle(.secondary)
                            }
                            .padding(11).frame(maxWidth: .infinity, alignment: .leading)
                            .wordCard(raised: false)
                        }
                        if !word.col.isEmpty {
                            WordSurface.hairline.frame(height: 1)
                            Text("常用搭配").font(.headline)
                            ForEach(word.col.prefix(2), id: \.self) { Text($0).font(.caption) }
                        }
                        if !word.tip.isEmpty {
                            Text(word.tip).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if model.hasDueWords {
                        Image(systemName: "clock.arrow.circlepath").font(.system(size: 32)).foregroundStyle(accent)
                        Text("还有词到了复习时间").font(.title3.weight(.semibold))
                        Text("今天的新词目标不会挡住到期的复习。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("继续复习") { model.continueReviewing() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                        Text("也可以按回车。").font(.caption).foregroundStyle(.secondary)
                    } else if model.hasMoreNewWords {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 32)).foregroundStyle(accent)
                        Text("今日目标已完成 🎉").font(.title3.weight(.semibold))
                        Text("今天的 \(model.dailyGoal) 个新词已经背完。还可以按这本词书现在的顺序，再背 \(model.nextNewBatchCount) 个。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("继续背") { model.continueStudying() }
                            .buttonStyle(.borderedProminent)
                            .keyboardShortcut(.defaultAction)
                        Text("按回车也行。多背的词会计入复习，已经背过的进度不会清掉。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("选择词书") { settingsTab = "books"; bookTab = "mine"; model.page = "settings" }
                            .buttonStyle(.bordered)
                    } else {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 32)).foregroundStyle(accent)
                        Text("这本词书暂时没有要背的词").font(.title3.weight(.semibold))
                        Text("新词已经学完。还没到复习时间的词会按原来的时间回来，也可以换一本词书。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("选择词书") { settingsTab = "books"; bookTab = "mine"; model.page = "settings" }
                            .buttonStyle(.borderedProminent)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 25)
            }
            if !model.exportMessage.isEmpty {
                Text(model.exportMessage).font(.caption).foregroundStyle(accent)
            }
        }
    }

    private var search: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !model.searchWord.isEmpty {
                VStack(alignment: .leading, spacing: 9) {
                    Text(model.searchWord).font(.system(size: model.panelWordFontSize, weight: .medium))
                    if let entry = model.searchEntry, !entry.uk.isEmpty {
                        Text("英 \(entry.uk)  美 \(entry.us)")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    if !model.collinsHTML.isEmpty {
                        CollinsEntryView(html: model.collinsHTML,
                            accentHex: AccentRGB(hex: model.accentHex)!.readable(onDark: colorScheme == .dark).hex,
                            dark: colorScheme == .dark).frame(height: 230)
                    } else if !model.definitionText.isEmpty {
                        Text(model.definitionText).font(.callout).textSelection(.enabled)
                    } else if let entry = model.searchEntry {
                        ForEach(Array(entry.senses.enumerated()), id: \.offset) { _, sense in
                            Text("\(sense.pos) \(sense.zh)").font(.callout).textSelection(.enabled)
                        }
                    } else {
                        Text("当前释义库没有收录这个词。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                .padding(12).frame(maxWidth: .infinity, alignment: .leading)
                .wordCard(raised: false)
            }
            if !model.searchMatches.isEmpty {
                Text(model.searchWord.isEmpty ? "匹配的单词" : "相近词")
                    .font(.headline)
                ForEach(model.searchMatches.filter { $0 != model.searchWord }.prefix(8), id: \.self) { match in
                    Button { model.selectSearchWord(match) } label: {
                        HStack {
                            Text(match).font(.callout)
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(10).wordCard(raised: false)
                    }.buttonStyle(.plain)
                }
            } else if model.searchWord.isEmpty && !model.searchQuery.isEmpty {
                Text("没有找到匹配的词，试试完整拼写。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Text("查词不会改变正在背的单词或复习记录。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var books: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("选择一本开始背；切换后会保留已有的记忆记录。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前在背").font(.caption).foregroundStyle(.secondary)
                    Text(model.bookTitle).font(.callout.weight(.semibold))
                }
                Spacer()
                Text("今天 \(model.learnedToday)/\(model.dailyGoal)")
                    .font(.caption.weight(.medium)).foregroundStyle(accent)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: true)
            WordSegments(selection: $bookTab, options: [
                SegmentChoice(id: "mine", title: "我的词书"),
                SegmentChoice(id: "discover", title: "下载词书")
            ], accent: accent).frame(height: 34)
            if bookTab == "mine" {
                Text("内置词书").font(.headline)
                ForEach(model.books.filter { ["core", "reading", "listening", "speaking"].contains($0.id) }, id: \.id) { book in
                    bookRow(book)
                }
                Text("按雅思学习场景筛选自 Word Atlas；不是雅思官方词表。词书若按级别或话题排列，新词就按这个顺序；整本按字母排的才会自动打乱。每本词书右侧可以改，不改变已有的复习记录。")
                    .font(.caption).foregroundStyle(.secondary)
                let personal = model.books.filter { !["core", "reading", "listening", "speaking"].contains($0.id) }
                if !personal.isEmpty {
                    WordSurface.hairline.frame(height: 1)
                    Text("已下载与导入").font(.headline)
                    ForEach(personal, id: \.id) { book in bookRow(book) }
                }
                WordSurface.hairline.frame(height: 1)
                Button("导入文件词书…") { model.importBook() }
                    .buttonStyle(.bordered)
                Text("支持 CSV / TSV；表头需要 word, meaning。可选 phonetic、example、example_zh。")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.importMessage.isEmpty {
                    Text(model.importMessage).font(.caption).foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text("热门考试").font(.headline)
                    Text("按公开词表整理；并非考试机构官方词表。下载后可离线背诵。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(PopularBook.choices) { choice in
                    HStack(spacing: 10) {
                        Image(systemName: model.downloaded(choice.id) ? "checkmark.circle.fill" : "arrow.down.book.closed")
                            .foregroundStyle(accent).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(choice.title).font(.callout.weight(.semibold))
                            Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button(model.downloaded(choice.id) ? "开始学习" : model.downloadBookID == choice.id ? "下载中" : "下载并开始") {
                            if model.downloaded(choice.id) {
                                model.selectBook(choice.id)
                                model.page = "study"
                            } else { model.downloadBook(choice) }
                        }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(model.downloadBookID != nil)
                    }
                    .padding(11).wordCard(raised: false)
                }
                Link("查看热门考试词表来源 ↗", destination: URL(string: "https://github.com/grhliu/wordtyper-vocabularies")!)
                    .font(.caption)
                WordSurface.hairline.frame(height: 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text("FreeMdict 精选").font(.headline)
                    Text("点击下载并开始，即可自动导入；以后无需联网。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(FreemdictBook.choices) { choice in
                    HStack(spacing: 10) {
                        Image(systemName: model.downloaded(choice.id) ? "checkmark.circle.fill" : "arrow.down.book.closed")
                            .foregroundStyle(accent).frame(width: 22)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(choice.title).font(.callout.weight(.semibold))
                            Text(choice.detail).font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Button(model.downloaded(choice.id) ? "开始学习" : model.downloadBookID == choice.id ? "下载中" : "下载并开始") {
                            if model.downloaded(choice.id) {
                                if model.selectedBookID != choice.id { model.selectBook(choice.id) }
                                model.page = "study"
                            } else { model.downloadBook(choice) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(model.downloadBookID != nil)
                    }
                    .padding(11).wordCard(raised: false)
                }
                if model.downloadBookID != nil { ProgressView().controlSize(.small) }
                if !model.downloadMessage.isEmpty {
                    Text(model.downloadMessage).font(.caption)
                        .foregroundStyle(model.downloadMessage.hasPrefix("下载失败") ? Color.orange : Color.secondary)
                }
                Link("查看 FreeMdict 来源 ↗", destination: URL(string: "https://downloads.freemdict.com/")!)
                    .font(.caption)
            }
        }
    }

    private var dictionaries: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("选择背词时显示的释义。切换释义不会改变词书或学习进度。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("当前释义").font(.caption).foregroundStyle(.secondary)
                    Text(model.dictionaryTitle).font(.callout.weight(.semibold))
                }
                Spacer()
                Image(systemName: "text.book.closed").foregroundStyle(accent)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading).wordCard(raised: true)
            Text("已可使用").font(.headline)
            ForEach([("book", "词书自带释义", "无需下载 · 跟随当前词书"),
                ("collins", "柯林斯 COBUILD", "英汉双解 · 本地词典"),
                ("ecdict.zh", "ECDICT 英汉", "中文释义 · 本地词典"),
                ("ecdict.en", "ECDICT 英英", "英文释义 · 本地词典")], id: \.0) { choice in
                let (id, title, detail) = choice
                if id == "book" || (id == "collins" && model.collinsReady) || (id.hasPrefix("ecdict.") && model.ecdictReady) {
                    Button { model.selectDictionary(id) } label: {
                        HStack(spacing: 10) {
                            Image(systemName: model.selectedDictionaryID == id ? "checkmark.circle.fill" : "text.book.closed")
                                .foregroundStyle(model.selectedDictionaryID == id ? accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title).font(.callout.weight(.semibold))
                                Text(detail).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if model.selectedDictionaryID == id {
                                Text("使用中").font(.caption).foregroundStyle(accent)
                            }
                        }
                        .padding(11).wordCard(raised: model.selectedDictionaryID == id)
                    }.buttonStyle(.plain)
                }
            }
            WordSurface.hairline.frame(height: 1)
            Text("下载更多释义").font(.headline)
            if !model.collinsReady {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.book.closed").foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 5) {
                            Text("柯林斯 COBUILD").font(.callout.weight(.semibold))
                            Text("推荐").font(.caption2.weight(.semibold)).foregroundStyle(accent)
                        }
                        Text("来自 FreeMdict · 约 50 MB · 下载后本机转换")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button(model.downloadDictionaryID == "collins" ? "下载中" : "下载并使用") { model.downloadDictionary("collins") }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(model.downloadDictionaryID != nil)
                }.padding(11).wordCard(raised: false)
            }
            if !model.ecdictReady {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.book.closed").foregroundStyle(accent)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("ECDICT 英汉 + 英英").font(.callout.weight(.semibold))
                        Text("一次下载，两种释义 · 约 66 MB · MIT 开源")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Button(model.downloadDictionaryID == "ecdict" ? "下载中" : "下载") { model.downloadDictionary("ecdict") }
                        .buttonStyle(.bordered).controlSize(.small)
                        .disabled(model.downloadDictionaryID != nil)
                }.padding(11).wordCard(raised: false)
            }
            if model.downloadDictionaryID != nil { ProgressView().controlSize(.small) }
            if !model.dictionaryDownloadMessage.isEmpty {
                Text(model.dictionaryDownloadMessage).font(.caption)
                    .foregroundStyle(model.dictionaryDownloadMessage.hasPrefix("下载失败") ? Color.orange : Color.secondary)
            }
            Link("查看 FreeMdict 来源 ↗", destination: URL(string: "https://downloads.freemdict.com/")!)
                .font(.caption)
            Link("查看 ECDICT 来源 ↗", destination: URL(string: "https://github.com/skywind3000/ECDICT")!)
                .font(.caption)
            DisclosureGroup("本地释义文件") {
                VStack(alignment: .leading, spacing: 8) {
                    Text(model.dictionaryFolderURL.path).font(.caption).foregroundStyle(.tertiary).textSelection(.enabled)
                    Button("在访达中查看") { model.openDictionaryFolder() }.buttonStyle(.bordered)
                }.padding(.top, 8)
            }.font(.callout.weight(.medium))
        }
    }

    private func bookRow(_ book: (id: String, title: String, detail: String, count: Int)) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                if model.selectedBookID != book.id { model.selectBook(book.id) }
                model.page = "study"
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: model.selectedBookID == book.id ? "checkmark.circle.fill" : "book.closed")
                        .foregroundStyle(model.selectedBookID == book.id ? accent : Color.secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(book.title).font(.callout.weight(.semibold))
                        Text(book.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(model.selectedBookID == book.id ? "使用中" : "\(book.count) 词")
                        .font(.caption).foregroundStyle(model.selectedBookID == book.id ? accent : Color.secondary)
                }
            }
            .buttonStyle(.plain)
            Picker("出词顺序", selection: Binding(
                get: { model.orderMode(for: book.id) },
                set: { model.setOrderMode($0, for: book.id) }
            )) {
                Text("按词书顺序").tag(BookOrderMode.source)
                Text("打乱顺序").tag(BookOrderMode.shuffle)
            }
            .pickerStyle(.menu)
            .labelsHidden()
            .fixedSize()
            .accessibilityLabel("\(book.title)的出词顺序")
        }
        .padding(11).wordCard(raised: model.selectedBookID == book.id)
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(
            model.selectedBookID == book.id ? accent.opacity(0.35) : Color.clear, lineWidth: 1))
    }

    private var settingsTabs: some View {
        WordSegments(selection: $settingsTab, options: [
            SegmentChoice(id: "books", title: "词书"),
            SegmentChoice(id: "dictionaries", title: "释义"),
            SegmentChoice(id: "learning", title: "学习"),
            SegmentChoice(id: "shortcuts", title: "快捷键"),
            SegmentChoice(id: "appearance", title: "外观"),
            SegmentChoice(id: "general", title: "通用")
        ], accent: accent)
    }

    private var settingsContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Group {
                if settingsTab == "books" { books }
                else if settingsTab == "dictionaries" { dictionaries }
                else if settingsTab == "appearance" { appearanceSettings }
                else if settingsTab == "learning" { learningSettings }
                else if settingsTab == "shortcuts" { shortcutSettings }
                else { generalSettings }
            }.animation(nil, value: settingsTab)
        }
        .onAppear { customHex = model.accentHex }
        .onChange(of: model.accentHex) { customHex = $0 }
    }

    private var appearanceSettings: some View {
        VStack(alignment: .leading, spacing: 17) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("状态栏文字").font(.headline)
                    Spacer()
                    Button("恢复默认") { model.statusFontSize = 14 }
                        .font(.caption).buttonStyle(.plain).foregroundStyle(accent)
                        .disabled(model.statusFontSize == 14)
                }
                HStack {
                    Text("字号").font(.callout).frame(width: 38, alignment: .leading)
                    Slider(value: $model.statusFontSize, in: 9...18, step: 0.5)
                        .accessibilityLabel("状态栏字号")
                    Text(String(format: "%.1f pt", model.statusFontSize))
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }
                Text("即时应用到菜单栏单词；较长的单词会按需加宽。按住释义快捷键时，会在当前状态栏宽度内尽量显示完整词义，放不下才省略。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: false)
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("面板单词").font(.headline)
                    Spacer()
                    Button("恢复默认") { model.panelWordFontSize = 14 }
                        .font(.caption).buttonStyle(.plain).foregroundStyle(accent)
                        .disabled(model.panelWordFontSize == 14)
                }
                HStack {
                    Text("字号").font(.callout).frame(width: 38, alignment: .leading)
                    Slider(value: $model.panelWordFontSize, in: 12...30, step: 1)
                        .accessibilityLabel("面板单词字号")
                    Text(String(format: "%.0f pt", model.panelWordFontSize))
                        .font(.system(.caption, design: .monospaced))
                        .frame(width: 48, alignment: .trailing)
                }
                Text("调整面板里英文单词的大小；长词会自动缩小以适应词卡。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: false)
            WordSurface.hairline.frame(height: 1)
            VStack(alignment: .leading, spacing: 9) {
                Text("外观模式").font(.headline)
                WordSegments(selection: $model.appearanceMode, options: [
                    SegmentChoice(id: "system", title: "跟随系统"),
                    SegmentChoice(id: "light", title: "浅色"),
                    SegmentChoice(id: "dark", title: "深色")
                ], accent: accent)
            }
            VStack(alignment: .leading, spacing: 7) {
                Toggle("透明玻璃背景", isOn: $model.glassBackground)
                    .toggleStyle(.switch).controlSize(.mini).tint(accent).font(.callout.weight(.medium))
                Text("开启时透出桌面背景；关闭后使用实色面板。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: false)
            WordSurface.hairline.frame(height: 1)
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("强调色").font(.headline)
                    Text("选择经典颜色，或调出属于你的 esai。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 6), spacing: 8) {
                    ForEach(AccentPreset.choices) { preset in
                        Button { model.setAccent(preset.hex); customHex = model.accentHex; hexError = false } label: {
                            VStack(spacing: 6) {
                                let color = AccentRGB(hex: preset.hex)!
                                Circle().fill(Color(red: color.red, green: color.green, blue: color.blue))
                                    .frame(width: 29, height: 29)
                                    .overlay {
                                        if model.accentHex == preset.hex {
                                            Image(systemName: "checkmark").font(.system(size: 12, weight: .bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                                    .padding(3)
                                    .overlay(Circle().strokeBorder(model.accentHex == preset.hex ? accent : Color.clear, lineWidth: 1.5))
                                Text(preset.name).font(.system(size: 10)).foregroundStyle(.secondary).lineLimit(1)
                            }.frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain).help(preset.name).accessibilityLabel(preset.name)
                    }
                }
                HStack(spacing: 8) {
                    ColorPicker("自定义颜色", selection: Binding(get: { model.selectedAccent }, set: {
                        model.setAccentColor($0); hexError = false
                    }), supportsOpacity: false)
                        .font(.caption)
                    Spacer(minLength: 0)
                    TextField("#RRGGBB", text: $customHex)
                        .font(.system(size: 11, design: .monospaced))
                        .textFieldStyle(.roundedBorder).frame(width: 90)
                        .onSubmit { applyCustomHex() }
                    Button("应用") { applyCustomHex() }.buttonStyle(.bordered)
                }
                if hexError { Text("请输入六位 HEX 色值，例如 #2878ED。").font(.caption).foregroundStyle(.red) }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Label("强调色预览", systemImage: "checkmark.circle.fill")
                            .font(.callout.weight(.semibold)).foregroundStyle(accent)
                        Spacer()
                        Text("已启用").font(.caption.weight(.medium)).foregroundStyle(accent)
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(accent.opacity(0.12), in: Capsule())
                    }
                    Capsule().fill(accent).frame(height: 5)
                    Text("实时应用并保存；浅色和深色模式自动调整可读性。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(12).wordCard(raised: false)
            }
        }
    }

    private func applyCustomHex() {
        guard AccentRGB(hex: customHex) != nil else { hexError = true; return }
        model.setAccent(customHex)
        customHex = model.accentHex
        hexError = false
    }

    private var learningSettings: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                Text("学习计划").font(.headline)
                Stepper("每天新词 \(model.dailyGoal) 个", value: $model.dailyGoal, in: 1...50)
                Toggle("先回忆再看答案", isOn: $model.recallFirst)
                    .toggleStyle(.switch).controlSize(.mini)
                Picker("自动换词", selection: $model.autoMinutes) {
                    Text("关闭").tag(0)
                    Text("15 分钟").tag(15)
                    Text("30 分钟").tag(30)
                    Text("60 分钟").tag(60)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: false)
            Text("切词不计为学会；按“忘了 / 模糊 / 认识”才会安排复习。每天的新词个数是目标，背完后可以在学习页按「继续背」再来一组。新词默认沿用词书原来的顺序。整本按字母排列时才会自动打乱，避免新词全是 a 开头；可在「设置 → 词书」里改回。已经记过的词仍按原来的复习时间回来。到期的复习不受这个个数限制。")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 10) {
                Text("带给 AI 辅导").font(.headline)
                Text("把当前词书的进度、近两周学过的词和容易忘的词写成一份 Markdown。文件开头已经写好测验、阅读、完形填空、造句和间隔复习的用法，整份发给 ChatGPT、Claude 等即可。")
                    .font(.caption).foregroundStyle(.secondary)
                HStack(spacing: 8) {
                    Button("保存为 Markdown…") { model.saveLearningExport() }
                        .buttonStyle(.borderedProminent)
                    Button("复制到剪贴板") { model.copyLearningExport() }
                        .buttonStyle(.bordered)
                }
                if !model.exportMessage.isEmpty {
                    Text(model.exportMessage).font(.caption).foregroundStyle(accent)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .wordCard(raised: false)
        }
    }

    private var shortcutSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("快捷键").font(.headline)
                Spacer()
                Button("恢复默认快捷键") { model.resetShortcuts() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(model.shortcutsAreDefault)
            }
            Text("切换与查看").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ShortcutRow(title: "显示中文", shortcut: model.meaningShortcut, isDefault: model.meaningShortcut.matches(.meaning)) { model.setShortcut($0, action: 3) } onReset: { model.resetShortcut(action: 3) }
            ShortcutRow(title: "上一词", shortcut: model.previousShortcut, isDefault: model.previousShortcut.matches(.previous)) { model.setShortcut($0, action: 2) } onReset: { model.resetShortcut(action: 2) }
            ShortcutRow(title: "下一词", shortcut: model.nextShortcut, isDefault: model.nextShortcut.matches(.next)) { model.setShortcut($0, action: 1) } onReset: { model.resetShortcut(action: 1) }
            WordSurface.hairline.frame(height: 1)
            Text("给当前单词评分").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ShortcutRow(title: "忘了", shortcut: model.forgotShortcut, isDefault: model.forgotShortcut.matches(.forgot)) { model.setShortcut($0, action: 4) } onReset: { model.resetShortcut(action: 4) }
            ShortcutRow(title: "模糊", shortcut: model.uncertainShortcut, isDefault: model.uncertainShortcut.matches(.uncertain)) { model.setShortcut($0, action: 5) } onReset: { model.resetShortcut(action: 5) }
            ShortcutRow(title: "认识", shortcut: model.knownShortcut, isDefault: model.knownShortcut.matches(.known)) { model.setShortcut($0, action: 6) } onReset: { model.resetShortcut(action: 6) }
            if !model.hotKeyMessage.isEmpty { Text(model.hotKeyMessage).font(.caption).foregroundStyle(.orange) }
            Text("不必打开面板，评分快捷键会对当前状态栏单词生效。点击对应按钮再按新组合；须包含 Option、Control 或 Command。")
                .font(.caption).foregroundStyle(.secondary)
            Text("默认是 Option + 1 显示中文，Option + 2 上一词，Option + 3 下一词，Option + Q 忘了，Option + W 模糊，Option + E 认识。面板打开且没有在输入时，也可以直接按 1、2、3、Q、W、E。显示中文在没开面板时仍是按住才在状态栏露出中文。改过之后，可以按「恢复默认快捷键」改回去。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var generalSettings: some View {
        VStack(alignment: .leading, spacing: 18) {
            UpdateControls(service: model.updates)
            Button("更新日志") { model.page = "changelog" }
                .buttonStyle(.bordered)
            Button("重新查看引导") { model.replayOnboarding() }
                .buttonStyle(.bordered)
        }
    }

    private var whatsNewBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本版更新 \(model.appVersion)").font(.callout.weight(.semibold))
                Spacer()
                Button("知道了") { model.dismissWhatsNew() }
                    .buttonStyle(.bordered).controlSize(.small)
            }
            ForEach(Array(model.whatsNewLines.prefix(3).enumerated()), id: \.offset) { _, line in
                Text("· \(line)").font(.caption).foregroundStyle(.secondary)
            }
            Button("查看更新日志") {
                model.dismissWhatsNew()
                model.page = "changelog"
            }
            .buttonStyle(.plain).font(.caption).foregroundStyle(accent)
        }
        .padding(12).wordCard(raised: false)
    }

    private func coachTipBanner(_ tip: CoachTip) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Text(tip.line).font(.callout)
            Spacer(minLength: 8)
            Button("知道了") { model.dismissCoachTip() }
                .buttonStyle(.bordered).controlSize(.small)
        }
        .padding(12).wordCard(raised: false)
    }

    private var changelogPage: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.releaseNotes.isEmpty {
                Text("还没有更新说明。").foregroundStyle(.secondary)
            }
            ForEach(Array(model.releaseNotes.enumerated()), id: \.offset) { _, release in
                VStack(alignment: .leading, spacing: 6) {
                    Text(release.version).font(.headline)
                    ForEach(Array(release.lines.enumerated()), id: \.offset) { _, line in
                        Text("· \(line)").font(.callout)
                    }
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            if model.page == "study" {
                WordFooterAction(title: "设置", symbol: "slider.horizontal.3", destructive: false) {
                    model.page = "settings"
                }
                WordFooterAction(title: "导出", symbol: "square.and.arrow.up", destructive: false) {
                    showExportChoices = true
                }
            } else if model.page == "search" {
                WordFooterAction(title: "返回背词", symbol: "chevron.left", destructive: false) {
                    model.updateSearchQuery("")
                }
            } else {
                Text("esai单词").foregroundStyle(.tertiary)
            }
            Spacer()
            WordFooterAction(title: "退出", symbol: "power", destructive: true) {
                NSApp.terminate(nil)
            }
        }
    }
}

@MainActor final class WordbarDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSWindowDelegate {
    private let model = WordModel()
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var hotKeyHandler: EventHandlerRef?
    private var nextHotKey: EventHotKeyRef?
    private var previousHotKey: EventHotKeyRef?
    private var meaningHotKey: EventHotKeyRef?
    private var forgotHotKey: EventHotKeyRef?
    private var uncertainHotKey: EventHotKeyRef?
    private var knownHotKey: EventHotKeyRef?
    private var showingStatusMeaning = false
    private var statusFeedbackTitle: String?
    private var statusFeedbackTimer: Timer?
    private var timer: Timer?
    private var dayTimer: Timer?
    private var previewWindow: NSWindow?
    private var onboardingWindow: NSWindow?
    private var onboardingMonitor: Any?
    private var onboardingSnapshot = false
    private var localPanelMonitor: Any?
    private var globalPanelMonitor: Any?
    private var panelResignObserver: NSObjectProtocol?

    func applicationDidFinishLaunching(_ notification: Notification) {
        model.onWordChange = { [weak self] in
            guard let self else { return }
            self.clearGradeFeedback()
            self.updateStatus()
            if (self.model.forceReveal || !self.model.recallFirst),
               (self.previewWindow != nil || self.popover.isShown),
               self.model.page == "study", !self.model.revealed {
                self.model.revealCurrent()
            }
        }
        let snapshotPath = CommandLine.arguments.first(where: { $0.hasPrefix("--snapshot=") })
            .map { String($0.split(separator: "=", maxSplits: 1).last ?? "") }
        if CommandLine.arguments.contains("--preview") || snapshotPath != nil {
            model.forceReveal = true
            if let appearance = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-appearance=") })
                .map({ String($0.split(separator: "=", maxSplits: 1).last ?? "") }) {
                model.persistAppearance = false
                model.appearanceMode = appearance
            }
            if snapshotPath == nil {
                NSApp.setActivationPolicy(.regular)
            } else {
                NSApp.setActivationPolicy(.accessory)
            }
            applyAppearance()
            model.revealCurrent()
            if CommandLine.arguments.contains(where: { $0.hasPrefix("--preview-settings=") }) { model.page = "settings" }
            if let query = CommandLine.arguments.first(where: { $0.hasPrefix("--preview-search=") })?.split(separator: "=", maxSplits: 1).last {
                model.searchQuery = String(query)
                model.refreshSearch()
                model.page = "search"
            }
            if let snapshotPath, !snapshotPath.isEmpty {
                openSnapshotWindow(path: snapshotPath)
            } else {
                let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 400, height: 560),
                    styleMask: [.titled, .closable, .miniaturizable], backing: .buffered, defer: false)
                window.title = "esai单词 — 预览"
                window.appearance = NSApp.appearance
                window.contentViewController = WordPanelHostController(model: model)
                model.onAppearanceChange = { [weak self] in self?.applyAppearance() }
                window.makeKeyAndOrderFront(nil)
                previewWindow = window
            }
            return
        }
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: 150)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(togglePopover)
        statusItem.button?.image = nil
        statusItem.button?.imagePosition = .noImage
        statusItem.button?.alignment = .left
        statusItem.button?.font = NSFont.systemFont(ofSize: CGFloat(model.statusFontSize), weight: .medium)
        statusItem.button?.cell?.lineBreakMode = .byTruncatingTail
        popover.contentSize = NSSize(width: 400, height: 560)
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.delegate = self
        popover.contentViewController = WordPanelHostController(model: model)
        model.updates.willPresentUpdate = { [weak self] in
            self?.stopPanelMonitors()
            self?.popover.performClose(nil)
        }
        model.updates.start()
        model.onTimerChange = { [weak self] in self?.scheduleTimer() }
        model.onAppearanceChange = { [weak self] in self?.applyAppearance() }
        model.onHotKeyChange = { [weak self] in self?.registerHotKeys() ?? false }
        model.onStatusFontChange = { [weak self] in self?.applyStatusFont() }
        model.onGrade = { [weak self] quality in self?.showGradeFeedback(quality) }
        model.onPresentOnboarding = { [weak self] in self?.presentOnboarding() }
        model.onDismissOnboarding = { [weak self] in self?.closeOnboarding() }
        applyAppearance()
        updateStatus()
        scheduleTimer()
        scheduleNextDay()
        let types = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        let handlerStatus = types.withUnsafeBufferPointer { eventTypes in
            InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let userData else { return noErr }
            var identifier = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
            let owner = Unmanaged<WordbarDelegate>.fromOpaque(userData).takeUnretainedValue()
            let released = GetEventKind(event) == UInt32(kEventHotKeyReleased)
            if CommandLine.arguments.contains("--hotkey-observe") && identifier.id == 3 {
                print("MEANING_EVENT \(released ? "released" : "pressed")")
                fflush(stdout)
            }
            Task { @MainActor in
                if identifier.id == 3 {
                    if !released { owner.model.revealCurrent() }
                    owner.showingStatusMeaning = !released
                    owner.updateStatus()
                } else if !released {
                    switch identifier.id {
                    case 1: owner.model.move(1)
                    case 2: owner.model.move(-1)
                    case 4...6:
                        if GradeHotKeyPolicy.shouldApply(hasCurrentWord: owner.model.current != nil) {
                            owner.model.grade(Int(identifier.id - 4))
                        }
                    default: break
                    }
                }
            }
            return noErr
            }, eventTypes.count, eventTypes.baseAddress, Unmanaged.passUnretained(self).toOpaque(), &hotKeyHandler)
        }
        if handlerStatus != noErr { model.hotKeyMessage = "无法监听全局快捷键（\(handlerStatus)）。请到「设置 → 快捷键」查看。" }
        if !registerHotKeys(), model.hotKeyMessage.isEmpty {
            model.hotKeyMessage = "快捷键注册失败，请到「设置 → 快捷键」换一个。"
        }
        if CommandLine.arguments.contains("--hotkey-check") {
            print("HOTKEY_CHECK next=\(model.nextShortcut.displayLabel) previous=\(model.previousShortcut.displayLabel) meaning=\(model.meaningShortcut.displayLabel) forgot=\(model.forgotShortcut.displayLabel) uncertain=\(model.uncertainShortcut.displayLabel) known=\(model.knownShortcut.displayLabel) registered=\(model.hotKeyMessage.isEmpty)")
            exit(model.hotKeyMessage.isEmpty ? 0 : 2)
        }
        if CommandLine.arguments.contains("--meaning-check") {
            let english = statusItem.button?.title ?? ""
            let englishWidth = statusItem.length
            showingStatusMeaning = true
            updateStatus()
            let chinese = statusItem.button?.title ?? ""
            let chineseWidth = statusItem.length
            showingStatusMeaning = false
            updateStatus()
            let restored = statusItem.button?.title == english
            model.move(1)
            let nextWidth = statusItem.length
            print("MEANING_CHECK english=\(english) held=\(chinese) released=\(restored) widths=\(englishWidth),\(chineseWidth),\(nextWidth) flower=\(statusItem.button?.image != nil)")
            exit(english != chinese && restored && statusItem.button?.image == nil
                && englishWidth == chineseWidth && chineseWidth == nextWidth ? 0 : 2)
        }
        if CommandLine.arguments.contains("--focus-check") || CommandLine.arguments.contains("--search-focus-check") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                self?.togglePopover()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    let active = NSApp.isActive
                    let key = self?.popover.contentViewController?.view.window?.isKeyWindow == true
                    let shown = self?.popover.isShown == true
                    let revealed = self?.model.revealed == true
                    let responder = self?.popover.contentViewController?.view.window?.firstResponder
                    let searchFocused = responder is NSTextView
                    let recall = self?.model.recallFirst == true && self?.model.forceReveal != true
                    print("FOCUS_CHECK active=\(active) key=\(key) shown=\(shown) revealed=\(revealed) search=\(searchFocused) responder=\(responder.map { String(describing: type(of: $0)) } ?? "none")")
                    exit(active && key && shown && revealed == !recall
                        && (!CommandLine.arguments.contains("--search-focus-check") || searchFocused) ? 0 : 2)
                }
            }
        } else if CommandLine.arguments.contains("--show-panel") {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.togglePopover() }
        } else if let shot = Self.onboardingShot() {
            model.onboardingStep = shot.screen
            model.onboardingVisible = true
            presentOnboarding(snapshotPath: shot.path)
        } else if model.shouldShowOnboarding {
            model.onboardingVisible = true
            presentOnboarding()
        }
    }

    private static func onboardingShot() -> (screen: Int, path: String)? {
        guard let index = CommandLine.arguments.firstIndex(of: "--onboarding-shot"),
              CommandLine.arguments.count > index + 2,
              let screen = Int(CommandLine.arguments[index + 1]),
              (1...3).contains(screen) else { return nil }
        return (screen, CommandLine.arguments[index + 2])
    }

    private func presentOnboarding(snapshotPath: String? = nil) {
        onboardingSnapshot = snapshotPath != nil
        let window = onboardingWindow ?? NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 540),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered, defer: false)
        window.title = "新手引导"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = .windowBackgroundColor
        window.level = .floating
        window.delegate = self
        window.contentViewController = NSHostingController(rootView: OnboardingView(model: model))
        window.center()
        onboardingWindow = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        if onboardingMonitor == nil {
            onboardingMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, self.onboardingWindow?.isKeyWindow == true, self.model.onboardingStep == 2 else { return event }
                if !event.isARepeat { self.handleOnboardingKey(event) }
                return nil
            }
        }
        guard let snapshotPath else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            guard let self else { return }
            WordbarDelegate.writeSnapshot(of: window, to: snapshotPath)
            let renderer = ImageRenderer(content: OnboardingView(model: self.model).frame(width: 420, height: 540))
            renderer.scale = 2
            if let image = renderer.nsImage, let tiff = image.tiffRepresentation,
               let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: snapshotPath + ".render.png"))
                print("ONBOARDING_RENDER \(snapshotPath).render.png")
            }
            NSApp.terminate(nil)
        }
    }

    private func closeOnboarding() {
        if let onboardingMonitor {
            NSEvent.removeMonitor(onboardingMonitor)
            self.onboardingMonitor = nil
        }
        let window = onboardingWindow
        onboardingWindow = nil
        window?.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, window === onboardingWindow else { return }
        if onboardingSnapshot { return }
        onboardingWindow = nil
        if let onboardingMonitor {
            NSEvent.removeMonitor(onboardingMonitor)
            self.onboardingMonitor = nil
        }
        model.finishOnboarding()
    }

    private func handleOnboardingKey(_ event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let plainOrOption = mods.isEmpty || mods == .option
        guard plainOrOption else { model.practice(.wrong); return }
        switch Int(event.keyCode) {
        case kVK_ANSI_1: model.practice(.reveal)
        case kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_E: model.practice(.grade)
        default: model.practice(.wrong)
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        timer?.invalidate()
        dayTimer?.invalidate()
        stopPanelMonitors()
        if let nextHotKey { UnregisterEventHotKey(nextHotKey) }
        if let previousHotKey { UnregisterEventHotKey(previousHotKey) }
        if let meaningHotKey { UnregisterEventHotKey(meaningHotKey) }
        if let forgotHotKey { UnregisterEventHotKey(forgotHotKey) }
        if let uncertainHotKey { UnregisterEventHotKey(uncertainHotKey) }
        if let knownHotKey { UnregisterEventHotKey(knownHotKey) }
        if let hotKeyHandler { RemoveEventHandler(hotKeyHandler) }
    }

    private func updateStatus() {
        guard let statusItem, let button = statusItem.button else { return }
        let font = StatusItemLayout.font(size: model.statusFontSize)
        button.font = font
        let wordTitle = model.current.map { StatusItemLayout.titlePrefix + $0.w } ?? (StatusItemLayout.titlePrefix + "今日完成")
        let length = StatusItemLayout.itemLength(forTitle: wordTitle, font: font)
        statusItem.length = length
        if let feedback = statusFeedbackTitle {
            button.title = StatusItemLayout.fittingTitle(feedback, itemLength: length, font: font)
        } else if showingStatusMeaning, let word = model.current {
            let meaning = StatusItemLayout.meaningSource(senses: word.senses)
            button.title = meaning.isEmpty ? wordTitle : StatusItemLayout.fittingTitle(meaning, itemLength: length, font: font)
        } else {
            button.title = wordTitle
        }
        button.toolTip = model.current.map { "\($0.w) · \($0.senses.first?.zh ?? "") · \(model.bookTitle)" }
            ?? (model.hasMoreNewWords ? "今日目标已完成，打开面板可以继续背" : "今天没有待背的词")
    }

    private func showGradeFeedback(_ quality: Int) {
        statusFeedbackTimer?.invalidate()
        statusFeedbackTitle = GradeHotKeyPolicy.statusFeedback(forQuality: quality)
        updateStatus()
        statusFeedbackTimer = Timer.scheduledTimer(withTimeInterval: 0.9, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.clearGradeFeedback()
                self?.updateStatus()
            }
        }
    }

    private func clearGradeFeedback() {
        statusFeedbackTimer?.invalidate()
        statusFeedbackTimer = nil
        statusFeedbackTitle = nil
    }

    private func applyStatusFont() {
        statusItem.button?.font = NSFont.systemFont(ofSize: CGFloat(model.statusFontSize), weight: .medium)
        updateStatus()
    }

    private func registerHotKeys() -> Bool {
        showingStatusMeaning = false
        updateStatus()
        if let nextHotKey { UnregisterEventHotKey(nextHotKey); self.nextHotKey = nil }
        if let previousHotKey { UnregisterEventHotKey(previousHotKey); self.previousHotKey = nil }
        if let meaningHotKey { UnregisterEventHotKey(meaningHotKey); self.meaningHotKey = nil }
        if let forgotHotKey { UnregisterEventHotKey(forgotHotKey); self.forgotHotKey = nil }
        if let uncertainHotKey { UnregisterEventHotKey(uncertainHotKey); self.uncertainHotKey = nil }
        if let knownHotKey { UnregisterEventHotKey(knownHotKey); self.knownHotKey = nil }
        let nextStatus = RegisterEventHotKey(model.nextShortcut.code, model.nextShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 1), GetApplicationEventTarget(), 0, &nextHotKey)
        let previousStatus = RegisterEventHotKey(model.previousShortcut.code, model.previousShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 2), GetApplicationEventTarget(), 0, &previousHotKey)
        let meaningStatus = RegisterEventHotKey(model.meaningShortcut.code, model.meaningShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 3), GetApplicationEventTarget(), 0, &meaningHotKey)
        let forgotStatus = RegisterEventHotKey(model.forgotShortcut.code, model.forgotShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 4), GetApplicationEventTarget(), 0, &forgotHotKey)
        let uncertainStatus = RegisterEventHotKey(model.uncertainShortcut.code, model.uncertainShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 5), GetApplicationEventTarget(), 0, &uncertainHotKey)
        let knownStatus = RegisterEventHotKey(model.knownShortcut.code, model.knownShortcut.modifiers,
            EventHotKeyID(signature: 0x45534149, id: 6), GetApplicationEventTarget(), 0, &knownHotKey)
        let attempts = [
            ("下一词 \(model.nextShortcut.displayLabel)", nextStatus),
            ("上一词 \(model.previousShortcut.displayLabel)", previousStatus),
            ("显示中文 \(model.meaningShortcut.displayLabel)", meaningStatus),
            ("忘了 \(model.forgotShortcut.displayLabel)", forgotStatus),
            ("模糊 \(model.uncertainShortcut.displayLabel)", uncertainStatus),
            ("认识 \(model.knownShortcut.displayLabel)", knownStatus)
        ]
        let failed = attempts.filter { $0.1 != noErr }.map(\.0)
        if !failed.isEmpty {
            if let nextHotKey { UnregisterEventHotKey(nextHotKey); self.nextHotKey = nil }
            if let previousHotKey { UnregisterEventHotKey(previousHotKey); self.previousHotKey = nil }
            if let meaningHotKey { UnregisterEventHotKey(meaningHotKey); self.meaningHotKey = nil }
            if let forgotHotKey { UnregisterEventHotKey(forgotHotKey); self.forgotHotKey = nil }
            if let uncertainHotKey { UnregisterEventHotKey(uncertainHotKey); self.uncertainHotKey = nil }
            if let knownHotKey { UnregisterEventHotKey(knownHotKey); self.knownHotKey = nil }
            model.hotKeyMessage = "这些快捷键没能注册，可能被其他应用占用：\(failed.joined(separator: "、"))。请到「设置 → 快捷键」换一个。"
            return false
        }
        if model.hotKeyMessage.hasPrefix("这些快捷键没能注册") { model.hotKeyMessage = "" }
        return true
    }

    private func openSnapshotWindow(path: String) {
        let window = NSWindow(contentRect: NSRect(x: -2800, y: -2800, width: 400, height: 560),
            styleMask: [.borderless, .fullSizeContentView], backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = .statusBar
        window.collectionBehavior = [.stationary, .ignoresCycle, .transient, .canJoinAllSpaces]
        window.isReleasedWhenClosed = false
        window.appearance = NSApp.appearance
        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: NSSize(width: 400, height: 560)))
        effect.material = .popover
        effect.blendingMode = .behindWindow
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        let host = WordPanelHostController(model: model)
        host.view.frame = effect.bounds
        host.view.autoresizingMask = [.width, .height]
        effect.addSubview(host.view)
        window.contentView = effect
        window.orderFrontRegardless()
        previewWindow = window
        model.onAppearanceChange = { [weak self] in self?.applyAppearance() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.9) {
            WordbarDelegate.writeSnapshot(of: window, to: path)
            NSApp.terminate(nil)
        }
    }

    static func writeSnapshot(of window: NSWindow, to path: String) {
        let url = URL(fileURLWithPath: path)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let image = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber),
            [.boundsIgnoreFraming, .bestResolution])
        guard let image,
              let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            FileHandle.standardError.write(Data("SNAPSHOT_FAIL \(path)\n".utf8))
            return
        }
        CGImageDestinationAddImage(destination, image, nil)
        if CGImageDestinationFinalize(destination) {
            print("SNAPSHOT_OK \(path) \(image.width)x\(image.height)")
        } else {
            FileHandle.standardError.write(Data("SNAPSHOT_FAIL write \(path)\n".utf8))
        }
    }

    private func applyAppearance() {
        let appearance: NSAppearance?
        switch model.appearanceMode {
        case "dark": appearance = NSAppearance(named: .darkAqua)
        case "light": appearance = NSAppearance(named: .aqua)
        default: appearance = nil
        }
        NSApp.appearance = appearance
        popover.appearance = appearance
        if popover.contentViewController?.isViewLoaded == true {
            popover.contentViewController?.view.appearance = appearance
            popover.contentViewController?.view.window?.appearance = appearance
        }
        previewWindow?.appearance = appearance
    }

    private func scheduleTimer() {
        timer?.invalidate()
        guard model.autoMinutes > 0 else { return }
        timer = Timer.scheduledTimer(withTimeInterval: TimeInterval(model.autoMinutes * 60), repeats: true) { [weak self] _ in
            Task { @MainActor in self?.model.move(1) }
        }
    }

    private func scheduleNextDay() {
        dayTimer?.invalidate()
        guard let next = Calendar.current.date(byAdding: .day, value: 1,
            to: Calendar.current.startOfDay(for: .now)) else { return }
        dayTimer = Timer.scheduledTimer(withTimeInterval: max(1, next.timeIntervalSinceNow), repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.model.refreshDay()
                self?.scheduleNextDay()
            }
        }
    }

    @objc private func togglePopover() {
        guard let button = statusItem.button else { return }
        if popover.isShown { popover.performClose(nil) }
        else {
            applyAppearance()
            model.updateSearchQuery("")
            model.page = "study"
            if model.recallFirst && !model.forceReveal { model.revealed = false }
            else { model.revealCurrent() }
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
            focusPanel()
            DispatchQueue.main.async { [weak self] in
                self?.focusPanel()
                self?.model.searchFocusToken += 1
            }
        }
    }

    private func focusPanel() {
        guard popover.isShown, let window = popover.contentViewController?.view.window else { return }
        window.makeKey()
        window.orderFront(nil)
    }

    func popoverDidShow(_ notification: Notification) {
        focusPanel()
        stopPanelMonitors()
        localPanelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .keyDown]) { [weak self] event in
            guard let self, self.popover.isShown else { return event }
            if event.type == .keyDown {
                if event.keyCode == 36 || event.keyCode == 76 {
                    if PanelKeyPolicy.shouldContinueOnReturn(page: self.model.page,
                        hasCurrentWord: self.model.current != nil,
                        searchQueryEmpty: self.model.searchQuery.isEmpty,
                        hasMarkedText: self.fieldEditorHasMarkedText()) {
                        if self.model.hasDueWords {
                            self.model.continueReviewing()
                            return nil
                        }
                        if self.model.hasMoreNewWords {
                            self.model.continueStudying()
                            return nil
                        }
                    }
                }
                if let action = PanelKeyPolicy.studyKeyAction(keyCode: event.keyCode,
                    modifierFlags: event.modifierFlags,
                    textFieldFocused: self.isEditingSearchField() || self.isCapturingHotKey(),
                    hasMarkedText: self.fieldEditorHasMarkedText()) {
                    if !event.isARepeat {
                        switch action {
                        case .revealMeaning: self.model.revealCurrent()
                        case .previous: self.model.move(-1)
                        case .next: self.model.move(1)
                        case .grade(let quality):
                            if GradeHotKeyPolicy.shouldApply(hasCurrentWord: self.model.current != nil) {
                                self.model.grade(quality)
                            }
                        }
                    }
                    return nil
                }
                if event.keyCode == 53 {
                    switch PanelKeyPolicy.escapeAction(hasMarkedText: self.fieldEditorHasMarkedText(),
                        searchFieldFocused: self.isEditingSearchField(),
                        queryIsEmpty: self.model.searchQuery.isEmpty) {
                    case .passThrough:
                        return event
                    case .clearQuery:
                        self.model.updateSearchQuery("")
                        return nil
                    case .resignFocus:
                        self.popover.contentViewController?.view.window?.makeFirstResponder(nil)
                        return nil
                    case .closePanel:
                        self.popover.performClose(nil)
                        return nil
                    }
                }
                if ["study", "search"].contains(self.model.page),
                   event.modifierFlags.intersection([.command, .control, .option]).isEmpty,
                   PanelKeyPolicy.shouldHijackTypedCharacter(hasMarkedText: self.fieldEditorHasMarkedText(),
                       textFieldFocused: self.isEditingSearchField()) {
                    if event.keyCode == 51 {
                        self.model.updateSearchQuery(String(self.model.searchQuery.dropLast()))
                        return nil
                    }
                    if let character = event.charactersIgnoringModifiers,
                       character.count == 1,
                       character.unicodeScalars.allSatisfy({ CharacterSet.letters.contains($0) || $0 == "-" || $0 == "'" }) {
                        self.model.updateSearchQuery(self.model.searchQuery + character.lowercased())
                        self.model.searchFocusToken += 1
                        return nil
                    }
                }
                return event
            }
            guard let window = self.popover.contentViewController?.view.window else { return event }
            if event.window === window || event.window === self.statusItem.button?.window || event.window?.sheetParent === window {
                return event
            }
            if let other = event.window, other is NSPanel || other.level > .normal { return event }
            self.popover.performClose(nil)
            return event
        }
        globalPanelMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.performClose(nil)
        }
        panelResignObserver = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
            object: NSApp, queue: .main) { [weak self] _ in self?.popover.performClose(nil) }
    }

    func popoverDidClose(_ notification: Notification) { stopPanelMonitors() }

    private func fieldEditorHasMarkedText() -> Bool {
        (popover.contentViewController?.view.window?.firstResponder as? NSTextView)?.hasMarkedText()
            ?? (NSApp.keyWindow?.firstResponder as? NSTextView)?.hasMarkedText()
            ?? false
    }

    private func isEditingSearchField() -> Bool {
        let responder = popover.contentViewController?.view.window?.firstResponder
            ?? NSApp.keyWindow?.firstResponder
        return responder is NSTextView || responder is NSTextField
    }

    private func isCapturingHotKey() -> Bool {
        let responder = popover.contentViewController?.view.window?.firstResponder
            ?? NSApp.keyWindow?.firstResponder
        return responder is HotKeyCaptureButton
    }

    private func stopPanelMonitors() {
        if let localPanelMonitor { NSEvent.removeMonitor(localPanelMonitor); self.localPanelMonitor = nil }
        if let globalPanelMonitor { NSEvent.removeMonitor(globalPanelMonitor); self.globalPanelMonitor = nil }
        if let panelResignObserver { NotificationCenter.default.removeObserver(panelResignObserver); self.panelResignObserver = nil }
    }
}


@MainActor private enum GradeHotKeyTests {
    static func run() -> Bool {
        guard GradeHotKeyPolicy.shouldApply(hasCurrentWord: true),
              GradeHotKeyPolicy.shouldApply(hasCurrentWord: false) == false,
              GradeHotKeyPolicy.statusFeedback(forQuality: 0) == "已记：忘了",
              GradeHotKeyPolicy.statusFeedback(forQuality: 1) == "已记：模糊",
              GradeHotKeyPolicy.statusFeedback(forQuality: 2) == "已记：认识" else { return false }

        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("esai-wordbar-grade-test-\(UUID().uuidString)", isDirectory: true)
        do { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) } catch { return false }
        defer { try? FileManager.default.removeItem(at: folder) }

        let model = WordModel(storage: folder)
        model.selectBook("core", persistSelection: false)
        // Panel has never been opened: revealed stays false after a next-word move.
        guard model.revealed == false, model.current != nil, model.queue.count >= 2 else { return false }
        let first = model.current!
        model.move(1)
        guard model.revealed == false, let word = model.current, word.id != first.id else { return false }
        model.grade(1)
        guard let review = model.review(forWordID: word.id), review.seen == 1, review.interval == 1 else { return false }
        guard FileManager.default.fileExists(atPath: folder.appendingPathComponent("reviews.json").path) else { return false }
        guard model.current?.id != word.id else { return false }
        guard model.revealed == false else { return false }
        if let next = model.current {
            model.grade(2)
            guard let known = model.review(forWordID: next.id), known.seen == 1, known.interval == 3 else { return false }
        }
        return true
    }
}

private enum StatusItemLayoutTests {
    static func run() -> Bool {
        let font = StatusItemLayout.font(size: 14)
        guard StatusItemLayout.itemLength(forTitle: StatusItemLayout.titlePrefix + "a", font: font) == StatusItemLayout.minLength else { return false }
        let longWord = StatusItemLayout.titlePrefix + String(repeating: "W", count: 80)
        guard StatusItemLayout.itemLength(forTitle: longWord, font: font) == StatusItemLayout.maxLength else { return false }

        let mid = StatusItemLayout.titlePrefix + "abbreviation"
        let length = StatusItemLayout.itemLength(forTitle: mid, font: font)
        guard (150...230).contains(length) else { return false }

        let meaning = "缩写词, 缩写, abbreviation, 略语"
        let fitted = StatusItemLayout.fittingTitle(meaning, itemLength: length, font: font)
        let avail = StatusItemLayout.availableTextWidth(itemLength: length)
        guard StatusItemLayout.measure(fitted, font: font) <= avail + 0.5 else { return false }
        // Old prefix(8) cut this to "缩写词, 缩写,…" even when the capsule was 150–230 pt wide.
        let legacy = StatusItemLayout.titlePrefix + String(meaning.prefix(8)) + "…"
        guard fitted != legacy, fitted.count > legacy.count || !fitted.hasSuffix("…") else { return false }
        // It must show more than the first 8 characters of the gloss.
        let body = String(fitted.dropFirst(StatusItemLayout.titlePrefix.count)).trimmingCharacters(in: CharacterSet(charactersIn: StatusItemLayout.ellipsis))
        guard body.count > 8 else { return false }

        let short = StatusItemLayout.fittingTitle("缩写", itemLength: length, font: font)
        guard short == StatusItemLayout.titlePrefix + "缩写", !short.contains(StatusItemLayout.ellipsis) else { return false }

        let english = "a very long english gloss that should be width-truncated only when necessary"
        let englishFitted = StatusItemLayout.fittingTitle(english, itemLength: StatusItemLayout.minLength, font: font)
        guard StatusItemLayout.measure(englishFitted, font: font) <= StatusItemLayout.availableTextWidth(itemLength: StatusItemLayout.minLength) + 0.5 else { return false }
        guard englishFitted.hasSuffix(StatusItemLayout.ellipsis) else { return false }

        let joined = StatusItemLayout.meaningSource(senses: [
            WordSense(pos: "n", zh: "缩写词, 缩写", en: ""),
            WordSense(pos: "v", zh: "  缩写  ", en: ""),
            WordSense(pos: "n", zh: "", en: "abbr")
        ])
        guard joined == "缩写词, 缩写；缩写" else { return false }

        // Smaller type must be able to show at least as many characters as the largest type in the same width.
        let longZh = "这是一句相当长的中文释义，用来检查字号变化时不要过早截断，并且要把胶囊宽度用满。"
        let n9 = StatusItemLayout.fittingTitle(longZh, itemLength: 150, font: StatusItemLayout.font(size: 9))
        let n14 = StatusItemLayout.fittingTitle(longZh, itemLength: 150, font: StatusItemLayout.font(size: 14))
        let n18 = StatusItemLayout.fittingTitle(longZh, itemLength: 150, font: StatusItemLayout.font(size: 18))
        let body9 = String(n9.dropFirst(StatusItemLayout.titlePrefix.count)).replacingOccurrences(of: StatusItemLayout.ellipsis, with: "")
        let body18 = String(n18.dropFirst(StatusItemLayout.titlePrefix.count)).replacingOccurrences(of: StatusItemLayout.ellipsis, with: "")
        guard body9.count >= body18.count, StatusItemLayout.measure(n9, font: StatusItemLayout.font(size: 9)) <= 150 - 16 + 0.5 else { return false }
        guard StatusItemLayout.measure(n14, font: font) <= 150 - 16 + 0.5 else { return false }
        guard StatusItemLayout.measure(n18, font: StatusItemLayout.font(size: 18)) <= 150 - 16 + 0.5 else { return false }

        // Holding the meaning key must not change the item width (sized from the word).
        let wordTitle = StatusItemLayout.titlePrefix + "abbreviation"
        let item = StatusItemLayout.itemLength(forTitle: wordTitle, font: font)
        let held = StatusItemLayout.fittingTitle(meaning, itemLength: item, font: font)
        guard StatusItemLayout.measure(held, font: font) + StatusItemLayout.horizontalPadding <= item + 0.5 else { return false }

        // Wider items can show more of the same gloss.
        let narrow = StatusItemLayout.fittingTitle(longZh, itemLength: 150, font: font)
        let wide = StatusItemLayout.fittingTitle(longZh, itemLength: 230, font: font)
        let narrowBody = String(narrow.dropFirst(StatusItemLayout.titlePrefix.count)).replacingOccurrences(of: StatusItemLayout.ellipsis, with: "")
        let wideBody = String(wide.dropFirst(StatusItemLayout.titlePrefix.count)).replacingOccurrences(of: StatusItemLayout.ellipsis, with: "")
        guard wideBody.count >= narrowBody.count else { return false }
        return true
    }
}

@MainActor private enum StatusItemPreview {
    static func render(to folder: String) {
        try? FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let cases: [(name: String, word: String, senses: [WordSense], font: Double)] = [
            ("abbr-14", "abbreviation", [WordSense(pos: "n", zh: "缩写词, 缩写, abbreviation, 略语", en: "")], 14),
            ("abbr-9", "abbreviation", [WordSense(pos: "n", zh: "缩写词, 缩写, abbreviation, 略语", en: "")], 9),
            ("abbr-9.5", "abbreviation", [WordSense(pos: "n", zh: "缩写词, 缩写, 缩短, 节略", en: "")], 9.5),
            ("abbr-18", "abbreviation", [WordSense(pos: "n", zh: "缩写词, 缩写, abbreviation, 略语", en: "")], 18),
            ("short-14", "coin", [WordSense(pos: "n", zh: "硬币", en: "")], 14),
            ("multi-14", "light", [WordSense(pos: "n", zh: "光, 光线", en: ""), WordSense(pos: "adj", zh: "轻的, 浅的", en: "")], 14),
            ("english-14", "etc", [WordSense(pos: "adv", zh: "and so on; used at the end of a list to show that there are other similar things", en: "")], 14),
            ("longzh-14", "serendipity", [WordSense(pos: "n", zh: "意外发现珍奇事物的本领；善于发掘新奇事物的运气", en: "")], 14)
        ]
        for item in cases {
            let font = StatusItemLayout.font(size: item.font)
            let wordTitle = StatusItemLayout.titlePrefix + item.word
            let length = StatusItemLayout.itemLength(forTitle: wordTitle, font: font)
            let meaning = StatusItemLayout.meaningSource(senses: item.senses)
            let fitted = StatusItemLayout.fittingTitle(meaning, itemLength: length, font: font)
            let first = item.senses.first?.zh ?? ""
            let short = first.components(separatedBy: CharacterSet(charactersIn: "；;、")).first ?? first
            let legacy = StatusItemLayout.titlePrefix + (short.count > 8 ? String(short.prefix(8)) + "…" : short)
            write(folder: folder, name: "before-\(item.name).png", title: legacy, width: length, fontSize: item.font, dark: false, caption: "0.9.3 \(item.word) \(Int(item.font))pt")
            write(folder: folder, name: "after-\(item.name).png", title: fitted, width: length, fontSize: item.font, dark: false, caption: "0.9.4 \(item.word) \(Int(item.font))pt")
            write(folder: folder, name: "after-\(item.name)-dark.png", title: fitted, width: length, fontSize: item.font, dark: true, caption: "0.9.4 \(item.word) \(Int(item.font))pt")
        }
        print("RENDERED status capsules to \(folder)")
    }

    private static func write(folder: String, name: String, title: String, width: CGFloat, fontSize: Double, dark: Bool, caption: String) {
        let bar = Color(white: dark ? 0.11 : 0.86)
        let textColor = Color(white: dark ? 0.92 : 0.08)
        let capsule = Color(white: dark ? 0.22 : 0.97)
        let view = VStack(spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "clock").font(.system(size: 13, weight: .medium)).foregroundStyle(textColor.opacity(0.75))
                Text(title)
                    .font(.system(size: fontSize, weight: .medium))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .frame(width: width - 8, alignment: .leading)
                    .padding(.horizontal, 4)
                    .frame(width: width, height: 24)
                    .background(Capsule().fill(capsule))
                Image(systemName: "plus.magnifyingglass").font(.system(size: 13, weight: .medium)).foregroundStyle(textColor.opacity(0.75))
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(bar)
            Text(caption)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(Color(white: dark ? 0.7 : 0.35))
        }
        .padding(.bottom, 6)
        .padding(.top, 2)
        .background(Color(white: dark ? 0.08 : 0.94))
        .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: view)
        renderer.scale = 2
        guard let image = renderer.nsImage, let tiff = image.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else {
            fatalError("status render failed \(name)")
        }
        try! png.write(to: URL(fileURLWithPath: "\(folder)/\(name)"))
        print("RENDERED \(name)")
    }

}

@MainActor private enum LearningFlowTests {
    static func run() -> Bool {
        guard defaultsAndHotKeys() else { return false }
        guard ordering() else { return false }
        guard exportFixture() else { return false }
        guard queueStability() else { return false }
        guard changelog() else { return false }
        guard modelFlow() else { return false }
        guard extraBatch() else { return false }
        guard onboardingFlow() else { return false }
        return true
    }

    private static func fail(_ message: String) -> Bool {
        print("ORDER_EXPORT_FAIL \(message)")
        return false
    }

    private static func entry(_ word: String, cefr: String = "", meaning: String? = nil) -> WordEntry {
        WordEntry(w: word, uk: "/\(word)/", us: "/\(word)/",
            senses: [WordSense(pos: "n.", zh: meaning ?? "\(word)的意思", en: "a \(word)")],
            ex: [WordExample(en: "This is \(word).", zh: "这是\(word)。")],
            col: ["\(word) phrase"], fam: [], syn: ["syn\(word)"], ant: [], tip: "提示\(word)",
            cefr: cefr, topic: "daily", note: "", id: "id-\(word)")
    }

    private static func suite(_ name: String) -> UserDefaults? {
        guard let defaults = UserDefaults(suiteName: name) else { return nil }
        defaults.removePersistentDomain(forName: name)
        return defaults
    }

    private static func defaultsAndHotKeys() -> Bool {
        let freshName = "esai-wordbar-fresh-\(UUID().uuidString)"
        let keptName = "esai-wordbar-kept-\(UUID().uuidString)"
        guard let fresh = suite(freshName), let kept = suite(keptName) else { return fail("defaults suite") }
        defer {
            fresh.removePersistentDomain(forName: freshName)
            kept.removePersistentDomain(forName: keptName)
        }
        guard LearnerDefaults.resolvedDailyGoal(fresh) == 15 else { return fail("daily goal default") }
        guard LearnerDefaults.resolvedAutoMinutes(fresh) == 30 else { return fail("auto minutes default") }
        guard LearnerDefaults.resolvedStatusFontSize(fresh) == 14 else { return fail("status font default") }
        guard LearnerDefaults.resolvedPanelWordFontSize(fresh) == 14 else { return fail("panel font default") }
        guard LearnerDefaults.resolvedAppearance(fresh) == "system" else { return fail("appearance default") }
        fresh.set(25.0, forKey: "panelWordFontSize")
        guard LearnerDefaults.resolvedPanelWordFontSize(fresh) == 14 else { return fail("old panel default should compact") }
        fresh.set(true, forKey: "compactPanelWordV2Migrated")
        guard LearnerDefaults.resolvedPanelWordFontSize(fresh) == 25 else { return fail("chosen 25 should stay") }
        fresh.removeObject(forKey: "panelWordFontSize")
        fresh.set(false, forKey: "compactPanelWordV2Migrated")
        let chord = WordHotKey.defaultModifiers
        let defaults = [WordHotKey.next, .previous, .meaning, .forgot, .uncertain, .known]
        guard defaults.allSatisfy({ $0.modifiers == chord }), Set(defaults.map(\.code)).count == 6 else { return fail("hotkey chord") }
        guard WordHotKey.next.displayLabel == "Option + 3（⌥3）",
              WordHotKey.previous.displayLabel == "Option + 2（⌥2）",
              WordHotKey.meaning.displayLabel == "Option + 1（⌥1）",
              WordHotKey.forgot.displayLabel == "Option + Q（⌥Q）",
              WordHotKey.uncertain.displayLabel == "Option + W（⌥W）",
              WordHotKey.known.displayLabel == "Option + E（⌥E）" else { return fail("hotkey label \(WordHotKey.next.displayLabel)") }
        guard WordHotKey(code: UInt32(kVK_F10), modifiers: UInt32(optionKey), label: "⌥ F10").displayLabel == "Option + F10（⌥F10）" else { return fail("option label") }
        let custom = WordHotKey(code: UInt32(kVK_F10), modifiers: UInt32(optionKey), label: "⌥ F10")
        guard let data = try? JSONEncoder().encode(custom) else { return fail("encode hotkey") }
        kept.set(data, forKey: "nextShortcut")
        kept.set(0, forKey: "autoMinutes")
        kept.set(20, forKey: "dailyGoal")
        kept.set(18.0, forKey: "panelWordFontSize")
        kept.set(true, forKey: "compactPanelWordV2Migrated")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esai-wordbar-defaults-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = WordModel(storage: folder, defaults: fresh)
        guard model.dailyGoal == 15, model.autoMinutes == 30, model.panelWordFontSize == 14, model.statusFontSize == 14 else { return fail("fresh model presets") }
        guard model.nextShortcut == .next, model.previousShortcut == .previous, model.meaningShortcut == .meaning,
              model.forgotShortcut == .forgot, model.uncertainShortcut == .uncertain, model.knownShortcut == .known else { return fail("fresh hotkeys") }
        guard fresh.object(forKey: "autoMinutes") == nil, fresh.object(forKey: "dailyGoal") == nil else { return fail("unset keys were written") }
        let keptModel = WordModel(storage: folder, defaults: kept)
        guard keptModel.nextShortcut == custom, keptModel.previousShortcut == .previous else { return fail("saved hotkey overwritten") }
        guard keptModel.autoMinutes == 0, keptModel.dailyGoal == 20, keptModel.panelWordFontSize == 18 else { return fail("saved settings overwritten") }
        let other = WordHotKey(code: UInt32(kVK_F9), modifiers: UInt32(optionKey), label: "⌥ F9")
        keptModel.setShortcut(other, action: 2)
        keptModel.resetShortcut(action: 1)
        guard keptModel.nextShortcut.matches(.next), keptModel.previousShortcut.matches(other) else { return fail("single hotkey reset") }
        guard keptModel.shortcutsAreDefault == false else { return fail("other hotkeys were reset too") }
        var registrations = 0
        keptModel.onHotKeyChange = { registrations += 1; return true }
        keptModel.resetShortcuts()
        guard registrations == 1, keptModel.shortcutsAreDefault else { return fail("reset all did not register") }
        let expected = WordHotKey.allDefaults
        for (key, want) in zip(WordHotKey.storageKeys, expected) {
            guard let data = kept.data(forKey: key),
                  let saved = try? JSONDecoder().decode(WordHotKey.self, from: data),
                  saved.matches(want) else { return fail("reset was not saved \(key)") }
        }
        keptModel.onHotKeyChange = { false }
        keptModel.setShortcut(custom, action: 1)
        guard keptModel.nextShortcut.matches(custom) == false, keptModel.shortcutsAreDefault else { return fail("rejected hotkey stuck") }
        keptModel.onHotKeyChange = { true }
        keptModel.setShortcut(custom, action: 1)
        guard keptModel.nextShortcut.matches(custom) else { return fail("custom hotkey not kept") }
        keptModel.onHotKeyChange = { false }
        keptModel.resetShortcuts()
        guard keptModel.nextShortcut.matches(custom), keptModel.hotKeyMessage.contains("没能注册") else { return fail("failed reset was not rolled back") }
        let legacyName = "esai-wordbar-legacy-\(UUID().uuidString)"
        guard let legacyDefaults = suite(legacyName) else { return fail("legacy defaults") }
        defer { legacyDefaults.removePersistentDomain(forName: legacyName) }
        let legacyKeys = [
            ("nextShortcut", WordHotKey.legacyNext),
            ("previousShortcut", WordHotKey.legacyPrevious),
            ("meaningShortcut", WordHotKey.legacyMeaning),
            ("forgotShortcut", WordHotKey.legacyForgot),
            ("uncertainShortcut", WordHotKey.legacyUncertain),
            ("knownShortcut", WordHotKey.legacyKnown)
        ]
        for (key, hotkey) in legacyKeys {
            guard let data = try? JSONEncoder().encode(hotkey) else { return fail("encode legacy") }
            legacyDefaults.set(data, forKey: key)
        }
        legacyDefaults.set(try? JSONEncoder().encode(custom), forKey: "previousShortcut")
        let migrated = WordModel(storage: folder, defaults: legacyDefaults)
        guard migrated.nextShortcut.matches(.next),
              migrated.meaningShortcut.matches(.meaning),
              migrated.forgotShortcut.matches(.forgot),
              migrated.uncertainShortcut.matches(.uncertain),
              migrated.knownShortcut.matches(.known) else { return fail("old defaults were not migrated") }
        guard migrated.previousShortcut.matches(custom) else { return fail("custom hotkey was migrated") }
        for (key, want) in zip(["nextShortcut", "meaningShortcut", "forgotShortcut", "uncertainShortcut", "knownShortcut"],
                               [WordHotKey.next, .meaning, .forgot, .uncertain, .known]) {
            guard let data = legacyDefaults.data(forKey: key),
                  let saved = try? JSONDecoder().decode(WordHotKey.self, from: data),
                  saved.matches(want) else { return fail("migrated hotkey was not saved \(key)") }
        }
        guard let keptPrevious = legacyDefaults.data(forKey: "previousShortcut"),
              let savedPrevious = try? JSONDecoder().decode(WordHotKey.self, from: keptPrevious),
              savedPrevious.matches(custom) else { return fail("custom hotkey was overwritten") }
        guard PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_Q), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .grade(0),
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_W), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .grade(1),
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_E), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .grade(2),
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_1), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .revealMeaning,
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_2), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .previous,
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_3), modifierFlags: [], textFieldFocused: false, hasMarkedText: false) == .next,
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_Q), modifierFlags: [.option], textFieldFocused: false, hasMarkedText: false) == nil,
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_Q), modifierFlags: [], textFieldFocused: true, hasMarkedText: false) == nil,
              PanelKeyPolicy.studyKeyAction(keyCode: UInt16(kVK_ANSI_E), modifierFlags: [], textFieldFocused: false, hasMarkedText: true) == nil
        else { return fail("panel study keys") }
        return true
    }

    private static func ordering() -> Bool {
        let alphaWords = ["abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract"].map { entry($0) }
        guard NewWordOrder.isEffectivelyAlphabetical(alphaWords) else { return fail("A–Z list not detected") }
        guard NewWordOrder.defaultMode(for: alphaWords) == .shuffle else { return fail("A–Z list should shuffle") }
        let tooShort = Array(alphaWords.prefix(7))
        guard NewWordOrder.isEffectivelyAlphabetical(tooShort) == false else { return fail("short list should stay in source order") }
        let longAlpha = ["abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract", "abundant", "academy",
            "accent", "accept", "access", "accident", "account", "accuse", "achieve", "acid", "acquire", "action"].map { entry($0) }
        var almost = longAlpha
        almost.swapAt(8, 9)
        guard NewWordOrder.isEffectivelyAlphabetical(almost) else { return fail("one inversion should still count as alphabetical") }
        let curated = ["zebra", "moon", "apple", "quilt", "tiger", "violin", "orange", "yacht"].map { entry($0) }
        guard NewWordOrder.isEffectivelyAlphabetical(curated) == false else { return fail("curated list looked alphabetical") }
        guard NewWordOrder.defaultMode(for: curated) == .source else { return fail("curated list should keep source order") }
        guard NewWordOrder.sequence(curated, bookID: "curated", mode: .source).map(\.id) == curated.map(\.id) else { return fail("source mode reordered") }
        let alpha = ["abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract", "abundant", "academy",
            "accent", "accept", "access", "accident", "account", "accuse", "achieve", "acid", "acquire", "action"].map { entry($0) }
        let ordered = NewWordOrder.ordered(alpha, bookID: "popular.cet4")
        guard ordered.map(\.w) != alpha.map(\.w) else { return fail("still alphabetical") }
        guard ordered.map(\.w).sorted() == alpha.map(\.w) else { return fail("order dropped a word") }
        guard NewWordOrder.ordered(alpha.reversed(), bookID: "popular.cet4").map(\.id) == ordered.map(\.id) else { return fail("order depends on input position") }
        guard NewWordOrder.ordered(alpha, bookID: "popular.cet4").map(\.id) == ordered.map(\.id) else { return fail("order is unstable") }
        let removed = NewWordOrder.ordered(alpha.filter { $0.id != alpha[0].id }, bookID: "popular.cet4").map(\.id)
        guard removed == ordered.filter({ $0.id != alpha[0].id }).map(\.id) else { return fail("learning a word reshuffles the rest") }
        let easy = NewWordOrder.SortKey(slice: 3, level: 1, hash: 90, id: "easy")
        let hard = NewWordOrder.SortKey(slice: 3, level: 4, hash: 1, id: "hard")
        let earlier = NewWordOrder.SortKey(slice: 1, level: 5, hash: 1, id: "early")
        guard easy < hard, earlier < easy else { return fail("level key") }
        let mixed = (0..<800).map { index -> WordEntry in
            entry("mix\(index)", cefr: ["B1", "B2", "C1"][index % 3])
        }
        let mixedOrder = NewWordOrder.ordered(mixed, bookID: "mix")
        let grouped = Dictionary(grouping: mixedOrder) { NewWordOrder.sortKey(bookID: "mix", word: $0).slice }
        var mixedSlices = 0
        for group in grouped.values {
            let levels = group.map { NewWordOrder.cefrRank($0.cefr) }
            if levels != levels.sorted() { return fail("slice ignored level") }
            if Set(levels).count >= 2 { mixedSlices += 1 }
        }
        guard mixedSlices >= 1 else { return fail("levels never shared a slice") }
        guard NewWordOrder.ordered(Array(mixed.prefix(12)), bookID: "one").map(\.id)
            != NewWordOrder.ordered(Array(mixed.prefix(12)), bookID: "two").map(\.id) else { return fail("book id ignored") }
        guard LearningExport.levelRange(of: mixed) == "B1–C1" else { return fail("level range \(LearningExport.levelRange(of: mixed))") }
        let gapped = [entry("a", cefr: "A2"), entry("b", cefr: "B1"), entry("c", cefr: "C1")]
        guard LearningExport.levelRange(of: gapped) == "A2、B1、C1" else { return fail("gapped levels") }
        guard LearningExport.isWeak(grades: [2], interval: 6) == false else { return fail("known marked weak") }
        guard LearningExport.isWeak(grades: [], interval: 0) else { return fail("forgot not weak") }
        guard LearningExport.isWeak(grades: [0, 0, 2], interval: 3) else { return fail("repeated forgot not weak") }
        guard LearningExport.priority(grades: [0, 0], interval: 0, seen: 4) > LearningExport.priority(grades: [1], interval: 1, seen: 1) else { return fail("priority") }
        return true
    }

    private static func exportFixture() -> Bool {
        let now = Date(timeIntervalSince1970: 1_764_000_000)
        let review = ReviewState(interval: 0, due: now.addingTimeInterval(600), seen: 2, last: now, grades: [2, 0])
        let word = entry("harbour", cefr: "B1", meaning: "港口")
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let today = calendar.startOfDay(for: now)
        guard let yesterday = calendar.date(byAdding: .day, value: -1, to: today),
              let twoAgo = calendar.date(byAdding: .day, value: -2, to: today),
              let fourAgo = calendar.date(byAdding: .day, value: -4, to: today) else { return fail("calendar") }
        guard LearningExport.streak(reviewDates: [today, yesterday, twoAgo, fourAgo], now: now, calendar: calendar) == 3 else { return fail("streak") }
        guard LearningExport.streak(reviewDates: [yesterday, twoAgo], now: now, calendar: calendar) == 2 else { return fail("streak without today") }
        guard LearningExport.streak(reviewDates: [fourAgo], now: now, calendar: calendar) == 0 else { return fail("broken streak") }
        guard LearningExport.filename(on: now).hasPrefix("esai单词-学习记录-"),
              LearningExport.filename(on: now).hasSuffix(".md") else { return fail("filename") }
        let learned = LearningExport.item(word: word, review: review)
        let upcoming = LearningExport.item(word: entry("later", cefr: "B2", meaning: "稍后"), review: nil)
        let document = LearningExport.Document(
            book: "雅思核心", bookID: "core", generatedAt: now, levelRange: "B1–C1",
            stats: LearningExport.Stats(bookCount: 20, learned: 1, known: 0, fuzzy: 0, forgot: 1,
                learnedToday: 1, dailyGoal: 15, reviewedToday: 1, dueNow: 0, scheduledLater: 1, streakDays: 3),
            recent: [learned], weak: [learned], dueNow: [], upcoming: [upcoming],
            recentOmitted: 0, weakOmitted: 0, dueOmitted: 0)
        let markdown = LearningExport.markdown(document)
        let required = ["给 AI 的说明", "抽查测验", "阅读理解", "完形填空", "造句批改", "间隔复习", "搭配与同义", "中文讲解",
            "harbour", "/harbour/", "港口", "认识 → 忘了", "日常生活", "later", "还没有", "连续学习：3 天", "```json"]
        for phrase in required where !markdown.contains(phrase) {
            return fail("missing \(phrase)")
        }
        guard let body = jsonObject(in: markdown) else { return fail("json") }
        guard (body["book"] as? String) == "雅思核心" else { return fail("json book") }
        guard let recent = body["recent"] as? [[String: Any]], recent.first?["word"] as? String == "harbour" else { return fail("json word") }
        guard let grades = recent.first?["grades"] as? [String], grades == ["认识", "忘了"] else { return fail("json grades") }
        let legacy = #"{"interval":6,"due":700000000,"seen":3,"last":700000000}"#
        guard let decoded = try? JSONDecoder().decode(ReviewState.self, from: Data(legacy.utf8)),
              decoded.grades.isEmpty, decoded.interval == 6, decoded.seen == 3 else { return fail("legacy review") }
        guard ReviewState.inferredGrade(interval: 6) == 2, ReviewState.inferredGrade(interval: 1) == 1,
              ReviewState.inferredGrade(interval: 0) == 0 else { return fail("inferred grade") }
        return true
    }

    private static func queueStability() -> Bool {
        let alpha = ["abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract", "abundant", "academy",
            "accent", "accept", "access", "accident", "account", "accuse", "achieve", "acid", "acquire", "action"].map { entry($0) }
        let curated = ["zebra", "moon", "apple", "quilt", "tiger", "violin", "orange", "yacht", "kite", "nest",
            "wolf", "igloo", "panda", "umbrella", "xylophone", "frog"].map { entry($0, cefr: "B1") }
        let name = "esai-wordbar-order-\(UUID().uuidString)"
        guard let defaults = suite(name) else { return fail("order defaults") }
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esai-wordbar-order-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let books = [
                CustomBook(id: "alpha.cet", title: "字母表", words: alpha),
                CustomBook(id: "curated.level", title: "自定级别", words: curated)
            ]
            try JSONEncoder().encode(books).write(to: folder.appendingPathComponent("custom-books.json"))
        } catch {
            return fail("write books \(error)")
        }
        let model = WordModel(storage: folder, defaults: defaults)
        model.selectBook("curated.level", persistSelection: false)
        guard model.orderMode(for: "curated.level") == .source else { return fail("curated book shuffled by default") }
        guard model.queue.map(\.id) == Array(curated.prefix(model.dailyGoal)).map(\.id) else { return fail("curated queue left source order") }
        let curatedHead = model.current?.id
        model.refreshDay()
        guard model.current?.id == curatedHead else { return fail("source order changed across rebuildQueue") }

        model.selectBook("alpha.cet", persistSelection: false)
        guard model.orderMode(for: "alpha.cet") == .shuffle else { return fail("alphabetical book kept source order") }
        let shuffled = NewWordOrder.sequence(alpha, bookID: "alpha.cet", mode: .shuffle)
        guard model.queue.map(\.id) == Array(shuffled.prefix(model.dailyGoal)).map(\.id) else { return fail("shuffle queue mismatch") }
        guard model.queue.map(\.id) != Array(alpha.prefix(model.dailyGoal)).map(\.id) else { return fail("alphabetical queue was not shuffled") }
        guard model.queue.count >= 2, let first = model.current?.id, let second = model.queue.dropFirst().first?.id else { return fail("shuffle queue too short") }
        model.refreshDay()
        model.refreshDay()
        guard model.current?.id == first, model.queue.dropFirst().first?.id == second else { return fail("shuffled next word changed across rebuildQueue") }
        model.grade(2)
        guard model.review(forWordID: first)?.seen == 1 else { return fail("grade did not save") }
        guard model.current?.id == second else { return fail("grading reshuffled which new word comes next") }
        model.refreshDay()
        guard model.current?.id == second else { return fail("next new word changed after another rebuildQueue") }
        model.setOrderMode(.source, for: "alpha.cet")
        guard model.orderMode(for: "alpha.cet") == .source else { return fail("mode did not switch") }
        guard model.review(forWordID: first)?.seen == 1 else { return fail("switching order dropped review progress") }
        guard model.queue.contains(where: { $0.id == first }) == false else { return fail("graded word returned as new") }
        let sourceRest = alpha.filter { $0.id != first }
        guard model.queue.map(\.id) == Array(sourceRest.prefix(model.dailyGoal - 1)).map(\.id) else { return fail("source mode ignored the book order") }
        model.refreshDay()
        guard model.current?.id == sourceRest.first?.id else { return fail("source order unstable after the switch") }
        return true
    }

    private static func changelog() -> Bool {
        guard let bundled = Bundle.main.url(forResource: "CHANGELOG", withExtension: "md"),
              let text = try? String(contentsOf: bundled, encoding: .utf8) else { return fail("changelog missing") }
        let releases = ReleaseNotes.parse(text)
        guard releases.first?.version == "1.0.0" else { return fail("changelog newest") }
        guard releases.contains(where: { $0.version == "0.9.9" }),
              releases.contains(where: { $0.version == "0.9.8" }),
              releases.contains(where: { $0.version == "0.9.7" }),
              releases.contains(where: { $0.version == "0.9.6" }),
              releases.contains(where: { $0.version == "0.9.5" }),
              releases.contains(where: { $0.version == "0.8.0" }),
              releases.contains(where: { $0.version == "0.1.1" }) else { return fail("changelog history") }
        let versions = releases.map { $0.version.split(separator: ".").compactMap { Int($0) } }
        for pair in zip(versions, versions.dropFirst()) where pair.0.lexicographicallyPrecedes(pair.1) {
            return fail("changelog not newest first")
        }
        let current = releases[0].lines.joined()
        guard current.contains("引导"), current.contains("继续背") else { return fail("1.0.0 notes") }
        let notes099 = releases.first { $0.version == "0.9.9" }?.lines.joined() ?? ""
        guard notes099.contains("Option"), notes099.contains("Q") else { return fail("0.9.9 notes") }
        let notes098 = releases.first { $0.version == "0.9.8" }?.lines.joined() ?? ""
        guard notes098.contains("恢复默认") else { return fail("0.9.8 notes") }
        let notes097 = releases.first { $0.version == "0.9.7" }?.lines.joined() ?? ""
        guard notes097.contains("继续背") else { return fail("0.9.7 notes") }
        let previous = releases.first { $0.version == "0.9.6" }?.lines.joined() ?? ""
        guard previous.contains("打乱"), previous.contains("导出"), previous.contains("更新日志"),
              previous.contains("Control") else { return fail("0.9.6 notes") }
        guard ReleaseNotes.shouldPrompt(current: "1.0.0", seen: nil, releases: releases),
              ReleaseNotes.shouldPrompt(current: "1.0.0", seen: "0.9.9", releases: releases),
              ReleaseNotes.shouldPrompt(current: "1.0.0", seen: "1.0.0", releases: releases) == false,
              ReleaseNotes.shouldPrompt(current: "0.0.1", seen: nil, releases: releases) == false else { return fail("whats new prompt") }
        let name = "esai-wordbar-notes-\(UUID().uuidString)"
        guard let defaults = suite(name) else { return fail("notes defaults") }
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = WordModel(storage: folder, defaults: defaults)
        guard model.appVersion == "1.0.0", model.showWhatsNew, model.whatsNewLines.contains(where: { $0.contains("引导") }) else { return fail("first launch prompt") }
        model.dismissWhatsNew()
        guard model.showWhatsNew == false, defaults.string(forKey: "seenChangelogVersion") == "1.0.0" else { return fail("dismiss prompt") }
        let again = WordModel(storage: folder, defaults: defaults)
        guard again.showWhatsNew == false else { return fail("prompt shown twice") }
        return true
    }

    private static func jsonObject(in markdown: String) -> [String: Any]? {
        guard let start = markdown.range(of: "```json\n") else { return nil }
        let rest = markdown[start.upperBound...]
        guard let end = rest.range(of: "\n```") else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(rest[..<end.lowerBound].utf8)) as? [String: Any]
    }

    private static func modelFlow() -> Bool {
        let name = "esai-wordbar-flow-\(UUID().uuidString)"
        guard let defaults = suite(name) else { return fail("flow defaults") }
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("esai-wordbar-flow-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = WordModel(storage: folder, defaults: defaults)
        guard model.atlasCount == 7298 else { return fail("atlas") }
        model.selectBook("core", persistSelection: false)
        let book = model.words(for: "core")
        let ordered = NewWordOrder.ordered(book, bookID: "core")
        guard NewWordOrder.isEffectivelyAlphabetical(book) == false else { return fail("core looked alphabetical") }
        guard model.orderMode(for: "core") == .source else { return fail("core should keep source order") }
        guard model.queue.map(\.id) == Array(book.prefix(model.dailyGoal)).map(\.id) else { return fail("core queue is not source order") }
        let firstNew = model.current?.id
        model.refreshDay()
        guard model.current?.id == firstNew,
              model.queue.map(\.id) == Array(book.prefix(model.dailyGoal)).map(\.id) else { return fail("rebuild reshuffled the next new word") }
        let alphabetical = book.sorted { $0.w.localizedCaseInsensitiveCompare($1.w) == .orderedAscending }
        guard model.queue.map(\.id) != Array(alphabetical.prefix(model.dailyGoal)).map(\.id) else { return fail("queue is alphabetical") }
        let letters = Set(model.queue.prefix(10).compactMap { $0.w.lowercased().first })
        guard letters.count >= 2 else { return fail("first words share one letter \(letters)") }
        guard LearningExport.levelRange(of: book) == "B1–C1" else { return fail("core levels") }
        let dropped = book[0]
        let without = NewWordOrder.ordered(book.filter { $0.id != dropped.id }, bookID: "core").map(\.id)
        guard without == ordered.filter({ $0.id != dropped.id }).map(\.id) else { return fail("core order reshuffles") }
        guard let current = model.current else { return fail("no current") }
        model.grade(2)
        guard model.review(forWordID: current.id)?.grades == [2], model.review(forWordID: current.id)?.interval == 3 else { return fail("known grade") }
        guard model.queue.contains(where: { $0.id == current.id }) == false else { return fail("known word stayed in the new queue") }
        let remaining = book.filter { $0.id != current.id }
        guard model.current?.id == remaining.first?.id else { return fail("grading reshuffled the next new word") }
        guard model.queue.map(\.id) == Array(remaining.prefix(model.dailyGoal - 1)).map(\.id) else { return fail("queue after a known grade") }
        model.refreshDay()
        guard model.current?.id == remaining.first?.id else { return fail("next new word changed across rebuildQueue") }
        let reloaded = WordModel(storage: folder, defaults: defaults)
        guard reloaded.review(forWordID: current.id)?.grades == [2], reloaded.review(forWordID: current.id)?.seen == 1 else { return fail("progress not reloaded") }
        guard reloaded.queue.contains(where: { $0.id == current.id }) == false else { return fail("reloaded queue repeated a learned word") }
        let remembered = ordered[40]
        let past = Date().addingTimeInterval(-86400 * 2)
        let due = Date().addingTimeInterval(-3600)
        let legacy = ReviewState(interval: 6, due: due, seen: 3, last: past, grades: [])
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let payload = try JSONEncoder().encode([remembered.id: legacy])
            var text = String(data: payload, encoding: .utf8) ?? ""
            guard text.contains("\"grades\"") else { return fail("legacy payload has no grades field") }
            text = text.replacingOccurrences(of: ",\"grades\":[]", with: "")
                .replacingOccurrences(of: "\"grades\":[],", with: "")
            guard !text.contains("\"grades\"") else { return fail("legacy grades field remained \(text)") }
            try Data(text.utf8).write(to: folder.appendingPathComponent("reviews.json"))
        } catch {
            return fail("write legacy \(error)")
        }
        let legacyModel = WordModel(storage: folder, defaults: defaults)
        legacyModel.selectBook("core", persistSelection: false)
        guard legacyModel.review(forWordID: remembered.id)?.grades.isEmpty == true else { return fail("legacy grades") }
        guard legacyModel.current?.id == remembered.id else { return fail("due word was not next") }
        legacyModel.grade(1)
        guard legacyModel.review(forWordID: remembered.id)?.grades == [2, 1] else { return fail("inferred history \(legacyModel.review(forWordID: remembered.id)?.grades ?? [])") }
        let markdown = legacyModel.learningExportMarkdown()
        let needed = ["给 AI 的说明", "抽查测验", "完形填空", "造句批改", "### \(remembered.w)", "认识 → 模糊"]
        for phrase in needed where !markdown.contains(phrase) { return fail("model export missing \(phrase)") }
        guard jsonObject(in: markdown) != nil else { return fail("model export json") }
        return true
    }

    private static func extraBatch() -> Bool {
        let sourceWords = ["zeta", "moon", "apple", "quilt", "tiger", "violin", "orange", "yacht", "kite", "nest", "wolf", "igloo"].map { entry($0, cefr: "B1") }
        let alpha = ["abandon", "ability", "able", "about", "above", "absent", "absorb", "abstract", "abundant", "academy",
            "accent", "accept", "access", "accident", "account", "accuse", "achieve", "acid", "acquire", "action"].map { entry($0) }
        let name = "esai-wordbar-extra-\(UUID().uuidString)"
        guard let defaults = suite(name) else { return fail("extra defaults") }
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let books = [
                CustomBook(id: "goal.source", title: "顺序", words: sourceWords),
                CustomBook(id: "goal.alpha", title: "字母", words: alpha)
            ]
            try JSONEncoder().encode(books).write(to: folder.appendingPathComponent("custom-books.json"))
        } catch {
            return fail("extra books \(error)")
        }
        let model = WordModel(storage: folder, defaults: defaults)
        model.dailyGoal = 4
        model.selectBook("goal.source", persistSelection: false)
        guard model.orderMode(for: "goal.source") == .source else { return fail("extra book shuffled") }
        guard model.queue.map(\.id) == Array(sourceWords.prefix(4)).map(\.id) else { return fail("extra initial queue") }
        for index in 0..<4 {
            guard model.current?.id == sourceWords[index].id else { return fail("extra graded out of order") }
            model.grade(2)
        }
        guard model.current == nil, model.learnedToday == 4, model.hasMoreNewWords, model.hasDueWords == false else { return fail("goal did not finish") }
        guard model.nextNewBatchCount == 4 else { return fail("batch size") }
        model.move(1)
        model.move(-1)
        guard model.current == nil else { return fail("idle advance pulled a word") }
        let saved = sourceWords[0].id
        guard model.review(forWordID: saved)?.grades == [2], model.review(forWordID: saved)?.seen == 1 else { return fail("goal progress missing") }
        model.continueStudying()
        guard model.queue.map(\.id) == (4..<8).map({ sourceWords[$0].id }) else { return fail("first extra batch") }
        model.continueStudying()
        guard model.queue.map(\.id) == (4..<8).map({ sourceWords[$0].id }) else { return fail("repeat continue grew the batch") }
        guard let started = model.current?.id else { return fail("extra batch had no word") }
        model.grade(1)
        guard model.review(forWordID: started)?.grades == [1], model.review(forWordID: started)?.seen == 1 else { return fail("extra word was not scheduled") }
        guard model.queue.contains(where: { $0.id == started }) == false else { return fail("started extra word stayed new") }
        guard model.current?.id == sourceWords[5].id else { return fail("extra batch reshuffled") }
        model.refreshDay()
        guard model.current?.id == sourceWords[5].id else { return fail("refresh dropped the extra batch") }
        guard model.review(forWordID: saved)?.grades == [2] else { return fail("continue cleared old progress") }
        while model.current != nil { model.grade(2) }
        guard model.current == nil, model.learnedToday == 8 else { return fail("second goal not finished \(model.learnedToday)") }
        model.continueStudying()
        guard model.queue.map(\.id) == (8..<12).map({ sourceWords[$0].id }) else { return fail("second extra batch") }
        model.selectBook("goal.alpha", persistSelection: false)
        guard model.orderMode(for: "goal.alpha") == .shuffle else { return fail("alpha book did not shuffle") }
        let shuffled = NewWordOrder.sequence(alpha, bookID: "goal.alpha", mode: .shuffle)
        guard model.queue.map(\.id) == Array(shuffled.prefix(4)).map(\.id) else { return fail("other book inherited the extra batch") }
        model.selectBook("goal.source", persistSelection: false)
        guard model.queue.map(\.id) == (8..<12).map({ sourceWords[$0].id }) else { return fail("book switch dropped the extra batch") }
        guard model.review(forWordID: saved)?.seen == 1 else { return fail("book switch dropped progress") }

        var payload: [String: ReviewState] = [:]
        for word in sourceWords {
            if let review = model.review(forWordID: word.id) { payload[word.id] = review }
        }
        payload[sourceWords[11].id] = ReviewState(interval: 1, due: Date().addingTimeInterval(-60), seen: 4, last: Date().addingTimeInterval(-86400), grades: [1])
        do {
            try JSONEncoder().encode(payload).write(to: folder.appendingPathComponent("reviews.json"))
        } catch {
            return fail("write due \(error)")
        }
        let reloaded = WordModel(storage: folder, defaults: defaults)
        reloaded.dailyGoal = 4
        reloaded.selectBook("goal.source", persistSelection: false)
        guard reloaded.current?.id == sourceWords[11].id else { return fail("due card hidden after the goal") }
        guard reloaded.review(forWordID: saved)?.grades == [2] else { return fail("reload lost progress") }
        reloaded.grade(2)
        guard reloaded.review(forWordID: sourceWords[11].id)?.grades == [1, 2] else { return fail("due review was not scheduled") }
        guard reloaded.current == nil else { return fail("due review opened another new batch by itself") }
        reloaded.continueStudying()
        guard reloaded.queue.map(\.id) == (8..<11).map({ sourceWords[$0].id }) else { return fail("continue after a due card \(reloaded.queue.map(\.w))") }
        guard reloaded.review(forWordID: saved)?.grades == [2] else { return fail("continue after reload cleared progress") }
        return true
    }

    private static func onboardingFlow() -> Bool {
        var hidden = PracticeDrill()
        guard hidden.apply(.wrong) == false, hidden.hint == "按这个", hidden.pulseReveal else { return fail("practice hint") }
        guard hidden.apply(.grade) == false, hidden.revealed, hidden.finished == false else { return fail("grade before reveal") }
        guard hidden.apply(.wrong) == false, hidden.hint == "按彩色键", hidden.pulseGrades else { return fail("grade hint") }
        guard hidden.apply(.grade) else { return fail("grade should finish") }
        guard CoachTips.pick(goalDone: true, learned: 20, hotkeyFailed: true, dismissed: []) == .hotkey else { return fail("tip priority") }
        guard CoachTips.pick(goalDone: true, learned: 3, hotkeyFailed: false, dismissed: []) == .goal else { return fail("goal tip") }
        guard CoachTips.pick(goalDone: false, learned: 20, hotkeyFailed: false, dismissed: []) == .export else { return fail("export tip") }
        guard CoachTips.pick(goalDone: true, learned: 20, hotkeyFailed: false, dismissed: ["goal"]) == .export else { return fail("next tip") }
        guard CoachTips.pick(goalDone: true, learned: 20, hotkeyFailed: false, dismissed: ["goal", "export"]) == nil else { return fail("tips stay dismissed") }
        guard OnboardingBanner.current(showWhatsNew: true, tip: .goal) == .whatsNew else { return fail("banner slot") }
        guard OnboardingBanner.current(showWhatsNew: false, tip: .goal) == .tip(.goal) else { return fail("tip banner") }

        let name = "esai-wordbar-onboarding-\(UUID().uuidString)"
        guard let defaults = suite(name) else { return fail("onboarding defaults") }
        defer { defaults.removePersistentDomain(forName: name) }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = WordModel(storage: folder, defaults: defaults)
        guard model.recallFirst else { return fail("recall first default") }
        guard model.shouldShowOnboarding else { return fail("onboarding should show") }
        guard let wordID = model.current?.id else { return fail("no practice word") }
        let learned = model.learnedToday
        model.practice(.reveal)
        model.practice(.grade)
        guard model.onboardingStep == 3, model.drill.finished else { return fail("practice did not finish") }
        guard model.review(forWordID: wordID) == nil, model.learnedToday == learned else { return fail("practice was recorded") }
        model.finishOnboarding()
        guard model.shouldShowOnboarding == false else { return fail("onboarding shown twice") }
        model.replayOnboarding()
        guard model.onboardingVisible, model.shouldShowOnboarding == false else { return fail("replay reset the flag") }
        model.practice(.grade)
        model.practice(.grade)
        guard model.review(forWordID: wordID) == nil, model.learnedToday == learned else { return fail("replay graded") }
        let again = WordModel(storage: folder, defaults: defaults)
        guard again.shouldShowOnboarding == false else { return fail("onboarding flag not saved") }

        let words = ["one", "two", "three"].map { entry($0, cefr: "B1") }
        let tipName = "esai-wordbar-tips-\(UUID().uuidString)"
        guard let tipDefaults = suite(tipName) else { return fail("tip defaults") }
        defer { tipDefaults.removePersistentDomain(forName: tipName) }
        let tipFolder = FileManager.default.temporaryDirectory.appendingPathComponent(tipName, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tipFolder) }
        do {
            try FileManager.default.createDirectory(at: tipFolder, withIntermediateDirectories: true)
            try JSONEncoder().encode([CustomBook(id: "tip.book", title: "提示", words: words)])
                .write(to: tipFolder.appendingPathComponent("custom-books.json"))
        } catch { return fail("tip books \(error)") }
        let tips = WordModel(storage: tipFolder, defaults: tipDefaults)
        tips.dismissWhatsNew()
        tips.dailyGoal = 1
        tips.selectBook("tip.book")
        tips.grade(2)
        guard tips.coachTip == .goal else { return fail("goal tip missing \(tips.learnedToday)") }
        tips.dismissCoachTip()
        guard tips.coachTip == nil else { return fail("goal tip stayed") }
        let tipsAgain = WordModel(storage: tipFolder, defaults: tipDefaults)
        tipsAgain.dismissWhatsNew()
        tipsAgain.selectBook("tip.book", persistSelection: false)
        guard tipsAgain.coachTip == nil else { return fail("goal tip returned") }
        tipsAgain.hotKeyMessage = "这些快捷键没能注册：下一词 Option + 3（⌥3）。"
        guard tipsAgain.coachTip == .hotkey else { return fail("hotkey tip") }
        tipsAgain.dismissCoachTip()
        guard tipsAgain.coachTip == nil else { return fail("hotkey tip stayed") }
        return true
    }
}

@main struct WordbarApp {
    static func main() {
        if CommandLine.arguments.contains("--dictionary-check") {
            let model = WordModel()
            model.selectDictionary("collins")
            model.loadCollins()
            print("DICTIONARY_CHECK ready=\(model.collinsReady) word=\(model.current?.w ?? "none") html=\(model.collinsHTML.count)")
            guard model.collinsReady, !model.collinsHTML.isEmpty else { exit(1) }
            return
        }
        if CommandLine.arguments.contains("--self-test") {
            let model = WordModel()
            print("atlas=\(model.atlasCount) books=\(model.books.count) queue=\(model.queue.count) first=\(model.current?.w ?? "none")")
            guard model.atlasCount == 7298, model.books.count >= 4, model.current != nil else { exit(1) }
            guard SearchNavigation.page(forQuery: "coin", currentPage: "study") == "search",
                  SearchNavigation.page(forQuery: "", currentPage: "search") == "study",
                  SearchNavigation.page(forQuery: "", currentPage: "study") == "study",
                  SearchNavigation.page(forQuery: "", currentPage: "settings") == "settings" else {
                print("SEARCH_NAV_FAIL"); exit(1)
            }
            guard PanelKeyPolicy.escapeAction(hasMarkedText: true, searchFieldFocused: true, queryIsEmpty: false) == .passThrough,
                  PanelKeyPolicy.escapeAction(hasMarkedText: false, searchFieldFocused: true, queryIsEmpty: false) == .clearQuery,
                  PanelKeyPolicy.escapeAction(hasMarkedText: false, searchFieldFocused: true, queryIsEmpty: true) == .resignFocus,
                  PanelKeyPolicy.escapeAction(hasMarkedText: false, searchFieldFocused: false, queryIsEmpty: true) == .closePanel,
                  PanelKeyPolicy.shouldHijackTypedCharacter(hasMarkedText: true, textFieldFocused: false) == false,
                  PanelKeyPolicy.shouldHijackTypedCharacter(hasMarkedText: false, textFieldFocused: true) == false,
                  PanelKeyPolicy.shouldHijackTypedCharacter(hasMarkedText: false, textFieldFocused: false) == true,
                  PanelKeyPolicy.shouldContinueOnReturn(page: "study", hasCurrentWord: false, searchQueryEmpty: true, hasMarkedText: false),
                  PanelKeyPolicy.shouldContinueOnReturn(page: "study", hasCurrentWord: true, searchQueryEmpty: true, hasMarkedText: false) == false,
                  PanelKeyPolicy.shouldContinueOnReturn(page: "study", hasCurrentWord: false, searchQueryEmpty: false, hasMarkedText: false) == false,
                  PanelKeyPolicy.shouldContinueOnReturn(page: "search", hasCurrentWord: false, searchQueryEmpty: true, hasMarkedText: false) == false,
                  PanelKeyPolicy.shouldContinueOnReturn(page: "study", hasCurrentWord: false, searchQueryEmpty: true, hasMarkedText: true) == false else {
                print("KEY_POLICY_FAIL"); exit(1)
            }
            guard SearchBarMetrics.textLeadingInset >= 28,
                  SearchBarMetrics.textDoesNotOverlapIcon(textOriginX: SearchBarMetrics.textLeadingInset),
                  SearchBarMetrics.textDoesNotOverlapIcon(textOriginX: 8) == false,
                  SearchBarMetrics.expandedHeight >= 28 else {
                print("SEARCH_METRICS_FAIL"); exit(1)
            }
            model.updateSearchQuery("coin")
            guard model.page == "search", !model.searchMatches.isEmpty,
                  model.searchWord.lowercased().hasPrefix("coin") else {
                print("SEARCH_COIN_FAIL matches=\(model.searchMatches)"); exit(1)
            }
            model.updateSearchQuery("zzzzzzzzzzzz")
            guard model.searchMatches.isEmpty, model.searchWord.isEmpty, model.page == "search" else {
                print("SEARCH_EMPTY_FAIL"); exit(1)
            }
            model.updateSearchQuery("")
            guard model.page == "study", model.searchQuery.isEmpty else {
                print("SEARCH_RETURN_FAIL"); exit(1)
            }
            guard StatusItemLayoutTests.run() else { print("STATUS_FIT_FAIL"); exit(1) }
            guard GradeHotKeyTests.run() else { print("GRADE_HOTKEY_FAIL"); exit(1) }
            guard LearningFlowTests.run() else { exit(1) }
            print("SELF_TEST_OK search-nav key-policy metrics query-routing status-fit grade-hotkey order-export extra-batch")
            return
        }
        if CommandLine.arguments.contains(where: { $0.hasPrefix("--download-check") }) {
            let model = WordModel()
            if let choice = PopularBook.choices.first(where: { CommandLine.arguments.contains("--download-check=\($0.id)") }) {
                model.downloadBook(choice)
                let deadline = Date().addingTimeInterval(90)
                while model.downloadBookID != nil && Date() < deadline {
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                print("DOWNLOAD_CHECK \(model.downloadMessage) selected=\(model.bookTitle) meaning=\(model.current?.senses.first?.zh ?? "none")")
                guard model.downloaded(choice.id), model.current?.senses.first?.zh.isEmpty == false else { exit(1) }
                return
            }
            let choice = FreemdictBook.choices.first(where: {
                CommandLine.arguments.contains("--download-check=\($0.id)")
            }) ?? FreemdictBook.choices[0]
            model.downloadBook(choice)
            let deadline = Date().addingTimeInterval(45)
            while model.downloadBookID != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            print("DOWNLOAD_CHECK \(model.downloadMessage) selected=\(model.bookTitle) meaning=\(model.current?.senses.first?.zh ?? "none") example=\(model.current?.ex.count ?? 0) english=\(model.current?.senses.first?.en ?? "")")
            guard model.downloaded(choice.id),
                  !model.downloadMessage.hasPrefix("下载失败"),
                  model.current?.senses.first?.zh.isEmpty == false else { exit(1) }
            return
        }
        if CommandLine.arguments.contains("--dictionary-download-check=ecdict") {
            let model = WordModel()
            model.downloadDictionary("ecdict")
            let deadline = Date().addingTimeInterval(180)
            while model.downloadDictionaryID != nil && Date() < deadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            model.loadCollins()
            print("DICTIONARY_DOWNLOAD_CHECK \(model.dictionaryDownloadMessage) ready=\(model.ecdictReady) selected=\(model.dictionaryTitle) text=\(model.definitionText.prefix(80))")
            guard model.ecdictReady, !model.definitionText.isEmpty else { exit(1) }
            return
        }
        if let i = CommandLine.arguments.firstIndex(of: "--render-status") {
            let folder = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : "/tmp/esai-wordbar-status"
            StatusItemPreview.render(to: folder)
            return
        }
        if CommandLine.arguments.contains("--search-check") {
            let model = WordModel()
            model.searchQuery = "academic"
            let started = CFAbsoluteTimeGetCurrent()
            model.refreshSearch()
            print("SEARCH_CHECK matches=\(model.searchMatches.prefix(5)) selected=\(model.searchWord) definition=\(model.definitionText.prefix(60)) elapsed_ms=\(Int((CFAbsoluteTimeGetCurrent() - started) * 1000))")
            guard model.searchWord == "academic", !model.definitionText.isEmpty || !model.collinsHTML.isEmpty else { exit(1) }
            return
        }
        let app = NSApplication.shared
        let delegate = WordbarDelegate()
        app.delegate = delegate
        app.run()
    }
}
