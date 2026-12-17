# Contributing

For bugs, include the OxEarth version, what you expected, what happened, and the smallest set of steps that reproduces it. Remove keys, account details, and private screenshots. Report vulnerabilities privately as described in [SECURITY.md](SECURITY.md). The [Code of Conduct](CODE_OF_CONDUCT.md) applies to all contributions.

## Development setup

Use Python 3.9 or later. For the Mac app, use macOS 14 or later and Apple's Swift 6 Command Line Tools (`xcode-select --install`). Full Xcode is not required.

```sh
make venv-dev
make test
```

`make test-py` and `make test-swift` run the suites separately. Tests use fixtures and don't need a model API key. If Chromium is missing for browser tests, run `.venv/bin/playwright install chromium`.

| Path | Contents |
|---|---|
| `src/oxearth/` | CLI, engine, execution lanes, and safety policy |
| `app/` | SwiftUI app, native tests, and `FixtureApp` |
| `protocol/` | App-to-engine message schemas |
| `tests/` | Python tests |
| `website/public/` | Static site |

`make app` builds the locally signed app; `open app/build/OxEarth.app` launches it. Keep the checkout and `.venv` in place. If you need a provider for manual testing, start from `.env.example` or use Settings. Never commit `.env` or signing material.

## Native app and protocol

- Keep SwiftUI compatible with the Command Line Tools. Use an `ObservableObject` with `@ObservedObject` instead of bare `@State`.
- Use the stable local signing identity so rebuilds can retain macOS permission grants. Check the bundle with `codesign --verify --strict app/build/OxEarth.app`.
- Keep secure-field and stop checks synchronous. Send actions through the existing safety gate and verify the outcome; don't treat an API call returning as proof the action worked.
- Update the wire schema, Swift and Python implementations, and tests together for protocol changes. Prefer additive changes and don't handle task messages before authentication.
- `make e2e` runs the Guide and Privacy scenarios plus the pointer benchmark. The native scenarios use `FixtureApp` and need a graphical macOS session and Accessibility access.

## Site and images

Use `make site` to preview the site and `make probe-site` to check layout, keyboard access, and assets. To render the README posters and GIF without writing to the site, run `.venv/bin/python scripts/render_assets.py`. `make shots` renders the native captures and copies the six site captures into `website/public/assets/`; use it only when updating those captures.

## Before opening a pull request

- Keep the change focused. Explain why it is needed and what you ran.
- Add a test for changed behavior. Cover the refused path for safety changes.
- Add a note under **Unreleased** in [CHANGELOG.md](CHANGELOG.md) for user-facing changes. Update the security policy if the change affects permissions or data handling.
- Don't commit private data, generated logs, or signing material. Pin new GitHub Actions references to full commit SHAs and use least-privilege permissions.
