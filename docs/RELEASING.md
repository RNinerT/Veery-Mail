# Releasing Veery Mail

Everyday builds: `./scripts/build-app.sh` (ad-hoc signed, for your own Mac). CI (`.github/workflows/ci.yml`) builds, runs `swift test`, bundles and verifies the app on macOS 15, the latest macOS, and an Intel Mac (macos-15-intel) for every push; the bundle must be universal (arm64 + x86_64).

## Signed, notarized download (.dmg)

The result is `build/Veery-Mail-<version>.dmg`: one universal app (Apple silicon and Intel, macOS 14+), signed with your Developer ID, notarized by Apple and stapled. People open the disk image, drag Veery Mail onto the Applications shortcut, and it opens with no "unverified developer" warning.

### One-time setup (about an hour, plus Apple's approval)

1. **Join the Apple Developer Program** at developer.apple.com/programs ($99/year). Apple verifies your identity, usually within a day or two.
2. **Install Xcode** from the Mac App Store, open it once, then point the command-line tools at it:

   ```bash
   sudo xcode-select -s /Applications/Xcode.app
   ```

3. **Create your Developer ID certificate.** In Xcode: **Settings → Accounts → +**, sign in with your Apple ID, select your team, **Manage Certificates… → + → Developer ID Application**. It is saved in your login keychain. Check that it's there and copy its full name:

   ```bash
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```

4. **Create an app-specific password** at account.apple.com → **Sign-In and Security → App-Specific Passwords** (name it "Veery notarization").
5. **Save the notarization login in your keychain** (it asks for that app-specific password; your Team ID is on developer.apple.com → Account → Membership details):

   ```bash
   xcrun notarytool store-credentials veery-notary --apple-id "<YOUR_APPLE_ID_EMAIL>" --team-id "<TEAM_ID>"
   ```

6. **Turn on automatic updates (once).**
   - On github.com, create a **public** repository named `veery-mail-releases` (it only holds downloads; your code stays private). A different name works too: set `VEERY_RELEASES_REPO=owner/name` when releasing.
   - Create the update-signing key and commit the public half:

     ```bash
     ./scripts/setup-updates.sh
     ```

     The private key stays in your login Keychain. Back it up (Keychain Access → "Private key for signing Sparkle updates" → Export): without it you can't publish updates that existing copies will accept.

### Each release

```bash
DEVELOPER_ID="Developer ID Application: <Your Name> (<TEAM_ID>)" NOTARY_PROFILE=veery-notary ./scripts/release.sh
```

It builds, signs, makes the disk image, sends it to Apple (usually a few minutes), staples the approval, checks it the way a downloaded copy is checked, and prints the SHA-256. With updates set up it also writes `build/updates/appcast.xml`. Publish both files: on github.com/RNinerT/veery-mail-releases → **Releases → Draft a new release**, tag `v<version>` (for example `v0.2.0`), attach the .dmg and appcast.xml, and publish. Installed copies pick it up within a day, or immediately with **Check for Updates…**. Put release notes in `build/updates/Veery-Mail-<version>.md` before running the script to show them in the update window. Set both `CFBundleShortVersionString` and `CFBundleVersion` to the new version (for example `0.2.4`); each release must be higher than the last. Share the .dmg however you like (a GitHub release, a file host, email). Raise the version in `Resources/Info.plist` (and `OAuthClientInfo.softwareVersion` in `Sources/VeeryMailCore/OAuth.swift`) before each release.

`./scripts/release.sh --unsigned` makes the same disk image without an Apple account, for testing the packaging; macOS warns when that copy is opened. CI builds it on every push.

### Or from GitHub Actions

After the one-time setup, export the certificate from Keychain Access (**My Certificates** → right-click **Developer ID Application** → **Export…** as .p12 with a password) and add these repository secrets (**Settings → Secrets and variables → Actions**): `DEVELOPER_ID_P12_BASE64` (`base64 -i cert.p12 | pbcopy`), `DEVELOPER_ID_P12_PASSWORD`, `DEVELOPER_ID`, `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` (the app-specific password). Then **Actions → Release → Run workflow**; the notarized .dmg is attached to the run. Nothing is published automatically.

## Before a public release

- [ ] Fill in `<SUPPORT_EMAIL_PLACEHOLDER>`, `<DATE_PLACEHOLDER>` and `<JURISDICTION_PLACEHOLDER>` in `README.md`, `docs/PRIVACY.md` and `docs/TERMS.md`, and have them reviewed.
- [ ] Host the privacy policy and user agreement at public URLs (the repository is private, so the in-app links to GitHub only work for collaborators), then set `OAuthClientInfo.policyURI`/`tosURI`/`clientURI` in `Sources/VeeryMailCore/OAuth.swift` so Fastmail's consent screen shows them.
- [ ] Sign in with a real Fastmail account through **Sign in with Fastmail**: consent, cancel, refresh after an hour, sign out (revocation). The OAuth flow is covered by tests against a mock server only.
- [ ] Confirm on a live account that Fastmail's `Authentication-Results` header uses an authserv-id ending in `.messagingengine.com` (`UnsubscribePolicy.trustedAuthServSuffix`). If it differs, one-click unsubscribe falls back to opening the page in the browser (safe, but less convenient).
- [ ] Launch the release build on a Mac running macOS 14 (Sonoma). CI compiles with a macOS 14 deployment target but GitHub no longer offers macOS 14 runners.
- [ ] If you plan to offer Masked Email in public builds, confirm with Fastmail partnerships first; public OAuth scopes don't include it, so it currently appears only with API-token sign-in.
- [ ] Update the version in `Resources/Info.plist` and `OAuthClientInfo.softwareVersion`.
