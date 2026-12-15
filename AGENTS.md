# AGENTS.md

Instructions for coding agents and contributors working in `MacTorn`.

## Project Overview

- Native macOS 14+ SwiftUI `MenuBarExtra` app with WidgetKit extensions targeting Swift 5.0 (`SWIFT_VERSION = 5.0`).
- Reference CI toolchain: Xcode 16.4 on `macos-15` (`.github/workflows/tests.yml`).
- Five Swift source directories covered by linting and formatting:
  - `MacTorn/MacTorn`
  - `MacTorn/MacTornTests`
  - `MacTorn/MacTornUITests`
  - `MacTorn/MacTornWidgets`
  - `MacTorn/WidgetShared`

## Required Local Setup

Install the required CLI tools and git hooks once per clone:

```bash
brew install gitleaks swiftlint swiftformat
make hooks
```

`.githooks/pre-commit` is fail-closed: commits are blocked if `gitleaks`, `swiftlint`, or
`swiftformat` is missing, if staged changes contain secrets, or if staged `.swift` files
fail `swiftlint lint --strict` or `swiftformat --lint`.

## Quality Gates & Commands (Matching CI)

Run these commands locally before opening or updating a pull request:

| Command | Purpose |
| --- | --- |
| `make format` | Auto-format Swift files in place according to `.swiftformat` |
| `make format-check` | Verify formatting (`swiftformat --lint .`) without modifying files |
| `make lint` | Run strict SwiftLint (`swiftlint lint --strict`) and SwiftFormat (`swiftformat --lint .`) |
| `make hooks` | Install `.githooks/pre-commit` (`gitleaks`, SwiftLint, SwiftFormat) |
| `make test` | Run unit tests (`MacTornTests`) |
| `make test-ui` | Run hermetic fixture UI tests (`MacTornUITests`) |
| `make coverage-gate` | Run unit tests and enforce >=80% line coverage on critical modules |
| `make analyze` | Run Xcode static analysis (`xcodebuild analyze`) |
| `make icon-check` | Validate app icon formats and dimensions |
| `make release` | Build universal ad-hoc Release bundle |
| `make verify-release` | Verify `arm64`/`x86_64` slices and strict ad-hoc signature |

## Compiler Warnings & Guardrails

- `SWIFT_TREAT_WARNINGS_AS_ERRORS = YES` is enabled at the MacTorn project level (`Debug` and `Release` in `MacTorn/MacTorn.xcodeproj/project.pbxproj`). All MacTorn targets must build and analyze with zero warnings.
- Do not pass `SWIFT_TREAT_WARNINGS_AS_ERRORS=YES` as a global `xcodebuild` command-line override so third-party Swift Package Manager dependencies (such as `sentry-cocoa`) do not fail builds on upstream warnings.
- Keep `.swiftlint.yml` and `.swiftformat` aligned; run `make format` followed by `make lint` after editing Swift files.
- Never commit API keys, secrets, or signing material (`.gitleaks.toml` and `.githooks/pre-commit` enforce this).
