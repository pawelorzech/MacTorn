# MacTorn Agent & Local CI Guide

This guide documents the local commands that mirror MacTorn's GitHub Actions CI workflows (`.github/workflows/tests.yml` and `.github/workflows/gitleaks.yml`).

## Reference Toolchain

- **Xcode**: CI runs on `macos-15` with **Xcode 16.4** (`DEVELOPER_DIR=/Applications/Xcode_16.4.app/Contents/Developer`). Use Xcode 16.4 locally for reproducible build, test, and coverage results.
- **SwiftPM**: Dependencies are pinned in `MacTorn/MacTorn.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved` (currently `sentry-cocoa`).

## Local CI Commands (`Makefile`)

Run these targets from the repository root:

| Command | Purpose |
| --- | --- |
| `make build-for-testing` | Build Debug test products and `.xctestrun` into `DerivedData/Debug` with code coverage enabled (mirrors CI `build-debug`). |
| `make test` | Run all unit tests (`MacTornTests`) with code signing disabled. |
| `make test-ui` | Run the hermetic fixture-driven UI test suite (`MacTornUITests`). |
| `make analyze` | Run Xcode static analysis (`xcodebuild analyze`) on the Debug configuration. |
| `make coverage-gate` | Run unit tests with code coverage and enforce `>= 80%` line coverage on reliability-critical modules via `scripts/coverage-gate.sh`. |
| `make icon-check` | Validate app icon asset formats and dimensions via `scripts/validate-app-icon.sh`. |
| `make release` | Build a universal (`arm64` + `x86_64`), strict ad-hoc signed Release bundle into `DerivedData/Release`. |
| `make verify-release` | Verify that `DerivedData/Release/Build/Products/Release/MacTorn.app` contains both `arm64` and `x86_64` slices and passes strict ad-hoc `codesign` checks. |
| `make hooks` | Install the `.githooks` pre-commit hook so `gitleaks` scans staged changes on every commit (requires `brew install gitleaks`). |
| `make scan` | Run `gitleaks` across the full Git history using `.gitleaks.toml`. |

## CI Pipeline Structure (`.github/workflows/tests.yml`)

- **`build-debug` (`Build Debug for Testing`)**: Restores `DerivedData/SourcePackages` and `DerivedData/Debug`, compiles the Debug scheme once with `xcodebuild build-for-testing -enableCodeCoverage YES`, and uploads `DerivedData/Debug/Build/Products` as a short-lived (`1` day) artifact.
- **`unit-tests` (`Unit Tests and Coverage`)** and **`ui-tests` (`Fixture UI Tests`)**: Depend on `build-debug`, extract the shared Debug test products, and run `xcodebuild test-without-building -xctestrun DerivedData/Debug/Build/Products/*.xctestrun` (`-only-testing:MacTornTests` with coverage gate and `-only-testing:MacTornUITests`, respectively).
- **`analyze-and-release` (`Analyze and Universal Ad-hoc Release`)**: Runs in parallel with `build-debug`, caching `DerivedData/SourcePackages`, `DerivedData/Analyze`, and `DerivedData/Release` while running `validate-app-icon.sh`, `xcodebuild analyze`, universal ad-hoc Release build, `lipo`, `codesign`, and `verify-entitlements.sh`.

To mirror CI's `build-for-testing` -> `test-without-building` flow locally:

```bash
make build-for-testing
xcodebuild test-without-building \
  -xctestrun DerivedData/Debug/Build/Products/*.xctestrun \
  -destination 'platform=macOS' \
  -only-testing:MacTornTests \
  -parallel-testing-enabled NO \
  -resultBundlePath TestResults/UnitTests.xcresult \
  -derivedDataPath DerivedData/Debug \
  -enableCodeCoverage YES
bash scripts/coverage-gate.sh TestResults/UnitTests.xcresult 80
```

## Notes

- **Code signing**: Local Debug/test builds disable code signing (`CODE_SIGN_IDENTITY="-" CODE_SIGNING_REQUIRED=NO`). `make release` intentionally produces a universal ad-hoc signed bundle for local verification; distribution builds use `make release-signed DEVELOPER_ID="..."`.
- **Clean state**: Run `make clean` to remove `build/`, `DerivedData/`, and `TestResults/`.
- **CI parity**: Before opening a PR, run `make icon-check`, `make analyze`, `make coverage-gate` (or `make build-for-testing` + `test-without-building` + `scripts/coverage-gate.sh`), `make release && make verify-release`, and `make scan` when on macOS with Xcode 16.4. Ask the owner before running `make test-ui`: XCUITest takes over the screen.
