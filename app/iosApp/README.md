# iOS app — iPhone-style PhoneRelay

Native SwiftUI app for iOS 26.2+.

## What is implemented

- iPhone Phone-app style UI: Favorites, Recents, Contacts, Keypad, Voicemail,
  in-call screen and DTMF keypad.
- CoreBluetooth central for the Digit GATT service:
  - scans by name/service, connects, discovers RX/TX, enables notifications
  - serialised newline-framed writes with MTU-aware chunking
  - automatic reconnect and CoreBluetooth state restoration
- Digit protocol in `DigitProtocol.swift`:
  - CHAL / ATT / AUTHOK / AUTHNO
  - RING / STATE / SIMS / PING / PONG
  - ANSWER / HANGUP / DIAL / DTMF / HFKEEP
- Vendor-certificate trust:
  - verifies the master signature over the Digit certificate
  - checks the certificate-bound email and device public key
  - verifies the Digit's Ed25519 signature over the fresh challenge via CryptoKit
- CallKit:
  - incoming call on the lock screen
  - answer / decline / end / mute actions
  - outgoing call presentation
- iOS 26.2 `dualRoute` audio:
  - `.multiRoute` + `.dualRoute` + `.allowBluetoothHFP`
  - iPhone mic → Digit HFP output
  - Digit HFP mic → iPhone speaker
  - route-change rebuilding and mute
- Relay settings screen with scan/connect, certificate owner email, audio state,
  last error and connection log.

## Build from Windows (GitHub Actions)

If you don't have a Mac, use the workflow in `.github/workflows/ios-build.yml`.
It builds an unsigned IPA on GitHub's Apple Silicon `xcode-27` runner. Download
the artifact, then install it with Sideloadly on Windows. See
`docs/project/IOS_CI_BUILD.md`.

## Build locally on macOS

On macOS with Xcode 27+ (App Store uploads require the iOS 27 SDK; CI uses the `xcode-27` runner):

```bash
brew install xcodegen   # once
cd app/iosApp
xcodegen generate
open PhoneRelay.xcodeproj
```

Select your iPhone and run. The Simulator cannot test Bluetooth or CallKit
audio, so use a physical iPhone.

Deployment target: **iOS 26.2** (required for `AVAudioSession.Mode.dualRoute`).

## Before testing

1. Pair the Digit in **iOS Settings → Bluetooth** so iOS exposes it as an HFP
   headset. The app cannot create the Classic HFP pairing itself.
2. On the Digit, leave Call Relay / BLE advertising enabled.
3. Open PhoneRelay → Relay, scan, and connect to the Digit.
4. Confirm the app reports **Attested**.
5. The certificate bound email defaults to `asfandyaralishah@gmail.com`
   (DIGIT-00001). Change it in Relay if the Digit was re-provisioned.

## Notes / known limits

- The app keeps the protocol in native Swift for a self-contained Xcode build.
  The KMP `shared` core remains the reference implementation for Android and
  future consolidation.
- `dualRoute` makes the built-in speaker the primary route; the in-call “audio”
  button is informational until an earpiece/loudspeaker split is defined.
- Echo cancellation is not explicitly enabled yet. If the open speaker feeds
  back into the built-in mic, that is the first audio item to tune.
- CallKit cannot survive a force-quit: BLE and CallKit are both gone until the
  app is reopened. This is an iOS platform limitation.
- The iPhone firmware path still depends on the Digit accepting an AG-initiated
  HFP connection and capturing the AG Classic address (firmware F1). The iOS app
  sends `HELLO ios`; firmware `hb9` implements the platform gate. If the BLE link
  attests but audio never starts, check the audio log for an HFP route error and
  verify the Digit is running hb9 or newer.
