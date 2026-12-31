# CastKit

A Google Cast (Cast v2) sender for Apple platforms, written in pure Swift. There's no Google SDK in it and no dependencies, just Apple's own frameworks (Network, Security, CryptoKit). It finds Chromecast and Google Home devices on the local network, checks that each one is a genuine Cast device, and plays audio on it through Google's Default Media Receiver.

CastKit only talks to Cast devices on the local network: briefly to each one it finds, to learn its address, and then to the one you connect to. It never contacts Google's services, and there are no analytics.

## Device check
Before CastKit sends anything to a device, the device must prove it's genuine. CastKit makes the checks that Chromium makes, and is stricter where the list says so:

- **Signed challenge.** The device signs a random challenge and its own TLS certificate with its device key.
- **Trusted chain.** The device's certificate must chain to Google's Cast root certificates, which are built in.
- **Revocation list.** CastKit requires a valid revocation list and rejects revoked certificates.
  - If a device doesn't send a fresh list, the newest valid list you cached earlier is used.
  - With no valid list at all, the device is rejected (stricter than Chromium, which then relies on the list it ships with).
- **Built-in revocation list.** A device whose chain is revoked by the list that ships with Chromium is rejected as well, whatever its own list says. Chromium stops using that list 20 weeks after a browser build; CastKit always applies it, and never accepts a device because of it.
- **Expired chains.** The certificates in some older devices have expired. As in Chromium, that's allowed if every certificate the device sent, roots aside, was issued for more than five years, for up to 15 years after the device's own certificate expired: the chain is then checked as of seven days before the earliest of those expiry dates. The device's TLS certificate and the revocation list get no such allowance.
- **Short-lived TLS certificate.** The certificate of the connection itself must be valid now and expire within four days.
- **Audio-only devices.** A device whose certificate says it's audio-only must not advertise video.
- **Challenge echo (stricter than Chromium).** The device must echo the challenge exactly, and every connection gets a new one. Chromium only records a mismatch, and uses a challenge for up to a day.

A device that fails is reported as `CastError.authenticationFailed`. The session's `authenticationFailure` then holds the reason, for your log.

Persist the revocation list by implementing `CastCRLCache` (for example, as a small file). The list is public data.

## Requirements
- iOS 18 or macOS 15, Swift 6.
- **iOS apps** need to declare both of these in Info.plist, or iOS never shows the device list:
  - `NSBonjourServices` containing `_googlecast._tcp`
  - an `NSLocalNetworkUsageDescription`

## Installation
In Xcode, choose File > Add Package Dependencies and enter `https://github.com/SoPat712/CastKit`, or add it to your Package.swift:

```swift
dependencies: [
    .package(url: "https://github.com/SoPat712/CastKit.git", from: "1.0.0"),
],
targets: [
    .target(name: "MyApp", dependencies: ["CastKit"]),
]
```

## Usage
```swift
import CastKit

let discovery = CastDiscovery()
await discovery.start()
for await devices in await discovery.devices() {
    guard let speaker = devices.first else { continue }
    await discovery.stop()

    let session = CastSession(device: speaker, authenticator: CastDeviceVerifier(), userAgent: "MyApp/1.0")
    try await session.connect()           // device check, then join or launch the Default Media Receiver
    try await session.load(CastMedia(
        contentID: "https://music.example/stream/123.mp3", contentType: "audio/mpeg",
        title: "Song", artist: "Artist"
    ))
    for await status in await session.mediaStatuses() {
        print(status?.playerState as Any)
    }
}
```

The receiver fetches the media URL itself, so the URL must be reachable from the device (on the same network, or public HTTPS) and carry any authorization it needs.

> **Media URLs are given to the speaker, tokens included.** With `http`, anyone else on the same network can read them, and use a token in them. Use `https` where you can, and tokens that expire soon and give access to nothing but the media.

### When Local Network access is off
iOS lets a person turn off Local Network access for an app. Discovery then finds nothing and reports no error. `observeAccess` tells you, so that your app can say why its list is empty:

```swift
await discovery.observeAccess { isAllowed in
    await model.showLocalNetworkHint(!isAllowed)
}
```

It's called on each change, and at once if access is already known to be off.

### What else you can do
- **Queues:** `loadQueue` (with per-item `customData`), `insertQueueItems`, `removeQueueItems` and `queueItemIDs`.
- **Playback:** `play`, `pause` and `seek`.
- **Volume:** `setVolume` sets the device volume, and `setStreamVolume` sets the stream volume when the receiver supports it.
- **Status:** `receiverStatuses`, `mediaStatuses` and `states` are async streams.
- **Reconnecting:** call `connect(launchIfNeeded: false)` and then `adoptMediaSession` to rejoin a running receiver.

## License
MIT. See [LICENSE](LICENSE). The built-in root certificates are Google's public Cast root certificates. The built-in revocation list comes from Chromium, under the BSD license in [THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md).
