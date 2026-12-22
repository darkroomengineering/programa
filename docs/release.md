# Releasing Programa

Every commit on `main` that passes the `CI` workflow ships automatically. There is no
nightly or beta channel. If something ships broken, fix it forward on `main`; the next green
CI run ships the fix.

## How a ship works

`.github/workflows/release.yml` runs when `CI` completes successfully on `main`
(`workflow_run`, `conclusion: success`). It builds, signs, notarizes and publishes the macOS
app.

- **Version.** The user-visible version is the committed major.minor with the patch replaced
  by the workflow run number, for example `0.4.213`. Every ship is distinguishable in the
  About box and on the releases page.
- **Build number.** The build number (`CFBundleVersion`) is derived from the GitHub run id
  by `scripts/release_build_identity.js`. This gives one strictly increasing sequence for the
  Sparkle feed. The `CURRENT_PROJECT_VERSION` committed in the Xcode project is a local
  development default only. Shipping ignores it.
- **Injection.** Both values are written into `Info.plist` at build time and never committed.
- **The `rolling` release.** Each ship overwrites a single GitHub release named `rolling`
  (titled `Programa <effective version>`, for example `Programa 0.7.573`) and marks it
  "latest". The notes list merged PRs since the previous release, followed by an iPhone
  app section. If `CHANGELOG.md` has a section for the exact effective version, the publisher
  puts it first. Milestone notes stay in the changelog. The releases page shows
  exactly one entry, and `releases/latest/download/*` always resolves to the newest green build.
- **Release note style.** Write `CHANGELOG.md` and Sparkle release notes in short,
  conversational, plain-English user terms describing what changed for the person using
  Programa. Never include class names, method names, file paths, or internal implementation
  details.
- **Candidates.** Each ship also seals a `rolling-candidate-<build>` **draft** release that
  holds the versioned DMG and EXE and the dSYMs. Drafts are invisible on the public releases
  page and to `releases/latest`, so they never add a second entry. After the candidate's
  assets are promoted into `rolling`, the reconciler keeps the five newest candidate drafts
  (`CANDIDATE_KEEP_COUNT` in `scripts/publish_rolling_release.sh`) as private rollback
  archives and deletes the older ones. Download it with
  `gh release download rolling-candidate-<build> --repo darkroomengineering/programa`
  (collaborator access required, because it is a draft).

## macOS and Windows

macOS ships independently of the Windows build. The macOS release does not wait for Windows.
The Windows executable, `programa-windows.exe`, is attached to `rolling` when its build
passes. Windows signing is described in [windows-signing.md](windows-signing.md) and the
Windows smoke test in [windows-testing.md](windows-testing.md).

## iPhone app (TestFlight)

`.github/workflows/ios-testflight.yml` uploads the iPhone app (`ios/`, bundle id
`com.darkroom.programa.iphone`) to TestFlight for internal testers whenever `ios/`,
`MobileChat/` or the lane itself changes on `main`. Run it by hand from the Actions tab
(untick `upload` to archive and export without uploading). `scripts/ios-testflight.sh` does
the work and follows shipit's xcodegen lane: Xcode signs automatically with the App Store
Connect API key, so there are no distribution certificate or profile secrets.

- **Credentials.** The organization's `ASC_KEY_ID`, `ASC_ISSUER_ID` and `ASC_KEY_P8`
  secrets; grant Programa access with `ship setup`. Xcode also archives with an Apple
  Development certificate, which the runner lacks, so the `release` environment holds
  `APPLE_DEVELOPMENT_CERTIFICATE_BASE64` (the `.p12`, base64) and
  `APPLE_DEVELOPMENT_CERTIFICATE_PASSWORD`. The job imports it into a temporary keychain
  and deletes that keychain when it ends.
- **Build number.** The run id followed by a three-digit attempt, so each run and rerun
  uploads a higher build. The version comes from `MARKETING_VERSION` in `ios/project.yml`.
- **Internal and external.** Builds are exported without `testFlightInternalTestingOnly`,
  so they can join an external group. Internal testers get each build without review.
  Nothing here adds a build to the external group: someone adds it in App Store Connect
  and submits it for Beta App Review, and testers on the public link get it once Apple
  approves.

When an external TestFlight group has a build available and an active public link, set
`TESTFLIGHT_PUBLIC_LINK` under Settings > Secrets and variables > Actions > Variables as a
repository variable. The next `rolling` release notes use the link in the **iPhone app**
section. If the variable is unset or empty, the section says the beta is invite-only and
directs readers to ask in the team channel for an invitation.
[Apple's guide to inviting external testers](https://developer.apple.com/help/app-store-connect/test-a-beta-version/invite-external-testers/)

### iPhone App Store preparation

`ship.ios.json` is the Shipit manifest for the iPhone companion. It keeps the iPhone
marketing version independent of the desktop version. Its `githubRunAttempt` policy
matches the TestFlight build number above, including reruns. Use a Shipit revision
that supports this policy.

Before switching internal TestFlight to Shipit, export an internal-only build on the
protected release runner and compare it with the current workflow. Compare the same
commit, bundle ID, version, build number, Apple team, signing entitlements and embedded
provisioning profile. Install the result through internal TestFlight and verify QR
pairing and a round trip with a running Mac. Keep one publisher for the internal track.

The public listing uses a separate review build from `ship --config ship.ios.json release ios`
on protected release CI. Share a working review pairing experience without relying on a
Darkroom member’s computer or credentials. Confirm the App Store Connect record, privacy
and support metadata, and review access before submission. Keep manual release in App
Store Connect until review and the intended availability have been confirmed.

Confirm the exported app contains `PrivacyInfo.xcprivacy` for its app-local
preferences. Review the archive’s privacy report for linked dependencies before
completing the App Store Connect privacy answers. [Apple required reason APIs](https://developer.apple.com/documentation/bundleresources/describing-use-of-required-reason-api)

## ship (shipit)

`ship.json` at the repository root describes Programa for
[shipit](https://github.com/darkroomengineering/shipit), Darkroom's release tool.

- **Programa macOS dry run in shipit.** Run the workflow from shipit's Actions tab. It
  checks out Programa's current `main` and runs `ship ci mac` without publishing.
- **`.github/workflows/ship-windows.yml`.** Builds the Windows app as a Velopack installer
  (`Programa-x64-setup.exe`) with an update feed (`releases.win.json`) from Programa's
  checkout. It runs by hand from the Actions tab (tick `dry-run` to build and pack without
  uploading) or when `ship beta windows` dispatches it. The Velopack lane builds unsigned
  and requires signing support in the lane before enabling `windows.signing`.

`ship.json` carries the same feed URL and Sparkle public key as the app; never change
either. Until shipit covers the rest, these checks stay only in `release.yml` and the
publish scripts: the run-number patch version, the CLI version memory guard, the embedded
Sparkle version and provisioning profile checks, dSYMs, build attestations, the sealed
candidate drafts and the reconciler's high-water and CI-provenance checks.

### Windows executable and installer comparison

The canonical Windows publisher in `release.yml` follows successful main CI and releases
the standalone `programa-windows.exe` and its build-specific copy. The manual Velopack lane
and its `win` channel are separate. The public download and the app's **Check for Updates**
action currently lead to the standalone release.

To compare packaging without publishing, set `PROGRAMA_WINDOWS_SHIPIT_REV` to a reviewed
immutable Shipit commit with `stage-windows-package` and provide its read-only checkout key
as `SHIPIT_SSH_KEY`. The next ordinary main release keeps the same already-built Windows
publish directory as a short-lived artifact. The independent preview job downloads that
directory and the canonical EXE pair from the same run, verifies the release revision and
SHA-256 against both copies, and verifies that the exact main executable is inside the
new full package. The result includes `validation.json`, the installer aliases and feed.
The release assembly continues to consume only the canonical EXE pair. Clear
`PROGRAMA_WINDOWS_SHIPIT_REV` to disable the preview.

The preview starts with an empty feed. It preserves any Authenticode signature of the main
executable and leaves Setup.exe unsigned. Before switching the default publisher, verify a
signed installer in a disposable Windows profile, test the upgrade and profile preservation
across two increasing builds, implement the app's real update-feed path, and confirm the
intended public asset names and rollback behavior. Use Darky Body when an eligible runner
group is available to this public repository.

### Desktop cutover check

Use the private Shipit runner for the signed side-by-side comparison. Compare the legacy and Shipit payloads from the same reviewed `main` SHA with the same effective version and build number. Keep the legacy publisher active while comparing artifacts. Each input directory contains the stable and versioned DMGs, its appcast, and the dSYM archive.

```sh
python3 scripts/compare-macos-release.py legacy shipit --version "$VERSION" --build "$BUILD"
```

The comparison checks the signed bundles and their helper boundaries, app identity, embedded Sparkle, stapled DMGs, immutable enclosure metadata and matching dSYMs. Signatures and notarization timestamps can differ across builds. Verify a real Sparkle update and the existing CLI memory check against the candidate before promoting. Keep the `rolling` reconciler’s protected-main and high-water checks in the publication path. Confirm that Windows installers still update in the existing release batch and retain the direct download URL.

### Same-commit Shipit shadow build

The optional `shadow-shipit-mac` job sends an active protected-main release’s exact source, version and build request to the private Shipit workflow. It can start before the legacy Mac payload exists. Programa polls the exact private run through Actions REST, verifies the four-file handoff and its SHA-256 manifest, then discards the downloaded copy. A failure appears in the shadow job’s summary without changing the outcome of the independent legacy release jobs. Candidate assembly, public attestations, the Windows direct payload and promotion continue through the existing workflow.

To try the handoff, first configure Shipit’s protected release environment, Apple signing credentials and studio runner access. In Programa, restrict the `shipit-preview` environment to protected `main` and scope its `SHIPIT_ACTIONS_TOKEN` to dispatch and read Actions artifacts in the private Shipit repo. Once both workflows are on their protected default branches, opt in with `PROGRAMA_MAC_SHIPIT_SHADOW=true`. Leave it unset for ordinary legacy releases. Compare the private shadow result with the legacy payload from the same Programa run and complete the signed artifact, install and Sparkle update checks before changing the Mac producer.

## What `rolling` carries

- `appcast.xml`
- `programa-macos.dmg`
- `programa-windows.exe` (when the Windows build passes)
- Sparkle enclosures `programa-macos-<build>.dmg` for the newest builds. The retention window
  is set in `scripts/sparkle_enclosure.js`; older enclosures are pruned after each promotion.

The appcast must point at `rolling`, not at a candidate. GitHub serves no assets from a draft,
so a candidate URL returns 404 for every auto-updating client. dSYMs and the versioned EXE
live only on the candidate draft.

The app sets `SURequireSignedFeed`, and `generate_appcast` signs the whole `appcast.xml` with
`SPARKLE_PRIVATE_KEY`. Never edit a published appcast by hand: any change breaks the feed
signature and installed apps stop updating. Regenerate it with
`scripts/sparkle_generate_appcast.sh` instead.

The README download button points at `releases/latest/download/programa-macos.dmg`.

## Required GitHub secrets

These live in the `release` environment (Settings > Environments > release), not as
repository secrets, so only the release job can read them. Add or rotate them there; a
repository secret with the same name is ignored by the release job.

| Secret | Used for |
|---|---|
| `APPLE_CERTIFICATE_BASE64` | Developer ID certificate (base64) |
| `APPLE_CERTIFICATE_PASSWORD` | Password for that certificate |
| `APPLE_SIGNING_IDENTITY` | Signing identity name |
| `APPLE_ID` | Apple account for notarization |
| `APPLE_APP_SPECIFIC_PASSWORD` | App-specific password for notarization |
| `APPLE_TEAM_ID` | Apple team id |
| `SPARKLE_PRIVATE_KEY` | Signs the appcast and enclosures; the workflow derives the public key embedded in the app from it. The release fails without it |
| `APPLE_PROVISION_PROFILE_BASE64` | Provisioning profile embedded in the app. Kept as a safety net: no entitlement in `programa.entitlements` is Apple-restricted, so the app launches without a profile and an embedded one is harmless. If a restricted `com.apple.developer.*` entitlement is added, the profile is required, because macOS kills the app at launch without it even though signing and notarization succeed. The workflow step still fails the build when the secret is missing. Candidate for removal once a release is confirmed to launch without it |

## Milestone version bumps

A milestone bump (for example `0.15.0` to `0.16.0`) changes the committed major.minor. It
does not create a GitHub release. Bump, update the changelog, and let the next ship pick up
the new major.minor:

```bash
./scripts/bump-version.sh          # bump minor (0.15.0 -> 0.16.0)
./scripts/bump-version.sh patch    # bump patch (0.15.0 -> 0.15.1)
./scripts/bump-version.sh major    # bump major (0.15.0 -> 1.0.0)
./scripts/bump-version.sh 1.0.0    # set a specific version
```

The script updates `MARKETING_VERSION` and `CURRENT_PROJECT_VERSION` in the Xcode project.
Only the marketing version matters for shipping (its major.minor part). Then update
`CHANGELOG.md`, which is the source of truth for the changelog, commit, and optionally tag:

```bash
git tag vX.Y.Z
git push origin vX.Y.Z
```

The tag is a marker in `git log` and `git tag`. It does not trigger a build or a release.
Bump the minor version for milestone tags unless asked otherwise.

## Dry runs

Running `release.yml` with `workflow_dispatch` performs a dry-run build that uploads an
artifact instead of publishing.
