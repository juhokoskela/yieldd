# yieldd

`yieldd` turns spare Apple Silicon Mac resources into ephemeral GitHub Actions runners. A Go coordinator routes queued jobs to a connected Mac or hosted fallback; the Mac runs in a terminal or as a login agent with a menu bar companion (`yieldd.app`) for pause/resume, battery policy, Meeting Mode, and live status.

## Requirements

- Apple Silicon Mac on macOS 26+, Swift 6.2+
- Go matching `Prototypes/RunnerNetwork/go.mod` (network relay) and `rustup` (archive cache service)
- A configured [quota-limited APFS volume](Docs/runner-storage.md) for guest storage (separate from host recovery journals)
- Linux runners: [pinned Container fork](Docs/linux-runner-network.md) with relay-aware machine support
- macOS runners: user-prepared template bundle on the guest-storage volume ([Docs/macos-template.md](Docs/macos-template.md))

`yieldd` rejects empty `PATH` components. Every guest uses a per-guest network relay with no NAT fallback (public IPv4 TCP/UDP + fixed public DNS only; no IPv6, LAN/VPN DNS, or host/private access). See [Docs/runner-boundaries.md](Docs/runner-boundaries.md).

## Build and test

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift build
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer swift test --no-parallel
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer Scripts/build-local-app.sh
.build/yieldd.app/Contents/MacOS/yieldd doctor [--template /absolute/path/VM.bundle]
```

Use the packaged `.build/yieldd.app/Contents/MacOS/yieldd` for macOS commands (bare `swift run` lacks the virtualization entitlement and bundled relay). `doctor` never starts or mutates Container.

## Guest image & machine tests

Start Container on the quota volume and build the Ubuntu 24.04 guest image (systemd PID 1, Docker, pinned ARM64 Actions runner, `gh`, `zstd`, unprivileged `runner` user, 4 vCPUs, 12 GiB ceiling, 8 GiB soft threshold under warning/unknown memory pressure, `/dev/shm` resized to half guest RAM):

```sh
container system start --app-root /Volumes/YielddRunners/container
container build -t local/yieldd-guest:dev Guest
.build/yieldd.app/Contents/MacOS/yieldd machine-test
```

For macOS template validation (8 GiB normal / 6 GiB constrained, virtual output-only audio device, checks SSH, guest helper protocol versions, console login, GUI launchd domain, Xcode, iOS simulator boot & screenshot, 10m limit):

```sh
.build/yieldd.app/Contents/MacOS/yieldd machine-test --template /absolute/path/VM.bundle
```

Optional local Actions cache: [Docs/job-caches.md](Docs/job-caches.md).

## Running at login & recovery

Enroll via `Scripts/install-local-agent.sh` and verify with `yieldd agent status` plus a trusted `Runner test` or `macOS runner test` workflow matching the issued runner name on coordinator logs. See [Docs/connected-mac-prototype.md](Docs/connected-mac-prototype.md) for Keychain enrollment, pause/drain, upgrades, and recovery. Use `yieldd recover` for interrupted machine tests; reconnect with the original coordinator and device ID for interrupted workflow assignments.
