import Foundation

/// Terms that automatic speech recognition gets wrong: each entry is the correct term,
/// optionally with the variants usually heard instead and a short description.
/// Written as a Markdown bullet list, one entry per line:
/// `- Term = variant 1, variant 2 | short description`.
public struct Vocabulary: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let term: String
        public let variants: [String]
        public let description: String?

        public init(term: String, variants: [String] = [], description: String? = nil) {
            self.term = term
            self.variants = variants
            self.description = description
        }
    }

    /// Maximum number of variants per term shown to the model in `promptBlock`.
    /// All variants are still replaced deterministically by `correct(_:)`.
    public static let defaultPromptVariantLimit = 3

    /// Precomputed matcher and prompt block, built once per `Vocabulary` instance so repeated
    /// `correct(_:)` calls and LLM requests never recompile the regex.
    private final class Prepared: Sendable {
        let termFor: [String: String]
        let regex: NSRegularExpression?

        init(entries: [Entry]) {
            var termFor: [String: String] = [:]
            for entry in entries {
                for variant in entry.variants { termFor[variant.lowercased()] = entry.term }
            }
            self.termFor = termFor

            let alternatives = termFor.keys.sorted { $0.count > $1.count }
                .map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
            // Letters and digits next to a variant stop the match: whole words only.
            if !alternatives.isEmpty {
                self.regex = try? NSRegularExpression(
                    pattern: "(?<![\\p{L}\\p{N}])(?:\(alternatives))(?![\\p{L}\\p{N}])",
                    options: .caseInsensitive
                )
            } else {
                self.regex = nil
            }
        }
    }

    public static let empty = Vocabulary(text: "")

    /// How to write entries in Markdown. Examples sit inside prose so nothing counts until
    /// the user adds bullet items starting with `- `.
    public static func example(term: String = "Scaleway = scale uai | our EU cloud provider") -> String {
        """
        Names, acronyms and technical words that speech recognition gets wrong. One entry per line, \
        starting with `- `: the correct term, then after `=` the variants usually heard instead \
        (optional, comma-separated), then after `|` a short description (optional). \
        Example: `- \(term)`
        """
    }

    /// Starter content when creating a new Vocabulary Markdown file.
    public static func fileTemplate(
        intro: String? = nil,
        example exampleEntry: String = "Scaleway = scale uai | our EU cloud provider"
    ) -> String {
        var sections = ["# Vocabulary"]
        if let intro, !intro.isEmpty { sections.append(intro) }
        sections.append(example(term: exampleEntry))
        sections.append("Lines that are not entries, like this text, are ignored.")
        return sections.joined(separator: "\n\n") + "\n\n"
    }

    public let entries: [Entry]
    private let prepared: Prepared
    private let cachedPromptBlock: String?
    private let promptVariantLimit: Int

    public init(text: String, promptVariantLimit: Int = Vocabulary.defaultPromptVariantLimit) {
        var seenTerms = Set<String>()
        var seenVariants = Set<String>()
        var entries: [Entry] = []
        for line in text.split(whereSeparator: \.isNewline) where line.hasPrefix("- ") {
            let (rest, description) = Self.split(line.dropFirst(2), on: "|")
            let (term, variants) = Self.split(rest, on: "=")
            // The first entry counts, for a term and for a variant.
            guard !term.isEmpty, seenTerms.insert(term.lowercased()).inserted else { continue }
            let kept = (variants?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) } ?? [])
                .filter { !$0.isEmpty && $0 != term && seenVariants.insert($0.lowercased()).inserted }
            entries.append(Entry(term: term, variants: kept, description: description?.isEmpty == true ? nil : description))
        }
        self.entries = entries
        self.promptVariantLimit = max(0, promptVariantLimit)
        self.prepared = Prepared(entries: entries)
        self.cachedPromptBlock = Self.buildPromptBlock(
            entries: entries,
            context: "names and technical terms the speaker uses",
            variantLimit: self.promptVariantLimit
        )
    }

    public static func == (lhs: Vocabulary, rhs: Vocabulary) -> Bool {
        lhs.entries == rhs.entries
    }

    /// The first terms read from the file, then how many more:
    /// `"Jira, Claude, OpenRouter, Handy and 3 more"`. `nil` if there are none.
    public var preview: String? {
        let terms = entries.map(\.term)
        switch terms.count {
        case 0: return nil
        case 1: return terms[0]
        case 2...4: return terms.dropLast().joined(separator: ", ") + " and " + terms.last!
        default: return terms.prefix(4).joined(separator: ", ") + " and \(terms.count - 4) more"
        }
    }

    /// System prompt instructions for using the Vocabulary when rewriting or summarizing a Transcript.
    /// `nil` if there are no entries.
    public var promptBlock: String? { cachedPromptBlock }

    /// Same as `promptBlock`, with a custom context label (e.g. `"the names and technical terms of this person's meetings"`).
    public func promptBlock(context: String) -> String? {
        Self.buildPromptBlock(entries: entries, context: context, variantLimit: promptVariantLimit)
    }

    private static func buildPromptBlock(entries: [Entry], context: String, variantLimit: Int) -> String? {
        guard !entries.isEmpty else { return nil }
        let lines = entries.map { entry in
            var line = "- \(entry.term)"
            if let description = entry.description { line += ": \(description)" }
            if !entry.variants.isEmpty, variantLimit > 0 {
                let shown = entry.variants.prefix(variantLimit)
                line += " (may be written as \(shown.map { "\"\($0)\"" }.joined(separator: ", ")))"
            }
            return line
        }
        return """
            Vocabulary, \(context):
            \(lines.joined(separator: "\n"))
            The Transcript comes from automatic speech recognition and may spell names and technical terms wrong. \
            A word written as one of the variants listed above is that term: always write the term. \
            For other words use the Vocabulary and the context to write them right, but correct a word only when you are sure; \
            otherwise leave it as it is. Do not bring in a term that nobody said.
            """
    }

    /// Replaces every known variant with its term, whatever its case, whole words only. One pass
    /// with all the variants, longest first, so the longest one wins and a replacement is never
    /// replaced again.
    public func correct(_ text: String) -> String {
        guard let regex = prepared.regex else { return text }
        let termFor = prepared.termFor

        var output = ""
        var cursor = text.startIndex
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let range = Range(match.range, in: text) else { continue }
            output += text[cursor..<range.lowerBound]
            output += termFor[text[range].lowercased()] ?? String(text[range])
            cursor = range.upperBound
        }
        return output + text[cursor...]
    }

    /// The text before the first `separator`, trimmed, and the trimmed text after it, if any.
    private static func split(_ text: some StringProtocol, on separator: Character) -> (String, String?) {
        guard let index = text.firstIndex(of: separator) else {
            return (text.trimmingCharacters(in: .whitespaces), nil)
        }
        return (
            text[..<index].trimmingCharacters(in: .whitespaces),
            text[text.index(after: index)...].trimmingCharacters(in: .whitespaces)
        )
    }
}

/// Reads and caches a `Vocabulary` from a file, reusing the compiled matcher and prompt block
/// whenever the file's content is unchanged. Edits, atomic replacements, and removals take effect
/// on the next `load()`. Unreadable files throw instead of silently substituting outdated terms.
public final class VocabularyStore: @unchecked Sendable {
    private let url: URL
    private let promptVariantLimit: Int
    private let lock = NSLock()
    private var cachedText: String?
    private var cachedVocabulary = Vocabulary.empty
    /// Number of times a non-empty Vocabulary was compiled from new content (useful for tests).
    public private(set) var compileCount = 0

    public init(url: URL, promptVariantLimit: Int = Vocabulary.defaultPromptVariantLimit) {
        self.url = url
        self.promptVariantLimit = promptVariantLimit
    }

    public func load() throws -> Vocabulary {
        let path = url.path(percentEncoded: false)
        guard FileManager.default.fileExists(atPath: path) else {
            return lock.withLock {
                if cachedText != nil {
                    cachedText = nil
                    cachedVocabulary = Vocabulary.empty
                }
                return cachedVocabulary
            }
        }
        let text: String
        do {
            text = try String(contentsOf: url, encoding: .utf8)
        } catch {
            lock.withLock {
                cachedText = nil
                cachedVocabulary = Vocabulary.empty
            }
            throw error
        }
        return lock.withLock {
            if cachedText == text {
                return cachedVocabulary
            }
            let compiled = Vocabulary(text: text, promptVariantLimit: promptVariantLimit)
            cachedText = text
            cachedVocabulary = compiled
            compileCount += 1
            return compiled
        }
    }
}
