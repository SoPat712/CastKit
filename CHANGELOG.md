# Changelog

What changed in each release of CastKit. Versions follow [semantic versioning](https://semver.org).

## Unreleased

- A queue can change while it plays: `insertQueueItems` puts entries before a given one, `removeQueueItems` takes some out, and
  `queueItemIDs` lists what the receiver holds.

## 1.0.0

The first release: discovery, the device check, joining or launching the Default Media Receiver, playback, queues, volume
and status.
