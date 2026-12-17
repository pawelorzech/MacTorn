# MacTorn Agent & Local CI Guide

This guide documents the local commands that mirror MacTorn's GitHub Actions CI workflows (`.github/workflows/tests.yml`, `.github/workflows/release.yml`, and `.github/workflows/gitleaks.yml`).

## Reference Toolchain

- **Xcode**: CI runs on `macos-15` with **Xcode 16.4** (`DEVELOPER_DIR=/Applications/Xcode_16.4.app/Contents/Developer`). Use Xcode 16.4 locally for reproducible build, test, and coverage results.
- **SwiftPM**: Dependencies are pinned in `MacTorn/MacTorn.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` (currently `sentry-cocoa`).

## Local CI Commands (`Makefile`)

Run these targets from the repository root:

| Command | Purpose |
| --- | --- |
| `make test` | Run all unit tests (`MacTornTests`) with code signing disabled. |
| `make test-ui` | Run the hermetic fixture-driven UI test suite (`MacTornUITests`). |
| `make analyze` | Run Xcode static analysis (`xcodebuild analyze`) on the Debug configuration. |
| `make coverage-gate` | Run unit tests with code coverage and enforce `>= 80%` line coverage on reliability-critical modules via `scripts/coverage-gate.sh`. |
| `make icon-check` | Validate app icon asset formats and dimensions via `scripts/validate-app-icon.sh`. |
| `make release` | Build a universal (`arm64` + `x86_64`), strict ad-hoc signed Release bundle into `DerivedData/Release`. |
| `make verify-release` | Verify that `DerivedData/Release/Build/Products/Release/MacTorn.app` contains both `arm64` and `x86_64` slices and passes strict ad-hoc `codesign` checks. |
| `make package-dmg` | Package `DerivedData/Release/Build/Products/Release/MacTorn.app` into `build/release/MacTorn-<version>.dmg` and its `.sha256` checksum via `scripts/package-dmg.sh` (override `DMG_VERSION` or `DMG_OUTPUT_DIR` as needed). |
| `make hooks` | Install the `.githooks` pre-commit hook so `gitleaks` scans staged changes on every commit (requires `brew install gitleaks`). |
| `make scan` | Run `gitleaks` across the full Git history using `.gitleaks.toml`. |

## Notes

- **Code signing**: Local Debug/test builds disable code signing (`CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO`). `make release` intentionally produces a universal ad-hoc signed bundle for local verification; distribution builds use `make release-signed DEVELOPER_ID="..."`.
- **Clean state**: Run `make clean` to remove `build/`, `DerivedData/`, and `TestResults/`.
- **CI parity**: Before opening a PR, run `make icon-check`, `make analyze`, `make coverage-gate`, `make release && make verify-release`, and `make scan` when on macOS with Xcode 16.4. To verify release packaging locally before tagging, run `make package-dmg` after `make verify-release`. Ask the owner before running `make test-ui`: XCUITest takes over the screen.
