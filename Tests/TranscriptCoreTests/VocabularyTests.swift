import Foundation
import Testing
import TranscriptCore

@Suite("Vocabulary")
struct VocabularyTests {
    @Test("parses full entries, ignores prose, and deduplicates terms and variants")
    func parsing() {
        let vocabulary = Vocabulary(text: """
            My words:
            - Jira = gira, ira | the issue tracker at work
            Not an entry = ignored
            - Claude = cloud, gira,, ,Claude
            - jira = ira
            -
            - = orphan
            """)
        #expect(vocabulary.entries == [
            Vocabulary.Entry(term: "Jira", variants: ["gira", "ira"], description: "the issue tracker at work"),
            Vocabulary.Entry(term: "Claude", variants: ["cloud"]),
        ])
    }

    @Test("preview lists up to four terms and counts the rest")
    func preview() {
        #expect(Vocabulary.empty.preview == nil)
        #expect(Vocabulary(text: "- Jira").preview == "Jira")
        #expect(Vocabulary(text: "- Jira\n- Claude").preview == "Jira and Claude")
        #expect(Vocabulary(text: "- Jira\n- Claude\n- OpenRouter").preview == "Jira, Claude and OpenRouter")
        let six = (1...6).map { "- Term\($0)" }.joined(separator: "\n")
        #expect(Vocabulary(text: six).preview == "Term1, Term2, Term3, Term4 and 2 more")
    }

    @Test("fileTemplate explains syntax without adding entries")
    func fileTemplate() {
        let template = Vocabulary.fileTemplate(intro: "Used in speech.", example: "Jira = gira | issue tracker")
        #expect(template.hasPrefix("# Vocabulary\n\nUsed in speech.\n"))
        #expect(Vocabulary(text: template).entries.isEmpty)
        #expect(Vocabulary(text: template + "- Jira = ira\n").entries.map(\.term) == ["Jira"])
    }

    @Test("correct replaces variants case-insensitively, whole words only, longest first")
    func correct() {
        let vocabulary = Vocabulary(text: """
            - Claude Code = cloud code
            - Claude = cloud
            - Jira = ira, gira
            """)
        #expect(vocabulary.correct("Uso CLOUD code, cloud e IRA, ma Lira e girare restano.") == "Uso Claude Code, Claude e Jira, ma Lira e girare restano.")
    }

    @Test("promptBlock caps variants at 3 and includes anti-hallucination rule, while correct still replaces all")
    func promptBlockRules() throws {
        let vocabulary = Vocabulary(text: "- Scaleway = scale uai, skaleway, scale way, scaluei | EU cloud")
        let block = try #require(vocabulary.promptBlock)
        #expect(block.contains(#"- Scaleway: EU cloud (may be written as "scale uai", "skaleway", "scale way")"#))
        #expect(!block.contains("scaluei"))
        #expect(block.contains("always write the term"))
        #expect(block.contains("Do not bring in a term that nobody said."))
        #expect(vocabulary.correct("scaluei") == "Scaleway")

        let custom = try #require(vocabulary.promptBlock(context: "the names of this person's meetings"))
        #expect(custom.hasPrefix("Vocabulary, the names of this person's meetings:"))
    }

    @Test("VocabularyStore caches unchanged files, reloads edits, clears removals, and throws on unreadable files")
    func storeCaching() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "TranscriptCore-vocab-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }

        let file = folder.appending(path: "vocabulary.md")
        let store = VocabularyStore(url: file)

        #expect(try store.load().entries.isEmpty)
        #expect(store.compileCount == 0)

        try "- Jira = ira".write(to: file, atomically: true, encoding: .utf8)
        #expect(try store.load().correct("ira") == "Jira")
        #expect(store.compileCount == 1)

        #expect(try store.load().correct("ira") == "Jira")
        #expect(store.compileCount == 1)

        try "- Scaleway = scale uai".write(to: file, atomically: true, encoding: .utf8)
        #expect(try store.load().correct("scale uai") == "Scaleway")
        #expect(store.compileCount == 2)

        try FileManager.default.removeItem(at: file)
        #expect(try store.load().entries.isEmpty)

        // Invalid UTF-8 bytes must throw instead of returning stale data.
        try Data([0xFF, 0xFE]).write(to: file)
        #expect(throws: (any Error).self) { try store.load() }
    }
}
