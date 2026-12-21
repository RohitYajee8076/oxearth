<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-logo-dark.png">
  <img src="assets/oxearth-logo-light.png" alt="OxEarth" width="380">
</picture>

### Talk to your Mac. Control native apps, live Chrome/Edge tabs, and web canvases in parallel — with your own models and local privacy controls.

[![CI](https://github.com/RohitYajee8076/oxearth/actions/workflows/ci.yml/badge.svg)](https://github.com/RohitYajee8076/oxearth/actions/workflows/ci.yml)
[![CodeQL](https://github.com/RohitYajee8076/oxearth/actions/workflows/codeql.yml/badge.svg)](https://github.com/RohitYajee8076/oxearth/actions/workflows/codeql.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-16805B.svg)](LICENSE)
[![macOS 14+ Apple Silicon](https://img.shields.io/badge/macOS-14%2B%20Apple%20Silicon-111214.svg)](https://github.com/RohitYajee8076/oxearth/releases/latest)
[![Python 3.11+](https://img.shields.io/badge/Python-3.11%2B-2864AA.svg)](pyproject.toml)

[**Download for Mac (.dmg · 65 MB standalone)**](https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg) · [**Live Website**](https://rohityajee8076.github.io/oxearth/) · [**Benchmarks**](BENCHMARKS.md) · [**Security**](SECURITY.md) · [**Release Notes**](CHANGELOG.md#030---2026-12-18)

<br>

<img src="assets/oxearth-hook-demo.gif" alt="OxEarth running parallel browser and desktop tasks on macOS" width="820">

<br><br>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-hero-dark.png">
  <img src="assets/oxearth-hero-light.png" alt="OxEarth Command Pill and menu-bar popover" width="820">
</picture>

</div>

---

## Why OxEarth?

Most AI desktop agents hijack your cursor, block you from working while they run one slow step at a time, lock you into a single cloud subscription, and upload raw screenshots with zero password masking.

**OxEarth** is a free, MIT-licensed native **macOS SwiftUI + Python** desktop companion built to give you real control:

<div align="center">
  <img src="assets/oxearth-capabilities.png" alt="OxEarth capabilities overview" width="820">
</div>

- **Parallel Autonomous Orbits:** Run independent desktop, browser, and MCP jobs side by side instead of waiting on one serial loop.
- **Smart Background + Browser/Canvas Execution:** Native Mac apps (`Notes`, `Finder`, `TextEdit`) run via macOS Accessibility and process-targeted input without moving your pointer. Multi-process web browsers and canvases (`Chrome`, `Firefox`, `Safari`, `Excalidraw`, `JS Paint`, `Freeform`, online code editors) automatically receive smooth HID clicks, drags, multi-point `stroke` curves, `hold`/`release` modifiers, and clipboard pastes — restoring your cursor immediately in Background mode.
- **Live Chrome & Edge CDP Control:** Attach to a local Chrome/Edge DevTools session to read and act on DOM elements cleanly, with dynamic Chrome profile discovery by name or email.
- **Precision Multi-App Planning:** Built-in **2× Retina `inspect` region zoom**, in-task **`task` checklists & `note` working scratchpad**, **~10 fps decoupled event-driven ScreenCaptureKit streaming**, and **window occlusion detection (`off_target_window`)** so complex multi-app workflows stay accurate across turns.
- **0-Token Ambient Screen Watchers:** Watch a window title, screen region, or page for a condition locally — unchanged frames spend **zero model tokens**.
- **Voice, Push-to-Talk & Live Duplex:** Built-in on-device Apple dictation, **Hold Right Option** Push-to-Talk (zero mid-sentence silence cutoffs), local **"Hey Earth"** wake phrase, optional local ONNX STT, **Speculative Early STT**, and end-to-end **Gemini Live / OpenAI Realtime** full-duplex voice sessions with local barge-in.
- **MCP Tool Fusion & Saved Workflows:** Call tools from configured Model Context Protocol (MCP) servers mid-task (with approval on external/mutating calls), or pin verified workflows as reusable `.oxflow.yaml` routines and expose them to any MCP client.
- **Rectangle-Level Password Blackout:** Detected password, OTP, and card fields are painted opaque black in pixels **before** JPEG encoding. Secure input, password managers, and auth dialogs hold capture completely.
- **Bring Any Model (Cloud or 100% Local):** Works with **OpenAI**, **Anthropic Claude**, **Google Gemini**, **DeepSeek**, **OpenRouter**, **Ollama / LM Studio / vLLM**, and any custom **OpenAI-compatible / LiteLLM** gateway (with automatic non-streaming fallback if an enterprise proxy blocks SSE).

---

## Quick Start & How to Use

### 1. Install (1-Click Standalone Mac App)

Requires an **Apple Silicon Mac running macOS 14 (Sonoma) or later**.

1. Download **[OxEarth-0.3.0-arm64.dmg](https://github.com/RohitYajee8076/oxearth/releases/latest/download/OxEarth-0.3.0-arm64.dmg)** (~65 MB).
2. Open the `.dmg` and drag **OxEarth** into **Applications**.
   - The app bundles its own isolated, relocatable Python 3.12 engine inside `OxEarth.app` — **no Terminal commands or separate Python install needed**.
3. First launch on macOS 15+: because this build is currently ad-hoc signed (not yet Apple Developer ID notarized), macOS Gatekeeper will prompt on first launch — open **System Settings → Privacy & Security → Open Anyway** once.

<details>
<summary><strong>Option B: CLI Installer (macOS, Linux, Windows)</strong></summary>

```sh
curl -fsSLo oxearth-install.sh https://rohityajee8076.github.io/oxearth/install.sh
OXEARTH_VERSION=0.3.0 sh ./oxearth-install.sh
```

Requires Python 3.11+ (or 3.9+), verifies the release wheel against `SHA256SUMS`, and installs `oxearth` into `~/.oxearth/.venv` without `sudo`.

</details>

<details>
<summary><strong>Option C: Build from Source (No Xcode Required)</strong></summary>

Requires Apple's Swift 6 Command Line Tools (`xcode-select --install`) and Python 3.11+. Full Xcode is not required.

```sh
git clone https://github.com/RohitYajee8076/oxearth.git
cd oxearth
make app
open app/build/OxEarth.app
```

Run `make install` to build and sign into `/Applications/OxEarth.app` using a persistent local signing certificate so macOS permissions survive rebuilds. See [`.env.example`](.env.example) for environment-variable configuration.

</details>

### 2. First-Run Onboarding & Permissions

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-onboarding-dark.png">
    <img src="assets/oxearth-onboarding-light.png" alt="OxEarth guided onboarding wizard" width="760">
  </picture>
</div>

1. **Grant Accessibility** (*System Settings → Privacy & Security → Accessibility*) — required for native app inspection, typing, clicking, and password-field checks.
2. **Grant Screen Recording** (*System Settings → Privacy & Security → Screen & System Audio Recording*) — required for screen context, Retina `inspect` zoom, and Ambient Watchers.
3. **Microphone & Speech Recognition** — optional (skip both if you only type).
4. **Pick Your Model** under **Settings (`⌘,`) → Models & Providers** — paste your API key (stored in macOS Keychain, never logged) or point to local **Ollama (`http://127.0.0.1:11434/v1`)**.

### 3. Control Everything From the Menu Bar or Command Pill

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-popover-dark.png">
    <img src="assets/oxearth-popover-light.png" alt="OxEarth menu-bar popover with Parallel Orbits and Ambient Watchers" width="760">
  </picture>
</div>

| Shortcut / Trigger | What It Does |
|---|---|
| **`⌥Space`** *(or **`⌘⇧O`** backup)* | Open or hide the floating **Command Pill** from any app. |
| **Hold Right Option (`⌥`)** | **Push-to-Talk:** speak naturally and pause mid-sentence without a cutoff; release to send. |
| **Say `"Hey Earth"`** | Hands-free on-device wake listening (when enabled in **Settings → Voice**). |
| **`Esc × 2`** *(within 1 second)* | **Emergency Kill Switch:** stops all active orbits, releases any held keys/mouse buttons immediately, and cancels voice input. |
| **`⌘,`** *(in OxEarth)* | Open the 7-tab **Settings** window (General, Voice, Models & Providers, Safety & Egress, Shortcuts, Privacy, About & Updates). |
| **Say `quit`**, **`⌘Q`**, or `oxearth quit` | Cleanly quit OxEarth and shut down its local engine. |

### 4. Four Operating Modes

| Mode | Behavior | Best For |
|---|---|---|
| **Background** *(default)* | Acts on native Mac apps via Accessibility / process events without stealing your cursor; uses fast cursor-restoring HID for web canvases and browser code editors. | Everyday multitasking, research, Notes, coding, diagramming. |
| **Drive** | Uses the physical HID cursor directly with window-occlusion checks (`off_target_window`) and automatic user mouse-takeover protection (`>80 px` physical move stops driving). | Full-screen canvas drawing, complex drag-and-drop workflows. |
| **Guide** | **Never clicks or types.** Draws numbered step rings, arrows, and label cards on screen and waits for you to complete each step. | Learning a new app, sensitive account settings, walkthroughs. |
| **Dry Run** | Plans and highlights every step visually without posting any OS input or external calls. | Previewing a workflow before running it live. |

### 5. What You Can Ask OxEarth to Do

- **Multi-app research, coding & Notes:** *"Open Chrome, research dynamic programming interview problems, write & test a Python Coin Change solution in an online compiler, then save the full problem, explanation, and verified code in Apple Notes."*
- **Live diagrams & canvas drawing:** *"Open Excalidraw and draw a complete Music Recommendation System HLD diagram with Client Apps, API Gateway, microservices, databases, Kafka/Spark pipeline, and labeled arrows."*
- **Drawing & sketching:** *"Open jspaint.app and draw a cat face with ears, eyes, nose, and whiskers."* (Uses batched smooth `stroke` & `drag` paths in milliseconds.)
- **Parallel browser + desktop work:** Kick off a Chrome research orbit while running a local Finder/Notes task in parallel — track every step and clock in the popover.
- **0-token Ambient Watchers:** *"Watch this browser window and alert me when the deploy finishes."*
- **Readable Answer Cards:** Ask any on-screen question and get a formatted markdown `answer` card without leaving your current window.

---

## Visual Companion States & Architecture

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-states-dark.png">
    <img src="assets/oxearth-states-light.png" alt="OxEarth Meridian Orb companion states" width="820">
  </picture>
</div>

<br>

<div align="center">
  <img src="assets/oxearth-how-it-works.png" alt="How OxEarth works: capture, streaming 1-line grammar, safety gate, reactive settle" width="820">
</div>

1. **Local Screen Capture & Privacy Filter:** Continuous ScreenCaptureKit streaming (`FrameGate` dirty-rect diffing) feeds decoupled ~10 fps pixel updates and checks `SecureFieldMask` before any frame is encoded.
2. **Streaming 1-Line Grammar:** The planner streams compact commands (`open`, `chrome`, `press #N`, `fill #N`, `click`, `drag`, `stroke`, `hold`/`release`, `inspect`, `task`, `note`, `box`/`arrow`/`step`/`label`, `answer`, `cdp`, `mcp`) and dispatches each line while the model is still writing.
3. **Local Safety Gate & Inline Approval:** Destructive actions, external sends, shell commands, and high-risk MCP calls pause for an explicit **Confirm Pill** bound to the live screen frame hash.
4. **Batched Execution & Reactive Verification:** Intermediate `stroke`/`drag`/queued actions execute in milliseconds (~25–100 ms), followed by a crisp post-batch frame refresh and verified readback/completion check (`FastDecider`).

---

## Privacy, Security & Human Approval

<div align="center">
  <img src="assets/oxearth-privacy-flow.png" alt="OxEarth privacy architecture and password blackout flow" width="820">
</div>

<br>

<div align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="assets/oxearth-confirm-dark.png">
    <img src="assets/oxearth-confirm-light.png" alt="OxEarth Confirm Pill for high-risk actions" width="760">
  </picture>
</div>

- **Zero Telemetry, Zero Cloud Relay:** OxEarth has no hosted backend. Active tasks send your prompt and masked screen context directly to the model provider you choose — use **Ollama / LM Studio / vLLM** to keep 100% of model traffic on your Mac.
- **Pixel-Level Password Blackout:** Detected `AXSecureTextField`, password, OTP, and card fields are blacked out by rectangle before JPEG encoding. Password managers (`1Password`, `Bitwarden`, `Apple Passwords`, `KeePassXC`, etc.), `IsSecureEventInputEnabled`, and system auth dialogs hold the entire frame.
- **Egress Allowlist & Private Apps:** Restrict outbound model hosts in **Settings → Safety & Egress** (`~/.oxearth/egress_policy.json`) and exclude sensitive apps completely under **Settings → Privacy**.
- **Terminal & Held-Input Safety:** `TerminalBufferGuard` inspects shell input before submission, `ActingLock` prevents overlapping foreground sessions, and `releaseAllHeld()` releases every held modifier/mouse button on cancel or exit.
- **Full Threat Model:** Read [SECURITY.md](SECURITY.md) for documented boundaries and known limits.

---

## Supported Providers & Local Models

Configure under **Settings (`⌘,`) → Models & Providers** or in `~/.oxearth/.env`:

| Provider | Examples | Notes |
|---|---|---|
| **Anthropic Claude** | `claude-sonnet-5-5`, `claude-opus-5-5`, `claude-haiku-5-5` | Strong vision, multi-step planning, and Excalidraw/canvas drawing. |
| **OpenAI** | `gpt-5`, `gpt-4o`, Realtime API | Native provider + Live Duplex Realtime audio. |
| **Google Gemini** | `gemini-2.5-flash`, `gemini-4-*`, Gemini Live | Native provider + Live Duplex audio/video. |
| **DeepSeek & OpenRouter** | `deepseek-chat`, any OpenRouter vision model | Native provider adapters built in. |
| **Local (100% Offline)** | **Ollama**, **LM Studio**, **vLLM** (`http://127.0.0.1:11434/v1`) | Zero cloud model calls; pair with local ONNX STT or Apple Dictation. |
| **Custom OpenAI-Compatible** | **LiteLLM** proxy, enterprise gateways | Auto-detects `reasoning_effort` support and falls back to non-streaming if proxy security filters block SSE. |

---

## OxEarth vs. Freefall vs. OpenAI Skydive

<div align="center">
  <img src="assets/oxearth-compare.png" alt="Comparison of OxEarth, Freefall, and OpenAI Skydive" width="820">
</div>

| Capability | **OxEarth (MIT)** | **[Freefall](https://freefall.run/)** | **[OpenAI Skydive](https://openai.com/index/meet-skydive/)** |
|---|---|---|---|
| **License & Pricing** | Free & open-source (MIT) | Free & open-source | Closed-source ($20–$500/mo ChatGPT tiers) |
| **Model Choice** | OpenAI, Claude, Gemini, DeepSeek, OpenRouter, **Local Ollama/vLLM**, LiteLLM | Hosted & local providers | OpenAI models only |
| **Parallel Orbits** | Yes (independent desktop + browser + MCP lanes) | Single active loop | Single active loop |
| **Live Browser CDP + Profile Picker** | Yes (Chrome/Edge CDP + profile discovery) | Desktop-driven | Desktop-driven |
| **Canvas Drawing (`stroke` / `drag` / `hold`)** | Yes (batched multi-point smooth paths + held modifiers) | Yes | Yes |
| **0-Token Ambient Watchers** | Yes (local diffing, 0 LLM calls while unchanged) | No | No |
| **MCP Tool Fusion & Routine Export** | Yes (external MCP tools + `.oxflow.yaml` MCP server) | External MCP | No |
| **Step-by-Step Guide & Dry-Run Modes** | Yes (never acts without you) | Guide / Dry-run | Act / confirm |
| **Password Field Pixel Blackout** | Yes (rectangle blackout + secure-input hold) | Yes | Cloud video stream |

---

## MCP, Saved Workflows & CLI Reference

### Expose Saved Workflows to Any MCP Client (Claude Desktop, Cursor, Copilot)

```sh
oxearth mcp --print-config --flows-dir "$PWD/flows"
```

Paste the printed JSON block into your MCP client config (always keep an absolute `--flows-dir` path).

### Connect External MCP Servers

Add trusted servers in `~/.oxearth/mcp_servers.json` (project worktree configs are never auto-loaded). External mutating calls require inline Confirm Pill approval.

### Useful Commands & Development

```sh
make test           # Run all 141 Python + 36 Swift tests
make app            # Build & sign app/build/OxEarth.app (no Xcode needed)
make install        # Build, sign & install into /Applications/OxEarth.app
make bench-clocks   # Measure offline loopback runtime six-clocks (see BENCHMARKS.md)
make bench-pointer  # Run multi-display coordinate round-trip check (0.84 pt max error)
oxearth quit        # Gracefully stop the running OxEarth app & engine
```

See [BENCHMARKS.md](BENCHMARKS.md) for methodology, [CONTRIBUTING.md](CONTRIBUTING.md) to contribute, [CHANGELOG.md](CHANGELOG.md) for release history, and [LICENSE](LICENSE) for MIT terms.

