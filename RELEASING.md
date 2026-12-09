# Releasing Kotha

Kotha ships auto-updates via [Sparkle](https://sparkle-project.org). Existing users
get new versions automatically from the appcast on GitHub. Cutting a release is one
command.

## TL;DR

```bash
./release.sh 1.2                       # notes auto-generated from commits
./release.sh 1.2 "Fix paste; faster startup"   # or pass notes explicitly
```

That's it. The script does everything below and prints the release URL. When you
don't pass notes, it builds them from the [Conventional Commits](CONTRIBUTING.md)
since the last tag, grouped into **Features** / **Fixes** / **Other**.

## What `release.sh` does

1. **Pre-flight** — verifies you're on `main`, the working tree is clean, `main`
   isn't behind origin, `gh` is authenticated, a Developer ID certificate exists (and,
   when notarizing, the notarytool credentials), and the tag/release/appcast entry don't already
   exist. Bails out (reverting any changes) if not.
2. **Bumps versions** in `project.yml`:
   - `MARKETING_VERSION` → the version you passed (user-facing, e.g. `1.2`).
   - `CURRENT_PROJECT_VERSION` → auto-incremented by 1 (the build number Sparkle
     compares — **must** increase every release).
3. **Builds** (`xcodegen generate` + `build.sh`, signed with Developer ID, hardened
   runtime and a secure timestamp) and verifies the built app reports the expected
   version/build.
4. **Notarizes** the app with `notarytool`, staples the ticket, and checks it
   passes Gatekeeper (`spctl`), so first-time installers don't get the
   "unidentified developer" prompt. On rejection it prints Apple's log and stops.
   Usually takes a minute or two; skip it with `KOTHA_NOTARIZE=0 ./release.sh …`
   (the app then needs right-click → Open on first launch).
5. **Packages** `dist/Kotha-<version>.zip` with `ditto` (preserves the signature).
6. **EdDSA-signs** the zip with Sparkle's `sign_update` (private key lives in your
   login Keychain) and prepends an `<item>` to `appcast2.xml`.
7. **Commits** (`chore(release): <version>`), **tags** `v<version>`, and **pushes** both.
8. **Creates the GitHub release** and uploads the zip as the asset.

## Versioning

| Field | Example | Role |
|-------|---------|------|
| `MARKETING_VERSION` | `1.2` | What users see. Choose it: `./release.sh 1.2`. |
| `CURRENT_PROJECT_VERSION` | `3` | Build number Sparkle uses to decide "newer". Auto-incremented. |

Both are wired into `Info.plist` via `$(…)` build settings, so they always match
the binary. Never hand-edit them for a release — let the script do it.

## How users receive it

- Kotha checks the appcast (`SUFeedURL` in Info.plist) on launch and daily, and via
  **Check for Updates…** in the menu. 1.4+ reads `appcast2.xml`.
- **`appcast.xml` is frozen.** It's the feed for ≤ 1.3, which embed the original
  EdDSA key — lost in an Aug 2026 keychain reset. Its last item is an
  *informational* update (a `<link>`, no `<enclosure>`, so no signature needed)
  that sends those users to download 1.4 manually. Don't add releases to it.
- The download is verified against the embedded `SUPublicEDKey` before installing.
- Only builds **≥ 1.1** self-update (1.0 predates Sparkle and used a different bundle id).
- **Changing the signing identity resets permissions.** macOS ties Accessibility and
  Microphone grants to the code signature, so the first update after a certificate
  change (e.g. 1.3 self-signed → 1.4 Developer ID) shows Kotha as enabled in
  Accessibility but not working. Say so in that release's notes: users remove the
  old Kotha entry (−) in System Settings → Privacy & Security → Accessibility, then
  click **Grant** in Kotha's Settings for Accessibility and Microphone. Sparkle
  itself accepts a certificate change as long as the EdDSA key stays the same.

## Prerequisites (one-time)

- `brew install xcodegen gh` and `gh auth login`.
- A **Developer ID Application** certificate (with its private key) in your login
  keychain. Create a CSR in Keychain Access (Certificate Assistant → Request a
  Certificate From a Certificate Authority → Saved to disk), upload it at
  developer.apple.com → Certificates → Developer ID Application (G2 Sub-CA), then
  double-click the downloaded `.cer`. `build.sh` picks it up automatically.
- **notarytool credentials** (not needed with `KOTHA_NOTARIZE=0`), stored once in the keychain under `kotha-notary`
  (override with `KOTHA_NOTARY_PROFILE`), using an app-specific password from
  account.apple.com:

  ```bash
  xcrun notarytool store-credentials kotha-notary --apple-id <email> --team-id M924NG5RQ2
  ```
- The Sparkle EdDSA private key in your login keychain (public key
  `kJJ0WCz+…`, the `SUPublicEDKey` in `project.yml` / `Info.plist`).
  `generate_keys -p` prints the public key of the one in your keychain.
- **Keep both signing keys backed up outside the keychain.** Time Machine is not
  enough: since macOS 26.4 a `login.keychain-db` restored after an erase/clean
  install can't be decrypted, even with the right password (how the original
  Sparkle key was lost and 1.3 users got stranded). Store these in your password
  manager and delete the exported files:
  - **Sparkle key:** `build/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys -x key.txt`
    (restore with `generate_keys -f key.txt`).
  - **Developer ID identity:** Keychain Access → My Certificates → right-click
    *Developer ID Application* → Export… as `.p12` with a password (restore by
    double-clicking it). A replacement certificate would work, but it changes the
    signature and resets users' Accessibility/Microphone grants again.
- Upgrade macOS in place (or move Macs with Migration Assistant) rather than
  erase-and-restore, so the login keychain stays usable.

## If it fails partway

- **Before the commit** (build/sign error): the script reverts the version bump, so
  just fix the issue and re-run.
- **After push, release upload failed:** the tag/commit are already public; finish
  with the exact `gh release create … --verify-tag` command the script prints.
- **Notarization rejected:** read the printed log (usually an unsigned nested
  binary or a missing hardened-runtime flag), fix `build.sh`, and re-run.
