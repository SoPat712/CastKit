# Changelog

What changed in each release of CastKit. Versions follow [semantic versioning](https://semver.org).

## Unreleased

- A queue can change while it plays: `insertQueueItems` puts entries before a given one, `removeQueueItems` takes some out, and
  `queueItemIDs` lists what the receiver holds.

## 1.0.0

The first release: discovery, the device check, joining or launching the Default Media Receiver, playback, queues, volume
and status.

Changes since the source was first published:

- A second connection to the same device no longer fails its device check when the device speaks TLS 1.2.
- A device that is revoked by the list that ships with Chromium is refused, in addition to the list that the device sends.
- `load` and `loadQueue` wait up to a minute for the receiver to load the media, instead of five seconds.
- Giving up a load for a newer one is no longer taken for another sender's takeover, which ended the session.
- Discovery starts again after iOS ended it in the background.
- `CastDiscovery.observeAccess` tells when Local Network access is turned off or on for the app.
- A device stays listed while its details change, and a failed address lookup is tried again.
- A message that makes no sense is ignored instead of ending the session. If it answers a request, that request fails.
- `authenticationFailure` on `CastSession` and `CastChannel` holds the reason a device check failed.
