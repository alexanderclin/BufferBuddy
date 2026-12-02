/*
 * BBPolicyEngine.h — BufferBuddy's SABR policy engine (pure C, no iOS APIs).
 *
 * The engine rewrites the NextRequestPolicy (UMP part 35) of SABR media
 * responses: it raises the server's readahead targets up to a floor, and
 * lowers them to a bitrate-aware byte cap. It never lowers a target below
 * the floor except when the byte cap binds, and it never touches a response
 * it cannot parse: unparseable input is returned unchanged (fail-open, so
 * playback can never break because of this engine).
 *
 * Design notes (see docs/UMP.md):
 *  - UMP framing and the media-header bitrate tracking are a port of
 *    Morphe's SabrReadaheadLimit (GPLv3, PR #4851), run in the other
 *    direction: Morphe only lowers targets; BufferBuddy also raises them.
 *  - Raising cannot always be done in place: a raised value may need more
 *    protobuf varint bytes than the server's value occupied, so the engine
 *    rebuilds the part and re-encodes the UMP part header. Morphe's
 *    in-place padded-varint rewrite only ever shrinks values.
 *  - Morphe's 120 s MAX_READAHEAD_MS (from the Android exoPlayerConfig) is
 *    deliberately NOT ported: it is an Android player-config artifact, and
 *    the SABR clients' configs carry no readahead. Whether the iOS player
 *    has an equivalent cap is an open probe question (see docs/PROBE.md).
 */

#ifndef BB_POLICY_ENGINE_H
#define BB_POLICY_ENGINE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Settings the engine honors. Quality caps/locks, Wi-Fi gating and content
 * scope live in the tweak's preference layer, not here: the engine only
 * ever sees UMP bytes. */
typedef struct {
    int enabled;            /* 0 = pass every buffer through unchanged */
    int64_t target_ms;      /* Readahead floor, e.g. 300000 for 5 minutes */
    int64_t cap_bytes;      /* Byte cap for buffered-ahead media, e.g.
                               100 MiB. 0 means the default (100 MiB). */
    int64_t min_ms;         /* Floor for the byte-cap limit itself, e.g.
                               10000. 0 means the default (10000). */
} bb_settings_t;

/* Per-process bitrate state, tracked from MediaHeader parts (UMP part 20).
 * Not thread-safe: the tweak must serialize calls (SABR responses for one
 * video arrive on one session; the engine keeps one global state). */
#define BB_MAX_FORMATS 16
typedef struct {
    int32_t itag;
    double bytes_per_ms;
    uint64_t last_seen_ms;
} bb_format_bitrate_t;

typedef struct {
    bb_format_bitrate_t formats[BB_MAX_FORMATS];
    int format_count;
} bb_state_t;

void bb_state_init(bb_state_t *state);

/* Process one UMP buffer (one response chunk as delivered to the player).
 *
 * in/in_len:   the original bytes. Must remain valid for the call.
 * now_ms:      monotonic clock in milliseconds, for format expiration.
 * out/out_len: on success, *out is malloc'd and must be free()d by the
 *              caller; *out_len is its size. *changed is 1 if any policy
 *              target was rewritten, 0 if the output is byte-identical
 *              to the input (including the fail-open cases).
 * Returns 0 on success, non-zero only on allocation failure (in which
 * case *out is NULL; the caller should then use the input unchanged).
 */
int bb_process_ump(bb_state_t *state, const bb_settings_t *settings,
                   const uint8_t *in, size_t in_len, uint64_t now_ms,
                   uint8_t **out, size_t *out_len, int *changed);

/* The effective readahead for one server target, given the current bitrate
 * state. Exposed for tests. effective = max(server, floor), then capped
 * by the byte-cap limit once a bitrate has been observed (no cap applies
 * before that: an unknown bitrate must never lower a server target). */
int64_t bb_effective_readahead_ms(bb_state_t *state,
                                  const bb_settings_t *settings,
                                  int64_t server_ms, uint64_t now_ms);

/* UMP integer codec (leading-bits size prefix; see docs/UMP.md).
 * Returns bytes consumed/written, or 0 on failure. */
size_t bb_ump_read_int(const uint8_t *p, size_t avail, uint64_t *value);
size_t bb_ump_write_int(uint64_t value, uint8_t *out);

/* Length of the first complete UMP part at buf, including its header.
 * Returns 0 when buf holds no complete part yet (truncated header or
 * payload): the caller must hold those bytes for the next chunk
 * instead of feeding a split part to bb_process_ump, which would pass
 * it through unrewritten. Never returns a partial length. */
size_t bb_ump_part_total_length(const uint8_t *buf, size_t len);

#ifdef __cplusplus
}
#endif

#endif /* BB_POLICY_ENGINE_H */
