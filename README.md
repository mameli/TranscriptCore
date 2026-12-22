# TranscriptCore

Shared Swift core for speech-to-text apps (e.g. [Dimmela](https://github.com/mameli/Dimmela) and [Takku](https://github.com/mameli/Takku)) covering:

- **`Vocabulary` & `VocabularyStore`**: Markdown vocabulary parsing, precompiled whole-word longest-first replacement, file caching, and unified LLM prompt instructions (with variant cap and anti-hallucination rule).
- **`ChatClient` & `RetryPolicy`**: OpenAI-compatible `/chat/completions` and `/responses` client with configurable retry policies (`.interactive` / `.batch`), `Retry-After` support, `<think>` stripping, Mistral chunk content decoding, and transport wrapping (`withTransport`).
- **`AgentCLI` & `AgentCLI.Runner`**: Unified runner for user-installed coding agent CLIs (`codex`, `copilot`, `claude`, `opencode`, `pi`, `mu`, `antigravity`) isolated with `AppIdentity`.
- **`ProviderAPI`, `ReasoningEffort`, `ProviderEndpoint`, `ExtraParameters`**: Shared provider configuration, URL validation (HTTPS or loopback only), and JSON parameter merging.
- **`Error.logCode` & `LogRedaction`**: Helpers for redacting paths and URLs in public bug reports.

## Design principles

- **Typed errors, no app branding**: Failures are typed enums so host apps can map them to their own localized copy and Settings paths.
- **Explicit policy, zero duplication**: Real UX differences (retry schedule, CLI timeout, `AppIdentity`) are injected explicitly instead of forked.
- **Swift 6 strict concurrency**: All types are `Sendable` and built with `swift-tools-version: 6.0` targeting macOS 15+.

## Requirements

- macOS 15+
- Swift 6.0+

## Testing

```bash
swift test
```

## License

MIT — Copyright (c) 2026 Filippo Mameli
