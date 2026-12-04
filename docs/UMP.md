# UMP and NextRequestPolicy — what BufferBuddy rewrites

Sources: Morphe's `SabrReadaheadLimit` (MorpheApp/morphe-patches, PR #4851),
the `NextRequestPolicy` / `MediaHeader` protos in LuanRT/googlevideo, and
the UMP framing in Morphe's `SabrResponseReader` (PR #4316).

## UMP framing

A SABR response (`application/vnd.yt-ump`) is a sequence of parts:

```
[part type: UMP int][part size: UMP int][payload bytes]
```

UMP integers use a leading-bits size prefix on the first byte:

| First byte | Size | Value |
|---|---|---|
| `0xxxxxxx` | 1 | low 7 bits |
| `10xxxxxx` | 2 | low 6 bits, then next byte << 6 |
| `110xxxxx` | 3 | low 5 bits, then bytes << 5, << 13 |
| `1110xxxx` | 4 | low 4 bits, then bytes << 4, << 12, << 20 |
| `11110xxx` | 5 | marker only; little-endian uint32 follows |

Parts relevant here:

| Part type | Meaning |
|---|---|
| 20 | MediaHeader (one per format segment batch) |
| 21 | Media (segment bytes — copied verbatim, never parsed) |
| 35 | NextRequestPolicy |
| 58 | StreamProtectionStatus |

A part split across response chunks must be left alone: the player reads
each chunk once, so an edit that spans a chunk boundary would corrupt the
stream. The engine therefore only rewrites policy parts wholly contained
in one buffer, and only tracks bitrates from complete media headers.

## NextRequestPolicy (protobuf, `video_streaming.proto`)

```proto
message NextRequestPolicy {
  optional int32 target_audio_readahead_ms = 1;
  optional int32 target_video_readahead_ms = 2;
  optional int32 max_time_since_last_request_ms = 3;
  optional int32 backoff_time_ms = 4;
  optional int32 min_audio_readahead_ms = 5;
  optional int32 min_video_readahead_ms = 6;
  optional bytes playback_cookie = 7;
  optional string video_id = 8;
  optional bool send_initial_sabr_request = 9;
}
```

The player buffers ahead up to the target readahead. The server starts
the target low (~15 s) and raises it while the video plays, toward about
as much media as was already watched (~1000 s was observed). BufferBuddy
raises fields 1 and 2 to a floor; fields 3–9 are copied verbatim.
Fields 5/6 (minimums) are deliberately not raised: only the target
fields are proven to drive the player's buffering decision. Field 4
(backoff) is a possible future setting once its effect on the iOS
player is confirmed; v0.1 does not touch it.

## MediaHeader (protobuf)

Only three fields are read, to track bitrate per format:

| Field | Meaning |
|---|---|
| 3 | itag |
| 12 | duration_ms |
| 14 | segment_length_bytes |

`bytes_per_ms = segment_length_bytes / duration_ms`, per itag, with
Morphe's decay (new samples take `max(new, old * 0.9)`) and 30 s
expiration. Init segments have no duration and are ignored. The summed
bitrate across recently seen formats gives the byte-cap ceiling:
`ceiling_ms = max(10 s, cap_bytes / bytes_per_ms)`. While no bitrate
has been observed, no ceiling applies (an unknown bitrate must never
lower a server target).

Effective target for each policy part:

```
requested = floor
if bitrate known: requested = min(requested, ceiling)
effective = max(server_target, requested)
```

## Why raising needs a rebuild (not Morphe's in-place edit)

Morphe only ever *lowers* targets, so it rewrites the varint in place
with the same byte count, using overlong/padded varint groups. Raising
15,000 ms (2-byte varint) to 300,000 ms (3-byte varint) does not fit in
the same bytes, so BufferBuddy rebuilds the policy part and re-encodes
the UMP part-size header. The total response grows by the difference;
nothing else in the chunk changes, and the player parses parts by their
declared sizes, so the growth is safe. Any message the engine cannot
parse is returned byte-identical (fail-open).
