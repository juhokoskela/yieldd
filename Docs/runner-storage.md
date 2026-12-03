# Quota-limited runner storage

Linux machines and macOS VMs require a dedicated APFS volume with a hard quota (shared by Apple Container data, macOS templates, and disposable clones; does not reserve free host space).

```text
/Volumes/YielddRunners/                 APFS volume with operator-chosen quota
  container/                            Apple Container data (including guest logs)
  VM.bundle/                            macOS template (optional)
  macos-runners/                        disposable runner clones
~/Library/Application Support/yieldd/   outside the guest volume
  storage.json                          pinned volume UUID and mount point
  linux-machine-test, connected*runner*.json   cleanup journals
  runner.lock
```

Before guest creation, `yieldd` verifies volume UUID, hard quota, and paths (rejecting missing mounts, swapped/unlimited volumes, or templates outside the volume). Disk cleanup requires the original volume and `storage.json`; missing storage never counts as clean. Never delete `storage.json` or cleanup journals to bypass storage checks.

## Set up a Mac

Finish pending cleanup (`yieldd recover` or reconnecting) and stop any non-yieldd Apple Container workloads before configuring storage. Create an encrypted APFS volume with a quota (example 256 GiB), verify the quota with `diskutil apfs list`, and bind it:

```sh
runner_quota_gib=256
runner_container="$(diskutil info -plist /System/Volumes/Data | plutil -extract APFSContainerReference raw -)"
sudo diskutil apfs addVolume "$runner_container" APFS YielddRunners \
  -quota "$((runner_quota_gib * 1024 * 1024 * 1024))" -passprompt
sudo chown "$(id -u):$(id -g)" /Volumes/YielddRunners && chmod 700 /Volumes/YielddRunners

DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer Scripts/build-local-app.sh
.build/yieldd.app/Contents/MacOS/yieldd storage configure --volume /Volumes/YielddRunners
.build/yieldd.app/Contents/MacOS/yieldd storage status
```

Unlock and mount encrypted volumes before starting `yieldd` after reboot.

### Linux & macOS

Start Container with a fresh root on the quota volume (never copy an old root — its metadata embeds absolute paths):

```sh
container system stop
container system start --app-root /Volumes/YielddRunners/container
container system status --format json
container build -t local/yieldd-guest:dev Guest
container builder stop
```

Verify `paths.appRoot` (or `appRoot`) points to `/Volumes/YielddRunners/container`. Machine-bundle cleanup checks `plugin-state/machine-apiserver/machines/` (recheck when upgrading Container).

For macOS, shut down the template VM, copy it onto the quota volume (outside `macos-runners`), and validate:

```sh
ditto /Users/YOUR_USER/VM.bundle /Volumes/YielddRunners/VM.bundle
.build/yieldd.app/Contents/MacOS/yieldd machine-test --template /Volumes/YielddRunners/VM.bundle
```

## Full volume & unlisted machine bundles

When APFS hits quota, host recovery journals remain writable. Stop `yieldd`, free disposable data on the quota volume (including any leftover `macos-probes/` directory from earlier versions once stopped), restart Container with `--app-root`, and retry recovery. If a stopped machine bundle remains unlisted under `container/plugin-state/machine-apiserver/machines/<runner-id>` after restarting Container: stop `yieldd` and `container system stop`, confirm no guest process remains, remove only that exact runner bundle (keeping `storage.json` and journals), restart Container with `--app-root`, and rerun recovery.

## Integration test

```sh
YIELDD_STORAGE_INTEGRATION=1 \
  DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer \
  swift test --no-parallel --filter storageQuotaStopsWritesButNotRecoveryJournal
```
