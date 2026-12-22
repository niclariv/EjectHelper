# Releasing

Notes for cutting a release that ordinary users can download and open without a Gatekeeper
warning.

## Why notarization is needed

An ad-hoc signed app is fine on your own Mac, but once it travels by download, AirDrop or
email, macOS attaches a quarantine flag and refuses to open it. Since macOS 15, Control-clicking
and choosing Open no longer bypasses that - the user has to dig through System Settings. A
Developer ID signature plus notarization removes that entirely.

Notarization is not App Review. Apple's own documentation is explicit: *"Notarization of macOS
software is not App Review. The Apple notary service is an automated system that scans your
software for malicious content, checks for code-signing issues, and returns the results to you
quickly."* It checks for malware, not for App Store rules such as sandboxing.

This app could not ship on the Mac App Store regardless, because guideline 2.4.5(i) requires
sandboxing and 2.4.5(v) forbids requesting root privileges. Both are incompatible with
inspecting and quitting other processes. Developer ID is the correct channel for it.

## One-time setup

1. Create a **Developer ID Application** certificate at
   <https://developer.apple.com/account/resources/certificates> and install it in your keychain.
   An *Apple Distribution* certificate is for the App Store and will not work here.
2. Confirm it is found:

   ```bash
   security find-identity -v -p codesigning | grep "Developer ID Application"
   ```

   Once it exists, `build.sh` picks it up automatically and signs with hardened runtime and a
   secure timestamp, both of which notarization requires.

3. Store your App Store Connect API key once, so later releases need no credentials on the
   command line:

   ```bash
   xcrun notarytool store-credentials "notary" \
     --key ~/.appstoreconnect/private_keys/AuthKey_XXXXXXXXXX.p8 \
     --key-id XXXXXXXXXX \
     --issuer <issuer-id>
   ```

   The key id and issuer id are on the App Store Connect
   [Integrations → Keys](https://appstoreconnect.apple.com/access/integrations/api) page.

## Cutting a release

```bash
./Tools/build-icon.sh
./build.sh
```

Check it really was signed with the Developer ID certificate, not ad-hoc:

```bash
codesign -dv --verbose=2 "build/Eject Helper.app" 2>&1 | grep -E "Authority|TeamIdentifier|flags"
```

Zip it the way the notary service expects, submit, and staple the ticket to the app:

```bash
ditto -c -k --keepParent "build/Eject Helper.app" "build/EjectHelper.zip"

xcrun notarytool submit "build/EjectHelper.zip" --keychain-profile "notary" --wait

xcrun stapler staple "build/Eject Helper.app"
```

If notarization fails, read the log it points to:

```bash
xcrun notarytool log <submission-id> --keychain-profile "notary"
```

**Re-zip after stapling.** The ticket is attached to the `.app`, so the zip you submitted does
not contain it. The zip you publish must be made again from the stapled app:

```bash
rm "build/EjectHelper.zip"
ditto -c -k --keepParent "build/Eject Helper.app" "build/EjectHelper.zip"
```

Verify it passes Gatekeeper exactly as a downloader's Mac will see it:

```bash
spctl -a -vv "build/Eject Helper.app"      # expect: accepted, source=Notarized Developer ID
xcrun stapler validate "build/Eject Helper.app"
```

Then draft a GitHub release, tag it (`v1.0`), and attach `build/EjectHelper.zip`.

## Version numbers

`CFBundleShortVersionString` and `CFBundleVersion` are set in the `Info.plist` heredoc inside
`build.sh`. Bump both before tagging.
