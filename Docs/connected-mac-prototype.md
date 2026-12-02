# One connected Mac

Offers Linux ARM64 containers, macOS ARM64 VMs, or both from one Mac, with concurrent jobs. Application jobs use `runs-on: yieldd` (Linux), `yieldd-linux`, or `yieldd-macos` (if the coordinator warns GitHub dropped `yieldd-linux`, use `yieldd`). Idle slots create no guest and reserve no RAM.

`connect` sizes its worker pool from 75% of physical memory: Linux reserves 12 GiB per guest (cap 16), macOS reserves 8 GiB (cap 2, matching [Apple's macOS virtualization allowance](https://www.apple.com/legal/sla/docs/macOSTahoe.pdf); shut down the template/other VMs first). Critical memory pressure blocks new reservations. All repositories share local workers; each repository/platform queue holds up to 16 assignments, with `--max-fallback-runners` (`YIELDD_MAX_FALLBACK_RUNNERS`, default 1) capping active hosted bootstraps. Local-only repositories never dispatch fallback.

## Setup

Finish jobs and recovery before upgrading from the single-worker protocol; do not carry an active old journal forward. Use the same lowercase UUID (`YIELDD_DEVICE_ID`, `uuidgen | tr '[:upper:]' '[:lower:]'`) and random token (`YIELDD_CLIENT_TOKEN`, `openssl rand -hex 32`) via environment variables on both sides; never share them across Macs.

From `Server/`, start the coordinator:

```sh
GH_TOKEN="$(gh auth token)" go run . \
  --repositories juhokoskela/yieldd \
  --infrastructure juhokoskela/yieldd-infra \
  --fallback-runner '"ubuntu-24.04"' \
  --device-id "$YIELDD_DEVICE_ID" \
  --client-listen 127.0.0.1:8787 \
  --state-dir /Users/juhokoskela/.local/state/yieldd-connected-coordinator
```

Bind native HTTP to loopback (Compose opts into wildcard binding via `--allow-non-loopback-client-listen` with a host-loopback published port). For remote Macs, front it with a trusted HTTPS reverse proxy forwarding `/v1/` (including `/v1/macos/`) and `Authorization`, allowing 20s long polls and 60s operations, with caching and credential/body logging disabled. See [Server/README.md](../Server/README.md#container-deployment-on-linux) for container deployment and `--repositories` / `--local-only-repositories` (the infrastructure repo's own CI must be local-only).

On the Mac, rebuild the guest image and signed app:

```sh
container system start
container build -t local/yieldd-guest:dev Guest
container builder stop
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer Scripts/build-local-app.sh
```

Stop any installed agent before running foreground `connect` (shared ownership lock):

```sh
.build/yieldd.app/Contents/MacOS/yieldd connect \
  --server http://127.0.0.1:8787 \
  --device-id "$YIELDD_DEVICE_ID"
```

Replace `--server` with the HTTPS origin for remote hosts. `connect` holds no GitHub token or `gh`. It prevents automatic idle system sleep while accepting, executing, or cleaning up an assignment (never while idle/backing off). Verify with `gh workflow run runner-test.yml --repo juhokoskela/yieldd --ref main`, expecting `Local offer created`, `Local credentials issued`, and `Local runner cleaned up` without hosted dispatch; stop the client for 30s and re-dispatch to test fallback.

## Enable macOS

Add `--macos-fallback-runner '"macos-26"'` (`YIELDD_MACOS_FALLBACK_RUNNER`) on the coordinator. Update both template guest scripts per [macos-template.md](macos-template.md) (`--protocol-version` must answer `2`, or `3` with `--local-cache`), shut down the template VM, rebuild the Linux image, and run:

```sh
.build/yieldd.app/Contents/MacOS/yieldd connect \
  --server https://yieldd.example.com \
  --device-id "$YIELDD_DEVICE_ID" \
  --platform linux --platform macos \
  --macos-template /Users/juhokoskela/VM.bundle
```

The template path must be absolute and outside the managed clone directory. Omit `--platform linux` for macOS-only. Unadmitted offers are immediately declined so the coordinator reconciles without waiting 5s.

## Connected agent at login

Sign the installed app and relay with an Apple Development identity (with trusted [WWDR G3 intermediate](https://developer.apple.com/help/account/certificates/wwdr-intermediate-certificates/)):

```sh
security find-identity -v -p codesigning
export YIELDD_SIGNING_IDENTITY='<40-character fingerprint>'
Scripts/install-local-agent.sh \
  --server https://yieldd.example.com --device-id "$YIELDD_DEVICE_ID" \
  --platform linux --platform macos --macos-template /absolute/path/VM.bundle
```

Supply `YIELDD_CLIENT_TOKEN` in the environment on first enrollment; the installer stores it as a non-synchronizing login Keychain generic password (separate from `connected-agent.json`). The agent reads Keychain non-interactively; a locked Keychain stops startup and retains recovery records. To retry enrollment after copying, run `Scripts/install-local-agent.sh --retry-enrollment` with the same arguments, fingerprint, and token.

To upgrade: bump `CFBundleVersion` in `Packaging/Info.plist`, reuse the signing identity, run `yieldd agent drain` then `yieldd agent uninstall` from the installed app while the coordinator is reachable, move `~/Applications/yieldd.app` aside, and reinstall. Keep journals, credentials, and old binaries if recovery fails. Unified logs use subsystem `dev.yieldd`, category `agent` (50s shutdown budget).

### Controls and live status

Open the yieldd menu and select a GitHub run to see its workflow and jobs. Once a runner finishes cleanup, **Open Last Run…** takes you back to the most recent known run on this Mac. The login agent keeps this link in memory. The same link appears in `yieldd agent status`.

New guests report the GitHub run ID at job pickup. Rebuild the Linux image or update both runner scripts in the macOS template to get links at pickup. Older guests can still show a link when the coordinator learns which run GitHub assigned.

```sh
yieldd agent status
yieldd agent status --json
yieldd agent pause
yieldd agent drain
yieldd agent resume
yieldd agent meeting-mode on --minutes 30 --cpus 2
yieldd agent meeting-mode off
yieldd agent battery pause
yieldd agent battery allow
yieldd agent abort-job linux-0 yieldd-bootstrap-01234567-89ab-4def-8123-456789abcdef
```

- `pause` persists across restarts, cancels active polls, declines in-flight offers, and lets active jobs finish.
- `drain` pauses and waits for active jobs and cleanup to finish (Ctrl+C cancels only the wait; service restart or concurrent resume fails the wait).
- Battery pause (also in Companion Settings) holds new jobs on battery and clears on AC; Low Power Mode blocks new jobs on AC and battery. Fair thermal pressure caps Meeting Mode to 1 Linux guest at 2 vCPUs; serious/critical pauses admissions.
- `abort-job` requires the exact runner name from `agent status`.
- Controls use a versioned, user-restricted local XPC interface (no network listener). `agent status --json` exposes `live.{paused,manuallyPaused,pauseOnBattery,pausedByBattery}`, worker phases, reservations, coordinator contact, and last error/timestamp (no tokens/JIT). When XPC is unavailable, it reports the last recorded startup/runtime failure history.

## Delivery and recovery

- **Offer & registration protocol**: Offers identify repository, queue owner, runner, slot, and platform (never commands). One long poll per slot; 5s acceptance window (expiry triggers hosted fallback or local-only re-wait), 30s availability lease, 30s registration window. Credentials are issued at most once and delivered via stdin → `ACTIONS_RUNNER_INPUT_JITCONFIG` (never argv or host journals). The Mac client passes the bearer token via environment/Keychain only and refuses HTTP redirects.
- **Journals & startup**: Each slot writes a private durable journal before accepting (`connected-runner[-N].json` / `connected-macos-runner[-N].json`). Startup acquires runner ownership and destroys orphaned local guests before requiring Keychain, then finishes remote acknowledgements across all slots. Never delete journals manually to bypass recovery.
- **Authorization & fencing**: Pickup timeout is 5m. Host renews every 30s (5s retry); offline grace is 60s pre-start, widening to 5m (anchored to last grant) after job start. Coordinator allows 10m startup/pickup, then uses a two-phase fence (`fence_intent` → `fenced`) to confirm idle and remove registration before provisioning replacement capacity while quarantining the Mac slot until destruction is confirmed. Matching completion events durably revoke authorization. Missing renewal, sleep, reclaim, or revocation destroys the guest via the host backend.
- **Containment & quarantine**: After job start, guest/transport failures stop only that assignment without cancelling siblings. Protocol/invalid-offer faults disable a slot immediately; other attributable pre-start faults disable after 3 consecutive failures (or 3 `container system start` failures for Linux). Repair and restart to re-enable.
- **Last-resort manual confirmation**: Only use `--confirm-registration-removed` when coordinator state is permanently lost and you have already confirmed and removed the GitHub runner registration yourself; confirming an active registration can leak capacity or orphan a live runner:

```sh
.build/yieldd.app/Contents/MacOS/yieldd connect \
  --server http://127.0.0.1:8787 \
  --device-id "$YIELDD_DEVICE_ID" \
  --confirm-registration-removed yieldd-bootstrap-REPLACE-WITH-EXACT-RUNNER-UUID
```

See [runner-boundaries.md](runner-boundaries.md) for security boundaries and remaining risks.
