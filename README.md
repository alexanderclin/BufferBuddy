# BufferBuddy

An iOS tweak for the YouTube app: keep a rolling buffer ahead of the
playhead so dead zones (subway tunnels,
flaky Wi-Fi) play from banked video instead of stalling. It does this
on the SABR path, with no client spoofing: each media response carries
a `NextRequestPolicy` telling the player how far ahead to buffer, and
BufferBuddy can raise that target within an estimated media budget based on bitrate.

## Settings and playback verification

Open **YouTube → Settings → General → BufferBuddy** and select a playback buffer preset.

| Preset | Requested buffer ahead | Estimated media budget |
| --- | --- | --- |
| Default | YouTube's original target | YouTube's own limits |
| Low | 90 seconds | 64 MiB |
| Medium | 180 seconds | 100 MiB |
| Maximum | 300 seconds | 128 MiB |
| Custom | 60–900 seconds | Automatic (100 MiB) or 64–512 MiB |

The budget limits how much BufferBuddy can raise YouTube's target once bitrate
is known. YouTube decides how much media it actually loads and retains.

On YouTube 21.02.3 and iOS 27.2.1, Probe 2 saw a 74-byte callback beginning
with `23 48 08 e0 d4 03 10 e0 d4 03`. This identifies UMP part 35 with
a 72-byte payload and 60,000 ms audio and video targets. The tweak processes
complete policies on this callback, including policies split across callbacks.

To check a build on your device:

1. Select Default and play a long, regular video at a fixed quality.
   Record **Stats for nerds → Buffer health** after one minute of playback.
2. Select Maximum and repeat from the same starting
   point with the same quality and network on a fresh playback session.
3. Reopen BufferBuddy. **Last policy this session** shows the latest incoming
   and outgoing audio and video targets. A change from 60,000 to 300,000 ms
   confirms a rewrite. Compare buffer health across runs to see how much
   media YouTube actually retained. A waiting status means this session has
   yet to deliver a policy through the hook.

Morphe's Android [Playback buffer patch](https://github.com/MorpheApp/morphe-patches/blob/main/extensions/youtube/src/main/java/app/morphe/extension/youtube/patches/PlaybackBufferPatch.java)
scales the player's duration accounting and byte limit. BufferBuddy instead
uses the iOS SABR policy. On-device buffer growth still needs measurement.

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

## Credits

- Morphe (`MorpheApp/morphe-patches`, PR #4851 `#4316`, GPLv3) for
  `SabrReadaheadLimit` / `SabrResponseReader`, whose UMP framing,
  MediaHeader fields, and bitrate tracker this engine ports.
- LuanRT/googlevideo for the `NextRequestPolicy` / `MediaHeader`
  protobuf definitions.

## License

MIT — see `LICENSE`.
