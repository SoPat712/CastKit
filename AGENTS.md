# Working on CastKit

Guidance for anyone, human or coding assistant, changing this repository.

If `docs/notes/AGENTS.md` exists on your machine, read it before anything else: it holds the maintainer's local working
notes and takes precedence over this file. The folder isn't part of the repository.

## What it is

A Google Cast (Cast v2) sender for iOS and macOS in pure Swift: it finds devices, checks that they are genuine, and plays
audio through the Default Media Receiver. It has no dependencies and uses no Google SDK. `README.md` shows how it's used.

## Build and test

- `swift build` and `swift test`, with Xcode 16 or later. `swift test --filter CastKitSessionTests` runs one suite.
- Tests never look for or connect to a real device. `CastDiscovery` and `CastSession` take stand-ins for the search, the
  address lookup and the byte stream. The transport test connects to an `openssl s_server` that it starts itself.
- Every fix comes with a test that fails without it.
- GitHub Actions runs the tests with the oldest and the current Xcode (`.github/workflows/tests.yml`).

## Layout

| File | What it does |
| --- | --- |
| `CastDiscovery.swift` | Bonjour search, address lookup, the device list, Local Network access |
| `CastTransport.swift` | TLS connection that hands over the device's certificate |
| `CastWire.swift`, `CastMessage.swift` | Frames and protobuf messages, with limits on every length |
| `CastChannel.swift` | One connection: device check first, then messages |
| `CastSession.swift`, `CastStatus.swift` | Receiver and media commands, status, heartbeat, takeover |
| `Auth/` | The device check: certificates, path validation, revocation lists |

`Auth/CastBuiltInCRL.swift` is the list from Chromium's `cast_fallback_crl.h`. When Chromium changes it, take over the
list and its date, and the numbers in its test.

## Conventions

- Swift 6 language mode with complete concurrency checking. Actors hold state; no third-party packages.
- Everything public has a documentation comment. Public API changes only in ways that keep existing code compiling, which
  rules out new cases in public enums within a major version.
- The device check fails closed, and nothing about it gets more lenient than Chromium. Data from the network must never
  trap: check lengths and indices before using them.
- Comments say why the code is as it is. Match the formatting around you.
- Code taken from elsewhere needs a compatible license, a note at the top of its file and its license text in
  `THIRD-PARTY-NOTICES.md`.

## Commits and privacy

- Small commits on a branch, one per change. The subject follows [Conventional Commits](https://www.conventionalcommits.org):
  `type(scope): summary`, the scope optional, the type one of `feat`, `fix`, `perf`, `refactor`, `docs`, `test`, `build`,
  `ci`, `chore` and `revert`, with a `!` before the colon for a breaking change. The body says why the change is needed.
  No assistant attribution or co-author trailers. Add a line to `CHANGELOG.md` for what users notice.
- Never commit personal information: device names or IDs, home-network addresses, server names, account data, tokens or
  local paths. Use `example.com` and `192.0.2.x` in tests and documentation.
