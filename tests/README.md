# Engine tests

Host tests for `BBPolicyEngine` — no iOS APIs, no device needed.

```sh
cc -std=c99 -Wall -Wextra -O2 -o test_engine test_engine.c ../BBPolicyEngine.c
./test_engine
```

Expected output: `N checks, 0 failures`.

Coverage: UMP integer codec boundaries (including the 5-byte form),
floor raise with buffer growth (2-byte to 3-byte varint), server target
above the floor left untouched, byte cap binding, unknown-bitrate
behavior, the 10 s minimum, format expiration, init segments ignored,
malformed/truncated/unknown-wire-type input passed through unchanged,
multiple policy parts, disabled pass-through, and policy messages with
no target fields.
