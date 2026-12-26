import Foundation

/// Sanitises individual filesystem path components according to `SPEC.md` §5.
public enum FilenameSanitiser {
    /// Sanitises a single path component (never pass a multi-component relative path).
    /// Returns `nil` when the sanitised component is empty, `.`, or `..`.
    public static func sanitiseComponent(_ input: String) -> String? {
        var replacedColon = false
        var previousWasColonSeparator = false
        var buffer = String()
        buffer.reserveCapacity(input.count + 8)

        for scalar in input.unicodeScalars {
            // Normalise whitespace scalars (incl. tab/newline) to ASCII space before dropping other control chars.
            if scalar.properties.isWhitespace {
                if previousWasColonSeparator {
                    // Collapse whitespace immediately following a replaced colon so `A::B` and `A: :B` become `A - B`.
                    continue
                }
                buffer.append(" ")
                continue
            }

            // Drop `/` (U+002F), NUL (U+0000), and non-whitespace ASCII control characters (U+0001–U+001F, U+007F).
            let value = scalar.value
            if value == 0x002F || value <= 0x001F || value == 0x007F {
                continue
            }

            if scalar == ":" {
                replacedColon = true
                if !previousWasColonSeparator {
                    buffer.append(" - ")
                    previousWasColonSeparator = true
                }
                continue
            }

            previousWasColonSeparator = false
            buffer.unicodeScalars.append(scalar)
        }

        // Collapse consecutive whitespace to a single ASCII space and trim ends.
        var result = collapseWhitespace(buffer)

        if replacedColon {
            // Trim orphan hyphen separators produced by leading/trailing colons (e.g. `:Title`, `Title:`, `::`).
            var changed = true
            while changed {
                changed = false
                if result == "-" {
                    return nil
                }
                if result.hasPrefix("- ") {
                    result = String(result.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
                if result.hasSuffix(" -") {
                    result = String(result.dropLast(2)).trimmingCharacters(in: .whitespaces)
                    changed = true
                }
            }
        }

        guard !result.isEmpty, result != ".", result != ".." else {
            return nil
        }
        return result
    }

    private static func collapseWhitespace(_ string: String) -> String {
        var output = String()
        output.reserveCapacity(string.count)
        var inWhitespace = true // Trim leading whitespace.

        for ch in string {
            if ch.isWhitespace {
                if !inWhitespace {
                    output.append(" ")
                    inWhitespace = true
                }
            } else {
                output.append(ch)
                inWhitespace = false
            }
        }

        if output.hasSuffix(" ") {
            output.removeLast()
        }
        return output
    }
}
