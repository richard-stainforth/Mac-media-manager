import Foundation

/// Parsed ISO 639-1 language code and optional Plex subtitle modifiers (e.g. `forced`, `sdh`, `hi`, `cc`).
public struct ParsedSubtitleLanguage: Sendable, Equatable {
    public var languageCode: String
    public var modifiers: [String]
    public var needsReview: Bool

    public var combinedTag: String {
        if modifiers.isEmpty {
            return languageCode
        }
        return ([languageCode] + modifiers).joined(separator: ".")
    }

    public init(languageCode: String, modifiers: [String] = [], needsReview: Bool = false) {
        self.languageCode = languageCode
        self.modifiers = modifiers
        self.needsReview = needsReview
    }
}

/// Extracts ISO 639-1 subtitle language codes and Plex modifiers from subtitle filenames.
public struct SubtitleLanguageParser: Sendable {
    private static let modifierTokens: Set<String> = ["forced", "sdh", "hi", "cc"]
    private static let unknownTokens: Set<String> = ["und", "unk", "unknown"]

    private static let languageMap: [String: String] = [
        // English
        "en": "en", "eng": "en", "english": "en",
        // French
        "fr": "fr", "fre": "fr", "fra": "fr", "french": "fr",
        // Spanish
        "es": "es", "spa": "es", "spanish": "es",
        // German
        "de": "de", "ger": "de", "deu": "de", "german": "de",
        // Italian
        "it": "it", "ita": "it", "italian": "it",
        // Portuguese
        "pt": "pt", "por": "pt", "portuguese": "pt",
        // Dutch
        "nl": "nl", "dut": "nl", "nld": "nl", "dutch": "nl",
        // Russian
        "ru": "ru", "rus": "ru", "russian": "ru",
        // Japanese
        "ja": "ja", "jpn": "ja", "japanese": "ja",
        // Chinese
        "zh": "zh", "chi": "zh", "zho": "zh", "chinese": "zh", "mandarin": "zh", "cantonese": "zh",
        // Korean
        "ko": "ko", "kor": "ko", "korean": "ko",
        // Arabic
        "ar": "ar", "ara": "ar", "arabic": "ar",
        // Hindi (2-letter `hi` is reserved for hearing-impaired modifier; match 3-letter/full name)
        "hin": "hi", "hindi": "hi",
        // Nordic
        "sv": "sv", "swe": "sv", "swedish": "sv",
        "no": "no", "nor": "no", "nob": "no", "nno": "no", "norwegian": "no",
        "da": "da", "dan": "da", "danish": "da",
        "fi": "fi", "fin": "fi", "finnish": "fi",
        "is": "is", "ice": "is", "isl": "is", "icelandic": "is",
        // Central & Eastern European
        "pl": "pl", "pol": "pl", "polish": "pl",
        "cs": "cs", "cze": "cs", "ces": "cs", "czech": "cs",
        "sk": "sk", "slo": "sk", "slk": "sk", "slovak": "sk",
        "hu": "hu", "hun": "hu", "hungarian": "hu",
        "ro": "ro", "rum": "ro", "ron": "ro", "romanian": "ro",
        "bg": "bg", "bul": "bg", "bulgarian": "bg",
        "uk": "uk", "ukr": "uk", "ukrainian": "uk",
        "hr": "hr", "hrv": "hr", "croatian": "hr",
        "sr": "sr", "srp": "sr", "serbian": "sr",
        "sl": "sl", "slv": "sl", "slovenian": "sl",
        "et": "et", "est": "et", "estonian": "et",
        "lv": "lv", "lav": "lv", "latvian": "lv",
        "lt": "lt", "lit": "lt", "lithuanian": "lt",
        // Mediterranean & Middle East
        "el": "el", "gre": "el", "ell": "el", "greek": "el",
        "tr": "tr", "tur": "tr", "turkish": "tr",
        "he": "he", "heb": "he", "hebrew": "he",
        "fa": "fa", "per": "fa", "fas": "fa", "persian": "fa", "farsi": "fa",
        // Asian
        "th": "th", "tha": "th", "thai": "th",
        "vi": "vi", "vie": "vi", "vietnamese": "vi",
        "id": "id", "ind": "id", "indonesian": "id",
        "ms": "ms", "may": "ms", "msa": "ms", "malay": "ms",
        "tl": "tl", "tgl": "tl", "tagalog": "tl", "fil": "tl", "filipino": "tl",
        "ur": "ur", "urd": "ur", "urdu": "ur",
        "bn": "bn", "ben": "bn", "bengali": "bn",
        "ta": "ta", "tam": "ta", "tamil": "ta",
        "te": "te", "tel": "te", "telugu": "te",
        "ml": "ml", "mal": "ml", "malayalam": "ml",
        "kn": "kn", "kan": "kn", "kannada": "kn",
        "mr": "mr", "mar": "mr", "marathi": "mr",
        "gu": "gu", "guj": "gu", "gujarati": "gu",
        "pa": "pa", "pan": "pa", "punjabi": "pa",
        // Iberian & Celtic & African
        "ca": "ca", "cat": "ca", "catalan": "ca",
        "eu": "eu", "baq": "eu", "eus": "eu", "basque": "eu",
        "gl": "gl", "glg": "gl", "galician": "gl",
        "ga": "ga", "gle": "ga", "irish": "ga",
        "cy": "cy", "wel": "cy", "cym": "cy", "welsh": "cy",
        "af": "af", "afr": "af", "afrikaans": "af",
        "sw": "sw", "swa": "sw", "swahili": "sw"
    ]

    private static let separators = CharacterSet(charactersIn: "._ ()[]")

    public init() {}

    public func parse(filename: String, videoStem: String? = nil) -> ParsedSubtitleLanguage {
        let (stem, _) = stripSubtitleExtension(from: filename)

        let remainder: String
        let matchedVideoStem: Bool
        if let videoStem, !videoStem.isEmpty, let sliced = slicePrefix(videoStem, from: stem) {
            remainder = sliced
            matchedVideoStem = true
        } else {
            remainder = stem
            matchedVideoStem = false
        }

        let tokens = remainder
            .components(separatedBy: Self.separators)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }

        guard !tokens.isEmpty else {
            return ParsedSubtitleLanguage(languageCode: "und", modifiers: [], needsReview: true)
        }

        var detectedLanguage: String?
        var detectedModifiers: [String] = []
        var sawUnknownMarker = false

        if matchedVideoStem {
            for token in tokens {
                if Self.modifierTokens.contains(token) {
                    appendUnique(token, to: &detectedModifiers)
                } else if Self.unknownTokens.contains(token) {
                    sawUnknownMarker = true
                } else if detectedLanguage == nil, let code = resolveLanguageCode(token) {
                    detectedLanguage = code
                }
            }
        } else {
            // Without a matched video stem, inspect trailing tokens from the end so title words are not misread.
            var reversedModifiers: [String] = []
            for token in tokens.reversed() {
                if Self.modifierTokens.contains(token) {
                    appendUnique(token, to: &reversedModifiers)
                } else if Self.unknownTokens.contains(token) {
                    sawUnknownMarker = true
                    break
                } else if detectedLanguage == nil, let code = resolveLanguageCode(token) {
                    detectedLanguage = code
                } else {
                    break
                }
            }
            detectedModifiers = reversedModifiers.reversed()
        }

        if let detectedLanguage, !sawUnknownMarker {
            return ParsedSubtitleLanguage(
                languageCode: detectedLanguage,
                modifiers: detectedModifiers,
                needsReview: false
            )
        }

        return ParsedSubtitleLanguage(
            languageCode: "und",
            modifiers: detectedModifiers,
            needsReview: true
        )
    }

    private func stripSubtitleExtension(from filename: String) -> (stem: String, ext: String?) {
        let base = ReleaseTokenRules.lastPathComponent(filename)
        guard let dot = base.lastIndex(of: "."), dot != base.startIndex else {
            return (base, nil)
        }
        let ext = String(base[base.index(after: dot)...])
        if ReleaseTokenRules.subtitleExtensions.contains(ext.lowercased()) {
            return (String(base[..<dot]), ext)
        }
        return (base, nil)
    }

    private func slicePrefix(_ videoStem: String, from subtitleStem: String) -> String? {
        let cleanVideoStem = videoStem.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanVideoStem.isEmpty else { return nil }

        guard let prefixRange = subtitleStem.range(of: cleanVideoStem, options: [.anchored, .caseInsensitive]) else {
            return nil
        }
        if prefixRange.upperBound == subtitleStem.endIndex {
            return ""
        }

        let boundaryChar = subtitleStem[prefixRange.upperBound]
        let validBoundary = boundaryChar == "." || boundaryChar == "_" || boundaryChar == "-"
            || boundaryChar == " " || boundaryChar == "(" || boundaryChar == "["
        guard validBoundary else { return nil }

        return String(subtitleStem[subtitleStem.index(after: prefixRange.upperBound)...])
    }

    private func resolveLanguageCode(_ token: String) -> String? {
        if let direct = Self.languageMap[token] {
            return direct
        }
        // Handle hyphenated BCP-47 tags such as `en-us`, `pt-br`, `es-419`, `zh-hans`.
        if let hyphen = token.firstIndex(of: "-") {
            let primary = String(token[..<hyphen])
            if let code = Self.languageMap[primary] {
                return code
            }
        }
        return nil
    }

    private func appendUnique(_ value: String, to list: inout [String]) {
        if !list.contains(value) {
            list.append(value)
        }
    }
}
