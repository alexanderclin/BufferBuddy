# Probe results

The class scan on YouTube 21.02.3 and iOS 27.2.1 found
`MLOnesieUMPController` and its one-object receive and completion callbacks.
The separate `MLABRPolicy onNextRequestPolicy:` callback takes a raw pointer.

Probe 2 observed dispatch data in three receive callbacks. Callback 2
starts with part type 35 and length 72. The visible protobuf fields 1 and
2 each decode to 60,000 milliseconds. The remainder of this payload was
not logged.

The production hook uses the receive and completion callbacks together.
Open the [settings and playback verification instructions](../README.md#settings-and-playback-verification)
to check the rewritten targets and measure actual buffer health.