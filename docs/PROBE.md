# Probe — finding the iOS SABR hook point

## The open question

On Android, Morphe hooks the native callbacks of a SABR media request
and edits each response chunk before native code reads it
(`SabrReadaheadLimit::onRequest`). The iOS YouTube app's equivalent —
whatever hands UMP chunks to its native SABR player — has not been
identified, and guessing a hook risks breaking playback. So v0.1 ships
a probe instead of a guessed hook.

## What the probe does

On launch (background queue, once per launch, on by default), the tweak
enumerates ObjC classes, keeps the ones whose names contain `sabr`,
`ump`, `ustream`, or `abr`, and writes their instance/class method
names to:

```
Documents/BufferBuddy/probe.txt   (inside the YouTube app container)
```

plus the YouTube and iOS versions. Class and method names only — no
account, video, or playback data. The probe installs no hooks and
changes no behavior.

## Running it

1. Build the tweak with Theos (macOS, iOS SDK; see README). This
   produces a `.dylib` + `.plist` (or a `.deb` for a jailbroken device).
2. Inject it into a decrypted YouTube IPA (Feather / ESign /
   Sideloadly, same flow as any other YouTube tweak), or load it as a
   tweak folder in LiveContainer. The dylib must be built/linked for
   jailed loading (ElleKit via `@rpath`); if injection fails with
   `Library not loaded: /Library/Frameworks/CydiaSubstrate.framework/...`,
   repoint the load command to `@rpath/CydiaSubstrate.framework/CydiaSubstrate`
   with `install_name_tool` before injecting.
3. Launch YouTube, play any video for a few seconds, then pull
   `probe.txt` out of the app container (Filza / Files / device
   console) and paste it into a GitHub issue on this repo with the
   YouTube version and iOS version.

## What happens next

From the probe output we pick the chunk-handler candidate (a method
that receives UMP data or a response object), hook it, and route its
chunks through `BBProcessUMPChunk()` in `Tweak.x` — the seam is already
written and the engine behind it is host-tested. The probe stays in
the repo until the hook is confirmed on-device, then it becomes
opt-in diagnostics.

## If the probe finds nothing

Possible causes, in order: the SABR player surface is pure C++ with no
ObjC classes (then the hook moves to a C++ symbol / function-pointer
table found via class-dump/Frida on the decrypted binary); the class
names use none of the filter substrings (widen the filter in
`BBProbeDump` and re-run); or the tweak did not load at all (check the
device log for the `[BufferBuddy] probe wrote ...` line).
