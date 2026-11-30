# Runner network relay

This directory contains the per-guest IPv4 network relay (`yieldd-network-relay`), its `gvisor-tap-vsock` patch (`gvproxy.patch`), and the Apple Container fork patch (`container.patch`). See [runner boundaries](../../Docs/runner-boundaries.md) and the [Linux integration runbook](../../Docs/linux-runner-network.md) for policy and deployment details.

## Protocol and limits

- **Guest datapath**: Single IPv4 point-to-point connected `unixgram` frame socket (`192.168.127.2/24` guest, `192.168.127.1` gateway), IPv6 dropped, non-DNS UDP dropped, 64 KiB frame cap, 128 in-flight outbound TCP handshakes.
- **Destination policy**: Denies loopback, private/CGNAT/link-local/multicast/reserved ranges, and all current host interface IPs on every outbound dial.
- **DNS**: Intercepts guest UDP/TCP port 53 and forwards `A` lookups to `1.1.1.1:53` over TCP (no host resolver or mDNS). Positive `A` responses (valid CNAME chain, non-zero RFC 2181 TTL, ≤32 RRs) are cached per relay up to 2,048 entries for min TTL (capped at 5m). Concurrent queries for the same name coalesce (≤64 waiting guest handlers, ≤16 distinct guest-initiated upstream queries); up to 4 idle upstream TCP connections are reused while under 8s idle and 60s total age, revalidated against current host addresses before reuse.
- **Local services**: Optional SSH forwarder over a private Unix socket (`--ssh-socket`) and optional loopback job-cache proxy (`--cache-endpoint`, `--cache-grant-secret`).

## Build and check

```sh
bash Prototypes/RunnerNetwork/check.sh
```

Public-network and fuzz checks:

```sh
(cd Prototypes/RunnerNetwork && YIELDD_NETWORK_LIVE=1 go test -modfile ../../.build/network-relay.mod -run TestPublicHTTPS -v -timeout 30s)
(cd Prototypes/RunnerNetwork && go test -modfile ../../.build/network-relay.mod -run '^$' -fuzz FuzzFrameBoundary -fuzztime 10s -parallel 2)
```
