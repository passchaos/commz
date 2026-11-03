# commz SSDP validation — 2026-11-03

## Scope

This evidence covers the SSDP portion of milestone 4:

- NOTIFY, M-SEARCH and HTTP/1.1 200 OK encoding
- bounded header parsing with required-header checks
- UDP transport and unicast search/response exchange
- multicast responder/browser helpers

It does **not** cover a complete UPnP device stack, description documents,
gossip, or a durable central registry.

## Commands

```sh
cd /home/passchaos/project-z/commz
zig fmt .
zig build test --summary all
```

## Results

```text
Build Summary: 11/11 steps succeeded; 83/83 tests passed
+- run test commz-unit-tests 73 pass (73 total)
+- run test commz-integration-tests 10 pass (10 total)
```

## What the tests prove

- NOTIFY, M-SEARCH and 200 OK messages round-trip through the parser with the
  expected USN/NT/ST/LOCATION headers.
- Unknown start lines, malformed headers, missing required headers and
  oversized messages are rejected.
- A unicast M-SEARCH sent to a responder socket is parsed, answered with a
  200 OK, and parsed by the browser.

## Known limits

- No full UPnP description/control/eventing stack.
- No multicast cache, retry policy, or conflict handling.
- Gossip and a durable central registry remain absent.
