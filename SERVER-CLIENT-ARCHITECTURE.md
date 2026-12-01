# Server-client architecture

The Go coordinator listens for GitHub Scale Set demand per repository and platform, prefers connected Macs, and dispatches hosted fallback where configured. Macs connect in the foreground or via the login agent. See [Server/README.md](Server/README.md) and [Docs/connected-mac-prototype.md](Docs/connected-mac-prototype.md).

## Responsibilities

GitHub remains the source of truth for workflow jobs. The server decides placement; each Mac owns local machines and cleanup.

- **Server**: Listen to Scale Set demand/job events via [actions/scaleset](https://github.com/actions/scaleset/tree/v0.4.0), enforce repository policy, track Mac slot availability, issue expiring declarative offers (never shell commands), request JIT runner config from GitHub, reconcile expired offers and hosted fallback.
- **Mac client**: Hold an outbound authenticated HTTPS long poll on TCP 443 (no inbound ports; disconnect expires availability), accept/decline offers, run one ephemeral guest per assignment, and persist local recovery journals.

## Repository authorization

Intended authorization is a GitHub App installation (selected repositories or all installation-accessible repositories); the current coordinator uses a server-only `GH_TOKEN` and explicit `--repositories`. Repository policy and broad GitHub credentials stay on the server; Macs only receive single-assignment JIT configurations.

## Assignment flow & queue semantics

1. Scale Set listener acquires demand and reports assigned-job count.
2. Coordinator compares demand with active leases and offers an available Mac slot, or dispatches hosted fallback (`yieldd-infra` bootstrap workflow with per-bootstrap secret and explicit user-configured runner label — never a `yieldd` label) if no slot is available or an unaccepted offer expires.
3. Mac accepts before the 5s deadline, receives one-time JIT config, boots the guest, and runs one job directly against GitHub.
4. Mac destroys the guest, acknowledges cleanup, and re-advertises the slot; GitHub events and reconciliation confirm final state.

Invariants: one provisioning owner per capacity unit, one job per slot, repository authorization before every assignment, expiring offers/reservations, bounded wait before fallback, and durable intent before every external side effect. Missing pickup never triggers replacement without reconciling the original attempt.

## Open questions

- Automated device enrollment and token rotation (currently manual single-device token).
- Automatic remediation for permanently lost Macs (currently requires explicit operator confirmation).
- Multi-device scheduling, fairness, and per-repository concurrency limits.
