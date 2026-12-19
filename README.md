<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-logo-dark.png">
  <img src="assets/oxearth-logo-light.png" alt="OxEarth" width="360">
</picture>

OxEarth is an MIT-licensed Mac menu-bar app that runs desktop and browser tasks from typed or spoken instructions. Use an Accessibility action or a browser control without moving the pointer, or switch to Guide mode and do each step yourself.

[![CI](https://github.com/RohitYajee8076/oxearth/actions/workflows/ci.yml/badge.svg)](https://github.com/RohitYajee8076/oxearth/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/License-MIT-16805B.svg)](LICENSE) [![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-111214.svg)](https://github.com/RohitYajee8076/oxearth/releases/latest)

**[Download for Mac (.dmg · 65 MB standalone)](https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg)** · [Live site](https://rohityajee8076.github.io/oxearth/) · [Release notes](CHANGELOG.md#030---2026-12-18) · [Security](SECURITY.md)

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-hero-dark.png">
  <img src="assets/oxearth-hero-light.png" alt="Sample OxEarth command prompt and menu-bar popover">
</picture>

## Install

Requires an Apple Silicon Mac running macOS 14 or later.

1. Download **[OxEarth-0.3.0-arm64.dmg](https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg)** (~65 MB) and drag **OxEarth** into **Applications**. The disk image bundles a self-contained Python engine — no Terminal setup or separate Python install is needed.
2. Because this release is currently ad-hoc signed (not yet Apple Developer ID notarized), macOS 15+ Gatekeeper will block first launch until you allow it once under **System Settings → Privacy & Security → Open Anyway**.

### Optional CLI installer (macOS, Linux, Windows)

```sh
curl -fsSLo oxearth-install.sh https://rohityajee8076.github.io/oxearth/install.sh
OXEARTH_VERSION=0.3.0 sh ./oxearth-install.sh
```

The CLI installer requires Python 3.9 or later, checks the release wheel against `SHA256SUMS`, and installs `oxearth` into `~/.oxearth/.venv` without `sudo`.

In the app, choose a model under **Settings → Models & Providers**. Grant Accessibility for native actions and Screen Recording for screen context and watches. Microphone and Speech Recognition are optional; skip both if you only type.

### Build from source

Install Apple's Swift 6 Command Line Tools (`xcode-select --install`) and Python 3.9 or later. Full Xcode is not required.

```sh
git clone https://github.com/RohitYajee8076/oxearth.git
cd oxearth
make app
open app/build/OxEarth.app
```

`make install` builds and copies the app into `/Applications`. Keep the checkout and `.venv` in place; the source-built app uses that engine. Use [`.env.example`](.env.example) if you prefer to configure the CLI with environment variables.

## Shortcuts

| Shortcut | Action |
|---|---|
| **`⌥Space`** (Option+Space) | Open the prompt. Use **`⌘⇧O`** if another app takes the default shortcut. |
| **Hold Right Option** | Push-to-Talk. Pause mid-sentence without a silence cutoff; release to submit. |
| **“Hey Earth”** | Start hands-free dictation when wake listening is enabled. Wake detection runs on the Mac. |
| **`Esc×2`** | Stop running work and voice input. Press twice within one second. |
| Say **`quit`**, press **`⌘Q`** in OxEarth, or run **`oxearth quit`** | Quit the app and its engine. |

Change the prompt shortcut in **Settings → Shortcuts**, or choose **Prompt** from the menu-bar popover.

## What's in v0.3.0

- **Cursor-free Background mode.** Supported native actions go to the target app through Accessibility or process-targeted input. Background mode won't move the physical pointer as a fallback. Use Drive for steps that need physical input.
- **Live Chrome and Edge control.** The browser lane can attach to a local Chrome or Edge DevTools session and work on page elements without desktop mouse clicks. Profile selection by name is for Chrome.
- **Parallel Orbits and Ambient Watchers.** Run independent jobs side by side. Start a watch from the menu-bar popover; unchanged screen or page checks do not call the model.
- **MCP Tool Fusion.** Use tools from configured Model Context Protocol (MCP) servers during a task. External calls need approval. OxEarth can also expose saved workflows to an MCP client.
- **Password blackout.** Black out detected sensitive fields by rectangle before encoding a frame. Hold the whole frame when secure input is active or the capture cannot be cleared.
- **Step-by-step Guide mode.** Show the next action without taking it for you. Dry Run previews actions; Drive can take over the pointer.
- **Models and speech.** Use Gemini, OpenAI, Anthropic, DeepSeek, or local Ollama. On-device Apple dictation is built in; the engine also supports optional local ONNX speech-to-text.
- **Settings and History.** Seven settings tabs cover General, Voice, Models & Providers, Safety & Egress, Shortcuts, Privacy, and About & Updates. History is kept on your Mac.
- **Test harness.** `FixtureApp` exercises real macOS Accessibility behavior in end-to-end scenarios. The separate pointer benchmark measured **0.84 pt** maximum coordinate round-trip error across four display layouts, not model click accuracy.

<img src="assets/oxearth-hook-demo.gif" alt="Illustration of browser and desktop tasks running side by side" width="760">

## How it works

1. The app captures screen context locally and checks for sensitive fields before sharing an image.
2. The model streams one command per line. OxEarth can check and dispatch a complete line before the rest of the response arrives.
3. Actions go through the local safety policy. A high-risk action, such as sending a message, waits for approval.
4. The engine checks the result and waits for relevant screen or page changes, within a time limit.

## OxEarth, Freefall, and OpenAI Skydive

![OxEarth, Freefall, and OpenAI Skydive comparison](assets/oxearth-compare.png)

| Project | Where it runs | Why pick it |
|---|---|---|
| **OxEarth** | Open-source Mac app with a choice of hosted or local models | Parallel browser and desktop tasks, local watches, and a mode that guides rather than acts. |
| **[Freefall](https://freefall.run/)** | Open-source Mac voice companion | Voice-driven Mac control with background actions and on-device speech. |
| **[OpenAI Skydive](https://openai.com/index/meet-skydive/)** | Computer use in the ChatGPT Mac app | Run computer tasks from ChatGPT instead of configuring a separate model endpoint. |

## What leaves your Mac

OxEarth has no telemetry or hosted relay. An active task can send your prompt and relevant screen, app, or page context directly to the configured model. A local model keeps those model requests local; websites and connected tools can still receive requests. Voice audio stays local by default, but the transcript is task text. Review [the security policy](SECURITY.md) before using a hosted endpoint or adding an external tool.

## MCP and development

- To expose saved workflows, run `oxearth mcp --print-config --flows-dir "$PWD/flows"` and add the output to your MCP client. Use an absolute workflows path so the client's working directory doesn't matter.
- To connect external tools, configure trusted servers in `~/.oxearth/mcp_servers.json`. Worktree configuration is not loaded.
- Run `make test` for Python and Swift tests, `make bench-clocks` for offline engine timings, or `make bench-pointer` for the coordinate check. See [BENCHMARKS.md](BENCHMARKS.md) for what the numbers mean.
- See [CONTRIBUTING.md](CONTRIBUTING.md) to work on the project, and [LICENSE](LICENSE) for the MIT terms.
