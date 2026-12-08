# Repository instructions

Follow the existing code style and keep changes scoped to the user's request.
Run the relevant Python, Swift, and/or Rust (`cd elink-tui && cargo test`)
tests before committing code changes.

## Release protocol

The macOS GitHub Release is the project's release artifact. A release is not
complete when a tag is pushed; it is complete only after the GitHub Actions
`Release` workflow succeeds and the expected DMG is visible on the GitHub
Release.

When the user asks to "release" without naming a version, use the next patch
version unless the requested changes clearly require a minor or major SemVer
bump. If the intended bump is ambiguous or breaking, confirm the version with
the user before publishing. Never release from an unclean worktree or while
unrelated local changes are present.

### 1. Inspect and choose the version

1. Work from `main`, fetch the remote state, and confirm `main` is up to date
   with `origin/main`.
2. Confirm `git status --short` is empty before starting release-only edits.
3. Find the latest version with `git tag --sort=-version:refname` and review all
   commits since that tag.
4. Choose `X.Y.Z` according to SemVer. The Git tag must be `vX.Y.Z`.
5. Confirm neither the local nor remote repository already has that tag. Never
   move, replace, or force-push a published release tag.

### 2. Prepare the release commit

Update every current-version reference found by searching for the previous
version. At minimum, check these locations:

- `CHANGELOG.md`: add `## X.Y.Z` at the top of the release history. Include only
  non-empty subsections, in this exact order: `Packaging`, `Added`, `Changed`,
  `Fixed`, `Removed`. Every included subsection must contain at least one `- `
  bullet. These notes become the GitHub Release body, so describe user-visible
  outcomes rather than commit messages.
- `mac-app/Info.plist`: set `CFBundleShortVersionString` to `X.Y.Z` and increment
  `CFBundleVersion` by exactly one. The workflow rejects a tag whose version
  differs from `CFBundleShortVersionString`.
- `mac-app/Sources/ElinkAIBridge/LaunchAtLogin.swift`: update the fallback value
  of `AppInfo.version`.
- `elink-tui/Cargo.toml`: set `version` to `X.Y.Z`, then refresh
  `elink-tui/Cargo.lock` (any cargo command rewrites it). The workflow rejects a
  tag whose version differs from this one, and both Linux TUI jobs fail before
  building anything.
- `pyproject.toml` (`version`) and `elink-agent/src/elink_agent/__init__.py`
  (`__version__`): set both to `X.Y.Z`. The device agent follows the release
  version and updates itself from `elink-agent-vX.Y.Z.tar.gz`; the workflow
  rejects a tag whose version differs from either.
- Swift tests: update hard-coded current-version fixtures such as
  `UpdateChecker(currentVersion:)` where they represent the app's current
  version.
- `README.md`: update versioned DMG command and filename examples.

Searching for the previous version string is not enough on its own: run
`git show --stat vPREVIOUS` and confirm the new release commit touches the same
set of files. v0.1.17-rc8 failed because a search restricted to `*.swift`,
`*.md` and `*.plist` never looked at `.toml`, and the missing Cargo bump was
only caught by CI after the tag was already pushed.

Review the complete diff and use the release commit message:

```text
release: vX.Y.Z
```

Do not mix new features or opportunistic fixes into the release commit.

### 3. Validate before tagging

All of the following must pass:

```bash
.venv/bin/pytest -q
(cd mac-app && swift test)
(cd elink-tui && cargo test)
git diff --check
```

Replay the workflow's version gates locally before tagging; each rejects the
tag outright, so a mismatch costs a whole release cycle:

```bash
VERSION=X.Y.Z
[ "$VERSION" = "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' mac-app/Info.plist)" ]
[ "$VERSION" = "$(sed -n 's/^version = "\([^"]*\)"$/\1/p' elink-tui/Cargo.toml)" ]
[ "$VERSION" = "$(sed -n 's/^version = "\([^"]*\)"$/\1/p' pyproject.toml)" ]
[ "$VERSION" = "$(sed -n 's/^__version__ = "\([^"]*\)"$/\1/p' elink-agent/src/elink_agent/__init__.py)" ]
```

Also verify that:

- the changelog contains exactly one `## X.Y.Z` section with categorized notes;
- `CFBundleShortVersionString` is `X.Y.Z` and `CFBundleVersion` increased;
- no stale previous-version references remain in release-related files;
- the release commit contains only intended release preparation changes; and
- `main` still has no unexpected divergence from `origin/main`.

A local `mac-app/build-dmg.sh` run is an optional packaging smoke test. It does
not replace GitHub Actions. The Release workflow runs on the `MacMiniM4`
self-hosted runner selected by `[self-hosted, macOS, ARM64, elink-ci]`, builds
the `arm64` executable natively, cross-compiles the `x86_64` executable with an
explicit macOS target triple, and combines them into the released Universal
Binary. Keep the architecture checks in the workflow; the Intel build must be
verified with `lipo` even when a physical Intel Mac will be used for final
manual validation.

### 4. Publish in order

After the release commit is on `main`, create an annotated tag and push the
branch before the tag:

```bash
git tag -a vX.Y.Z -m 'vX.Y.Z'
git push origin main
git push origin vX.Y.Z
```

Pushing `vX.Y.Z` triggers `.github/workflows/release.yml`. Do not manually
create a competing GitHub Release or upload a locally built single-architecture
DMG. Do not report success immediately after the push.

### 5. Monitor and verify publication

Find and watch the tag's workflow run:

```bash
gh run list --workflow=release.yml --branch vX.Y.Z
gh run watch RUN_ID --exit-status
```

The successful run must have all of these results:

- Swift tests pass in both architecture build jobs on the self-hosted runner;
- the `arm64` and `x86_64` release binaries build successfully;
- both `build-tui` jobs (`amd64`, `arm64`) build the Linux TUI;
- the Universal Binary and DMG steps succeed;
- the `Package agent` and `Sign update archive` steps succeed;
- release notes are extracted from `CHANGELOG.md`; and
- the `Publish release assets` step succeeds.

Finally verify the published release:

```bash
gh release view vX.Y.Z \
  --json tagName,name,isDraft,isPrerelease,url,publishedAt,assets
```

The release must be published (not a draft or prerelease unless explicitly
requested) and must contain exactly the expected versioned installer
`elink-ai-vX.Y.Z.dmg`, the in-app update archive `elink-ai-vX.Y.Z.zip`, its
signature `elink-ai-vX.Y.Z.zip.sig`, the device agent package
`elink-agent-vX.Y.Z.tar.gz`, its signature `elink-agent-vX.Y.Z.tar.gz.sig`,
and the Linux TUI archives `elink-tui-vX.Y.Z-linux-amd64.tar.gz` and
`elink-tui-vX.Y.Z-linux-arm64.tar.gz` (seven assets in all).

Only then tell the user that the release succeeded, and include links to both
the GitHub Release and the DMG asset. If the workflow fails, report the failing
job and step, fix the underlying issue when it is in scope, and rerun the
workflow. Do not rewrite an already-published tag to hide a failure.

The `build-tui` jobs build inside Docker on `MacMiniM4`. If they fail with
`failed to connect to the docker API`, Docker Desktop is usually not running
there: start it (`ssh M4 'open -a Docker'`) and wait for `docker info` to
succeed. Build artifacts expire one day after each job uploads them, and
`--failed` does not rebuild jobs that succeeded. Check them with
`gh api repos/ChyiYaqing/elink-ai/actions/runs/RUN_ID/artifacts --jq '.artifacts[] | [.name, .expired]'`:
if every job that succeeded still has its artifact listed and not expired, run
`gh run rerun RUN_ID --failed`; if any is missing or expired, run
`gh run rerun RUN_ID`. The `release` job was skipped, so nothing was published
and the tag stays as it is.

### Update signing key

The device agent's updater (`elink_agent/updater.py`, `UPDATE_PUBLIC_KEY`)
trusts the same key and rotates together with `ElinkUpdatePublicKey`.

In-app updates download `elink-ai-vX.Y.Z.zip`, not the DMG: macOS denies
unauthorized apps read access to mounted disk images. They only install an
archive whose Ed25519 signature matches
`ElinkUpdatePublicKey` in the installed app's `mac-app/Info.plist`. The private
key (Base64 of the raw 32 bytes) is the repository secret
`ELINK_UPDATE_SIGNING_KEY`. The `Sign update archive` step fails when the secret is
missing or does not match `mac-app/update-signing-public-key`, the public key
that installed apps currently trust. Normally that file and
`ElinkUpdatePublicKey` hold the same value.

To rotate the key, publish a transition release that is still signed with the
old secret and `update-signing-public-key`, but whose `ElinkUpdatePublicKey` is
the new public key. After that release, switch the secret and
`update-signing-public-key` to the new key. Apps and devices always
offer the newest release, so clients that never installed the transition
release fail signature verification and must install manually once, the same as when the private key
is lost. Rotate only when necessary.
