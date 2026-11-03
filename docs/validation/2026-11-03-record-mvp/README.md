# commz MCAP recording/replay validation — 2026-11-03

## Scope

This evidence covers the recording portion of milestone 6:

- mapping IPC samples to MCAP messages
- optional schema registration
- MCAP finish/byte-buffer production
- zero-copy message iteration with `Player`
- replay into a topic publisher

It does **not** cover a live recording daemon, file persistence policy, chunked
compression, or diagnostics.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 73/73 tests passed
+- run test commz-unit-tests 63 pass (63 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- Three IPC samples (`alpha`, `beta`, `gamma`) are recorded into an MCAP buffer,
  read back with matching channel id, sequence and payload, and replayed into a
  second topic with matching payloads.
- A schema record registers successfully and is skipped by the message reader.
- Recording after `finish()` is rejected.
- A non-MCAP buffer is rejected with `BadMagic`.
- `saveToFile` persists a two-message MCAP file that parses back to `one`, `two`.

## Known limits

- `saveToFile` writes one file; there is no rotator or live daemon.
- The MCAP writer uses the default (uncompressed) record path.
- `Player` uses an arena for MCAP side-car metadata; message payloads remain
  zero-copy views into the caller's buffer.
- No live subscription/recording daemon or diagnostics statistics export.
