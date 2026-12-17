# Security policy

Security fixes target the `0.3.x` series. Earlier prototypes are not supported.

## Report a vulnerability

Use [GitHub private vulnerability reporting](https://github.com/RohitYajee8076/oxearth/security/advisories/new), not a public issue. Include `oxearth --version`, the affected platform, steps to reproduce, and the impact. Use synthetic data. Don't attach real credentials, personal records, or unredacted screenshots.

We aim to acknowledge reports within 72 hours and agree on a disclosure date before publishing an advisory. Third-party providers and tools should receive reports about their own products.

## Data and network requests

OxEarth has no telemetry or hosted relay. A local model keeps model requests local; browsing, external tools, and cloud voice can still use the network.

| Data | Where it goes |
|---|---|
| Task text and context | The configured model can receive your typed or transcribed request, app and window context, page excerpts, and relevant control labels. A vision task can include a screened JPEG. The DOM browser lane sends page data rather than a screen image. |
| Profile and habit hints | Requests can include information from Chrome profiles and a small set of relevant local habits. Habit hints aren't a copy of the habit store. |
| Credentials | The app stores model keys in the macOS Keychain. CLI deployments can read keys from `.env`. Credentials authenticate requests to the configured endpoint and aren't meant to be part of the task prompt. |
| Voice | Wake detection is on-device. Default dictation is local; remote speech options can send audio to the configured service. A submitted transcript follows the same path as typed task text. |
| MCP | Tool descriptions can go to the model. An approved external call sends its arguments to the configured server. Results are redacted and marked as untrusted before entering model context. |
| Local state | Task history (including task text), workflows, habit memory, and metrics can be stored on disk. Screen frames are kept in memory during normal capture. |

## Safeguards

- **Action policy.** Routine actions can run without a prompt. High-risk actions such as sending, buying, deleting, shell interaction, and external MCP calls require approval. Unknown or invalid policy decisions do not silently allow an action.
- **Approvals.** Tickets expire after 30 seconds and work once. Each ticket applies to the specific action, and UI input is bound to the screen state. If that state can't be verified, the input doesn't run. The confirmation window doesn't accept Return as approval or respond to OxEarth's own synthetic input.
- **Password blackout.** The app checks secure input and Accessibility focus before encoding or returning a frame. It blacks out detected sensitive fields when it has usable bounds, and withholds the frame on conditions such as Secure Event Input, missing Accessibility permission, or a focused sensitive field it can't locate. Full capture holds also block native keyboard and click input. The browser lane leaves recognized password, card, and one-time-code fields out of DOM snapshots.
- **Local engine.** The app connects over loopback. The server checks the `Host` header, rejects requests carrying an `Origin` header, and verifies mutual HMAC proofs with a single-use client nonce.
- **Browser destinations.** The browser lane checks URLs and redirect targets. Private, loopback, and link-local destinations are denied unless the applicable rule is explicitly relaxed. Hosted model endpoints require HTTPS; **Safety & Egress** lets you restrict provider destinations.
- **External tools and memory.** MCP configuration is loaded from `~/.oxearth/mcp_servers.json`, not the current directory. Tool processes get a reduced environment. Habit storage is owner-only and excludes tasks that touch known sensitive surfaces, such as sign-in, messaging, and checkout.
- **Stop and takeover.** Press `Esc` twice within one second, or use Stop in the popover. In Drive mode, deliberate mouse movement also stops automation.

These safeguards aren't a guarantee. Custom controls can hide sensitive fields from Accessibility, and visible page content can include personal data or misleading instructions. Review context before using a hosted service, and read the action before approving it.
