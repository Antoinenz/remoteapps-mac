import Foundation

/// Search matching. Plain substring matching makes Chinese users switch input method and type the
/// full name of 记事本 (Notepad), while typing pinyin initials is the usual habit. This matches:
///
/// - substrings (the original behaviour)
/// - full pinyin (`jishiben` → 记事本)
/// - pinyin initials (`jsb` → 记事本)
///
/// Initials only apply to CJK names, so English names are never split (no `notepad` → `ntpd`).
enum SearchMatcher {
    /// Lowercase pinyin without tones; the original text when it can't be converted.
    private static func pinyin(_ text: String) -> String? {
        let mutable = NSMutableString(string: text) as CFMutableString
        let ok = CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
        guard ok else { return nil }
        let stripped = NSMutableString(string: mutable as String) as CFMutableString
        CFStringTransform(stripped, nil, kCFStringTransformStripCombiningMarks, false)
        return (stripped as String).lowercased()
    }

    /// Pinyin initials, one per word: "记事本" → "jsb", "Google Chrome" → "gc".
    private static func initials(_ text: String) -> String {
        guard let full = pinyin(text) else { return "" }
        // The pinyin is space-separated; take each word's first letter.
        var result = ""
        var atWordStart = true
        for ch in full {
            if ch == " " {
                atWordStart = true
            } else if atWordStart {
                result.append(ch)
                atWordStart = false
            }
        }
        return result
    }

    /// Whether the text has CJK characters; without them, skip the pinyin conversion.
    private static func hasCJK(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)      // Han
                || (0x3040...0x30FF).contains(scalar.value) // Kana
                || (0xAC00...0xD7AF).contains(scalar.value) // Hangul
        }
    }

    /// Match quality, lower ranks first; nil means no match.
    /// 0 prefix, 1 substring, 2 full pinyin, 3 pinyin initials.
    static func score(name: String, query: String) -> Int? {
        let n = name.trimmingCharacters(in: .whitespaces).lowercased()
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !q.isEmpty else { return nil }
        if n.hasPrefix(q) { return 0 }
        if n.contains(q) { return 1 }

        // Only try pinyin when the query is plain ASCII (the user typed Latin letters).
        let queryIsLatin = q.unicodeScalars.allSatisfy { $0.isASCII }
        guard queryIsLatin, hasCJK(name) else { return nil }

        if let full = pinyin(name), full.replacingOccurrences(of: " ", with: "").contains(q) { return 2 }
        if initials(name).hasPrefix(q) { return 3 }
        return nil
    }
}
