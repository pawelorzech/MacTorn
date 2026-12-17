---
allowed-tools: Bash(git add:*), Bash(git status:*), Bash(git commit:*), Bash(git tag v:*), Bash(git push origin main), Bash(git push origin v:*), Bash(git show:*), Bash(git diff:*), Bash(git branch --show-current), Bash(git log:*), Bash(grep:*), Bash(make:*), Bash(ditto:*)
description: Cut a MacTorn release — bump the Xcode version, update CHANGELOG and README, and push a version tag to trigger the automated GitHub Release workflow.
---

## Context

- Current git status: !`git status`
- Current git diff (staged and unstaged changes): !`git diff HEAD`
- Current branch: !`git branch --show-current`
- Recent commits: !`git log --oneline -10`

## Your task

Cut a new MacTorn release.

The version lives in `MacTorn/MacTorn.xcodeproj/project.pbxproj`:

- `MARKETING_VERSION` — the user-facing version (e.g. `1.11.1`). Bump it.
- `CURRENT_PROJECT_VERSION` — the build number. Bump it too; it is what
  `Diagnostics` reports as `build` and what distinguishes two builds of the
  same marketing version.

Both appear in several build configurations — update every occurrence so Debug and
Release agree.

Steps:

1. Bump `MARKETING_VERSION` in `project.pbxproj` (every build configuration —
   Debug and Release must agree).
2. Bump `CURRENT_PROJECT_VERSION` on every release, in every build configuration
   (usually +1). It's the `build` that `Diagnostics` reports — the only way to
   tell two builds of the same marketing version apart in a bug report. Verify
   against HEAD before moving on:

   ```sh
   # All occurrences must agree, and the value must exceed the one on HEAD.
   new=$(grep -o 'CURRENT_PROJECT_VERSION = [0-9]*' MacTorn/MacTorn.xcodeproj/project.pbxproj | sort -u)
   old=$(git show HEAD:MacTorn/MacTorn.xcodeproj/project.pbxproj | grep -o 'CURRENT_PROJECT_VERSION = [0-9]*' | sort -u)
   echo "old: $old" ; echo "new: $new"
   test "$(printf '%s\n' "$new" | wc -l)" -eq 1 || echo "FAIL: configurations disagree"
   test "${new##* }" -gt "${old##* }" || echo "FAIL: build number did not increase"
   ```
3. Add the release section to `CHANGELOG.md` using a `## [X.Y.Z] - YYYY-MM-DD`
   heading so the release workflow extracts it into the GitHub Release notes.
4. Update `README.md` if user-visible features changed.
5. Run the local gates before tagging: `make icon-check`, `make test`, and
   `make coverage-gate` must pass.
   Do **not** run `make test-ui` or launch the app without asking — XCUITest takes
   over the screen and steals focus from whatever the user is doing.
6. Commit, tag `vX.Y.Z`, and push `main` and the `vX.Y.Z` tag.
   Pushing a `v*.*.*` tag automatically triggers `.github/workflows/release.yml`,
   which validates that the tag matches `MARKETING_VERSION`, runs unit tests and
   the coverage gate, validates app icons, builds and verifies the universal
   ad-hoc Release bundle, packages `MacTorn-vX.Y.Z.dmg` and
   `MacTorn-vX.Y.Z.dmg.sha256` via `scripts/package-dmg.sh`, generates a SLSA
   build provenance attestation, and publishes the GitHub Release.
   Do **not** run `hdiutil create`, `shasum -a 256`, or `gh release create`
   locally to publish releases — CI is the source of truth for release artifacts
   and provenance attestations. (To test DMG packaging locally before tagging,
   run `make release && make verify-release && make package-dmg`.)
7. Optionally replace the local install so you are running the new build.
   Run `make release && make verify-release`, quit the running app, then:
   `ditto DerivedData/Release/Build/Products/Release/MacTorn.app /Applications/MacTorn.app`

Ask before tagging and pushing if anything in steps 1-5 did not come out clean.
