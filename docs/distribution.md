# Building the macOS distribution

Build on Apple Silicon with macOS 26, Xcode 26, [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`), and a **Developer ID Application** certificate in your login keychain.

Release builds use hardened runtime and a secure timestamp, targeting `arm64` only. Set `FLOTILLA_SIGN_IDENTITY` to choose among multiple Developer ID identities; otherwise `scripts/build-release.sh` picks the first `Developer ID Application:` identity returned by `security find-identity -v -p codesigning`.

## Build strategy: `xcodebuild build` with command-line signing overrides

`scripts/build-release.sh` runs `xcodegen generate` and invokes `xcodebuild build -configuration Release` (`ARCHS=arm64 ONLY_ACTIVE_ARCH=NO`) into `.build/derived-release`, passing `CODE_SIGN_STYLE=Manual`, `CODE_SIGN_IDENTITY`, `DEVELOPMENT_TEAM`, `PROVISIONING_PROFILE_SPECIFIER=""`, `ENABLE_HARDENED_RUNTIME=YES`, `OTHER_CODE_SIGN_FLAGS=--timestamp` and `CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO` on the command line. The last one matters: a plain `xcodebuild build` adds `com.apple.security.get-task-allow` even in Release, and the notary service rejects any executable that carries it. The script fails if the entitlement is present.

We chose this over `xcodebuild archive` + `-exportArchive` for three reasons:

1. **No Xcode account or `ExportOptions.plist` needed.** Manual signing directly from the login keychain works on machines with no Apple ID signed into Xcode.
2. **Isolation from local dev signing.** Command-line settings to `xcodebuild` outrank `Config/Signing.xcconfig` and any developer's `Config/Local.xcconfig`, so a release build never inherits a local Apple Development identity and requires no post-build re-signing. (If you want `LICENSE` bundled in `Contents/Resources/`, add it to `project.yml` so Xcode copies it before signing.)
3. **Simple bundle shape.** Flotilla has no embedded frameworks, helpers, or extensions (`dependencies: []`), and version strings are read directly from `Info.plist` (`CFBundleShortVersionString`) with no version hard-coded in the scripts.

## Release steps

1. Bump `CFBundleShortVersionString` and `CFBundleVersion` in `Info.plist`, and confirm `Resources/InstallerLayout` is present.
2. Run the headless test suite:

```sh
bash Tools/checks.sh
```

3. Build and sign the release disk image (this invokes `scripts/build-release.sh` automatically):

```sh
scripts/build-dmg.sh
```

The signed disk image is written to `.build/distribution/Flotilla-VERSION-arm64.dmg`.

4. Submit the signed disk image to Apple's notary service using your configured `notarytool` keychain profile:

```sh
image=.build/distribution/Flotilla-VERSION-arm64.dmg
xcrun notarytool submit "$image" --keychain-profile "$NOTARY_PROFILE" --wait
```

5. After Apple returns **Accepted**, staple the ticket, assess Gatekeeper, write `SHA256SUMS`, and render `Casks/flotilla.rb` from `Casks/flotilla.rb.template` against those exact stapled bytes:

```sh
scripts/finalize-dmg.sh "$image"
(cd .build/distribution && shasum -a 256 -c SHA256SUMS)
```

Rebuilding or re-signing produces a different artifact and invalidates the stapled checksum.

6. Upload the stapled `Flotilla-VERSION-arm64.dmg` and `SHA256SUMS` to the `vVERSION` release on `artisticmedic/flotilla`, then copy the rendered `Casks/flotilla.rb` into `artisticmedic/tap`.

## Clean-Mac checklist

Test the stapled disk image (and again after uploading to GitHub Releases) on a clean Mac or fresh macOS guest VM without Xcode, cmux, or Rex installed:

1. **Mount and install:** Double-click `Flotilla-VERSION-arm64.dmg`. Confirm the volume title reads **Drag Flotilla to Applications**, `Flotilla.app` sits on the left and `Applications` on the right, and drag `Flotilla.app` to Applications.
2. **First launch:** Open Flotilla from `/Applications`. Confirm Gatekeeper accepts it cleanly (no quarantine block), the menu-bar icon appears, and the setup window opens (it has a Dock icon only while it is open).
3. **Accessibility grant:** In the setup window, click **Open Settings** on the first row (named **Device Control and Data Access** on macOS 27, **Accessibility** on 26), enable Flotilla, and confirm the row turns **On** without a relaunch.
4. **Screen Recording grant:** Click **Turn On** on the Screen Recording row. Confirm the system prompt appears and Flotilla is listed under Screen & System Audio Recording. Enable it, click **Relaunch**, and confirm the row reads **On** and the grid shows window pictures. Without the grant, cards show the page title instead.
5. **Core switching loop:** Open several Chrome windows (occlude some behind other apps and minimize one). Press **⌃⌥⇧⌘C** (Hyper+C) from another app, press **1–9** or click a tile, and verify that exact Chrome window comes to the front and the grid closes. Test **⌃⌥⇧⌘R** (Hyper+R) to jump back to the most recent Chrome window.
6. **Grant persistence:** Quit Flotilla (`⌘Q` from the menu) and launch it again. Confirm neither Accessibility nor Screen Recording prompts again.
7. **Homebrew install (after publishing tap):** Run `brew install --cask artisticmedic/tap/flotilla` on a clean Mac and confirm the checksum matches and Flotilla launches.

## Static DMG layout (`Resources/InstallerLayout`)

`scripts/build-dmg.sh` copies `Resources/InstallerLayout` into the disk image as `.DS_Store`, so a release build never scripts Finder. It holds a 460×225 icon-view window with toolbar, sidebar, path bar and status bar hidden, 80 pt icons, `Flotilla.app` at (115, 100) and `Applications` at (345, 100). Finder keys each icon position by exact filename, so renaming the app means regenerating this file, for example with the Python [`ds-store`](https://pypi.org/project/ds-store/) package. `build-dmg.sh` refuses to run if either filename is missing from it.
