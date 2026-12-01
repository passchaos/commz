# Secured participants use the application receive path

The starting checkpoint is 54354d7. Default receive ownership (default-receive.md
and receive-ownership.md) removed the cross-thread handoff from the latency
path, but `Participant.init` only allocated the application receive buffers
when `config.security == null`. Every secured participant therefore stayed on
the reactor path: the 200000-round-trip soak in this turn measured p50 21.4 us
and p99 646.7 us for reactor-only reception versus p50 8.25 us and p99 15.3 us
with application reception, with identical peak RSS (23.5 MiB versus 23.4 MiB,
so no leak in either mode).

## Change

`init` now allocates the application receive buffers whenever
`app_thread_data_poll` is enabled, security or not. Decryption runs on whichever
thread receives: key lookups already take the participant mutex and AES-GCM
uses only the immutable key material plus the per-message crypto header, so the
application thread is safe. SRTPS-encrypted datagrams that decrypt into an
inner RTPS message re-enter `handleDatagram`; the feedback collector is
thread-local and owner-scoped, so the nested dispatch shares the outer batch
exactly as it does on the reactor.

Two integration regressions cover the path:

- `security: application-thread receive handles encrypted user data` configures
  both participants with `data_protection_kind ENCRYPT`, matches endpoints,
  waits until the writer's payload key is installed, stops the reader's
  reactor, writes one sample and requires `take()` to return the correctly
  decrypted payload with `appPolledDatagrams() > 0`. Before the change the
  sample never arrived (sec-app-receive-before.log).
- `security: encrypted payload without keys is dropped, never delivered as
  ciphertext` stops the reader before the 200 ms crypto-token flush, writes a
  sample and requires that `take()` returns nothing for 300 ms.

## Latent ciphertext delivery

Writing the first regression exposed a real defect. With no payload key
installed, `decryptUserPayload` returned the raw bytes, so the reader queued the
52-byte crypto header, ciphertext and GCM tag as if it were the application
payload. The intermediate run printed exactly that:
`len=52 bytes=0000000400000006...`. An application would have decoded garbage.

`decryptUserPayload` now consults the discovered writer endpoint: when the
writer advertises `payloadEncrypted()` and the key material is missing, the
sample is dropped instead of delivered. Reliable traffic is repaired once the
tokens arrive; best-effort traffic is lost, which matches DDS semantics and is
far better than silent corruption. Writers that do not advertise payload
encryption still pass through unchanged.

## Verification

`zig build test-integration` passes all 213 integration tests, including both
new regressions; `zig build test-all -j1` passes 506 unit tests (one skipped)
and the same integration suite. The first attempt at the encrypted test also
showed why the token flush cadence matters: keys appear within a 200 ms window,
so the test waits for the key explicitly rather than sleeping a fixed time.

The latency benefit itself is the same mechanism already measured for
unsecured participants (8.25 us p50 / 15.3 us p99 over 200000 round trips);
this change extends it to the secured configuration rather than introducing a
new fast path.

Reproduce:

    zig build test-integration --summary all
    zig build test-all -j1 --summary all
