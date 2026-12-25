# Why macOS asks for the permissions again, and how to stop that

macOS remembers a permission (microphone, system sound, calendar) for a program, not for a name. It
recognises the program by its signature.

A build without a certificate is signed "ad hoc". Such a signature fits exactly that one build, so for macOS
every rebuild is a program it has never seen. It asks for everything again, or worse: the switch in System
Settings still looks on, but belongs to the old build, and the new one records silence.

With one certificate that stays the same, the signature says "this app, made by the holder of this
certificate", and that is still true after a rebuild. The certificate can be one you make yourself. It costs
nothing, needs no Apple account and is only good on this Mac.

Apple describes the first half (technical note TN3127). That a certificate you made yourself is enough is what
other projects report and use, not something Apple promises.

## Make the certificate, once

1. Open Keychain Access (in Spotlight: "Keychain Access").
2. In the menu bar: Keychain Access > Certificate Assistant > Create a Certificate...
3. Name: `Meeting Notes Local`. Identity Type: `Self Signed Root`. Certificate Type: `Code Signing`.
4. Tick "Let me override defaults", click Continue, and set Validity Period to `3650` days. Without this it
   ends after a year and everything is asked again. Click Continue through the other pages without changes,
   then Create, then Done.
5. Open Terminal and run `security find-identity -p codesigning`. The name must be in the list.

If signing says "no identity found", macOS does not trust the certificate yet: in Keychain Access, "login",
"My Certificates", double click the name, open "Trust", set "Code Signing" to "Always Trust", close the window
and type your password.

## Sign every build with it

```bash
codesign --force --sign "Meeting Notes Local" --identifier <the app's bundle id> <path to the app>
codesign -d -r- <path to the app>
```

- The second line shows what macOS will recognise the app by. It must say `certificate leaf`. If it says
  `cdhash`, the build is still signed ad hoc.
- The first time macOS asks whether codesign may use the key: type your password and click Always Allow.
- Keep the bundle id the same too. Another id is another app.
- After the change from ad hoc to the certificate macOS asks for everything one last time. If a switch is on
  but nothing is heard, take the app out of the list in System Settings > Privacy & Security with the minus
  button and start it again.

## More traps

- Start the app with a double click or with `open`. Started as a command in Terminal it uses Terminal's
  permissions, and the recording can be silent without any error.
- The app's Info.plist must hold a sentence for each permission, or macOS refuses without asking. The keys and
  the sentences are in `Permissions.swift` (`infoKey` and `reason`).
- With the "hardened runtime" (`codesign --options runtime`, not needed for your own Mac) the app also needs
  the entitlements `com.apple.security.device.audio-input` and
  `com.apple.security.personal-information.calendars`.
