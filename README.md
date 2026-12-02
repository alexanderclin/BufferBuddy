# BufferBuddy

An iOS tweak for the YouTube app: keep a rolling buffer ahead of the
playhead — 5 minutes by default — so dead zones (subway tunnels,
flaky Wi-Fi) play from banked video instead of stalling. It does this
on the SABR path, with no client spoofing: each media response carries
a `NextRequestPolicy` telling the player how far ahead to buffer, and
BufferBuddy raises that target to a floor, capped by a bitrate-aware
byte limit so high-bitrate video can't blow up the app's memory.

## Status (v0.1.0, Dec 2, 2026)

| Piece | State |
|---|---|
| Policy engine (`BBPolicyEngine.c`) | Implemented, host-tested: 124 checks, 0 failures, clean under ASan/UBSan. See `tests/`. |
| Settings UI (`prefs/Root.plist`) | Specified. Theos build unverified (no iOS SDK in this environment). |
| On-device hook | **Not implemented.** The iOS UMP chunk handler hasn't been identified. v0.1 ships a probe (`docs/PROBE.md`) to find it from a real device instead of guessing. |
| On-device behavior | **Untested.** Nothing here has run inside the YouTube app yet. |

The engine is real and the hook is honestly missing — the repo does not
pretend otherwise. The probe is the next step, and `BBProcessUMPChunk()`
in `Tweak.x` is the seam the hook will call.

## How it works

1. SABR responses arrive as UMP parts (see `docs/UMP.md`). Part 20
   (MediaHeader) gives each format's bitrate; part 35
   (NextRequestPolicy) gives the server's readahead targets.
2. For each policy part, the effective target is
   `max(server target, floor)`, capped by the byte limit:
   `max(10 s, cap_bytes / measured bytes-per-ms)` once a bitrate is
   known. Raising a target can grow the message (a bigger varint), so
   the part is rebuilt and its UMP header re-encoded.
3. Anything the engine cannot parse is returned byte-identical
   (fail-open): BufferBuddy can never corrupt a response it doesn't
   understand.

This is Morphe's `SabrReadaheadLimit` run in the other direction
(Morphe only lowers targets, in place). The 120 s Android player-config
cap is deliberately not ported; whether iOS has an equivalent cap is a
probe question.

## Settings

| Setting | Default | State |
|---|---|---|
| Enabled | on | Live (engine) |
| Target buffer | 300 s (60/120/300/600/900) | Live (engine) |
| Memory cap | Auto, 100 MB (64/128/256/512) | Live (engine) |
| Quality cap while filling | off | Planned — needs a format-selection hook |
| Lock quality while filling | off | Planned |
| Wi-Fi only | on | Planned — needs a reachability check at the hook |
| Apply to Shorts / livestreams | off | Planned — scope check at the hook |
| Probe on launch | on | Live (v0.1) |

## Build

Requires Theos and the iOS SDK (macOS):

```sh
make package
```

The engine tests need only a C compiler and run anywhere:

```sh
cd tests
cc -std=c99 -Wall -Wextra -O2 -o test_engine test_engine.c ../BBPolicyEngine.c
./test_engine
```

## Next step

Run the probe — see `docs/PROBE.md` — and paste `probe.txt` into an
issue. That output decides the hook.

## Credits

- Morphe (`MorpheApp/morphe-patches`, PR #4851 `#4316`, GPLv3) for
  `SabrReadaheadLimit` / `SabrResponseReader`, whose UMP framing,
  MediaHeader fields, and bitrate tracker this engine ports.
- LuanRT/googlevideo for the `NextRequestPolicy` / `MediaHeader`
  protobuf definitions.

## License

MIT — see `LICENSE`.
