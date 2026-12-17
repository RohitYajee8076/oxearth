# Changelog

## [Unreleased]

## [0.3.0] - 2026-12-18

### Added

- Apple Silicon Mac disk image. The separate CLI installer supplies the Python engine.
- Cursor-free native Background mode for supported actions, live Chrome and Edge control, and Chrome profile selection.
- Guide mode shows the next step so you can perform it yourself.
- Gemini, OpenAI, Anthropic, DeepSeek, and Ollama connections; optional local ONNX speech-to-text.
- Right Option Push-to-Talk with no silence cutoff, “Hey Earth” wake listening, and `⌥Space` to open the prompt (`⌘⇧O` backup).
- Seven Settings tabs, a task History window, and `oxearth quit`.
- A real macOS `FixtureApp` harness and a pointer round-trip benchmark. The largest measured coordinate error was 0.84 pt.

### Changed

- Parallel Orbits, Ambient Watchers, and external MCP tools share the companion's task and approval flow.

### Security

- Detected sensitive fields can be blacked out by rectangle. Capture still withholds the full frame when secure input is active or it can't verify that capture is safe.

## [0.2.0] - 2026-12-17

- Added the native SwiftUI menu-bar app, command pill, guided setup, and on-device dictation.
- Added parallel browser tasks, local screen and browser watches, reactive frame settling, private habit memory, and MCP tool fusion.
- Added the local app-to-engine protocol, with mutual authentication and support for both v1 and v2.
- Added fail-closed action checks, frame-bound approvals, password capture holds, and `Esc` twice to stop.
- Added the static site, app asset rendering, and stable local signing for development builds.

## [0.1.0] - 2026-12-17

- Initial CLI for recording and replaying `.oxflow.yaml` workflows.
- Local web Studio, stdio MCP server, an action safety gate, and secret redaction.

[Unreleased]: https://github.com/RohitYajee8076/oxearth/compare/v0.3.0...HEAD
[0.3.0]: https://github.com/RohitYajee8076/oxearth/releases/tag/v0.3.0
[0.2.0]: https://github.com/RohitYajee8076/oxearth/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/RohitYajee8076/oxearth/releases/tag/v0.1.0
