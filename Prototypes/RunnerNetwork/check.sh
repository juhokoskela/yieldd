#!/bin/bash
set -euo pipefail

prototype_dir="$(cd "$(dirname "$0")" && pwd)"
repo_root="$(cd "$prototype_dir/../.." && pwd)"
source "$repo_root/Scripts/prepare-runner-container.sh"
bash "$repo_root/Scripts/build-network-relay.sh"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"

bash "$repo_root/Scripts/test-prepare-patched-source.sh"
bash "$prototype_dir/test-machine-init.sh" "$container_source/Sources/Plugins/MachineAPIServer/Resources/init"
cd "$prototype_dir"
go test -modfile "$relay_module" -race -timeout 90s ./... || {
    if [[ -z "${RELAY_TRIAL_FAILURE_FILE:-}" ]]; then exit 1; fi
    echo "Go race suite failed" > "$RELAY_TRIAL_FAILURE_FILE"
}
go vet -modfile "$relay_module" ./...
case "${GITHUB_EVENT_NAME:-local}" in
    push|pull_request) ;; # The main CI workflow runs the full Swift suite.
    *)
        YIELDD_TEST_RELAY="$repo_root/.build/yieldd-network-relay" \
            swift test --package-path "$repo_root" --no-parallel \
            --filter 'RunnerNetworkRelayTests|RunnerNetworkTests|PacketSocketTests|macOSBackend|runnerNetwork|LinuxRunnerNetworkTests|monitoredProcess' -j 6
        ;;
esac
swift build --package-path "$container_source" --target MachineAPIService -j 6
swift build --package-path "$container_source" --product container -j 6
"$container_source/.build/debug/container" machine create --help | grep -q -- --network-socket
"$container_source/.build/debug/container" machine boot --help | grep -q 'without terminal input'
swift test --package-path "$container_source" \
    --filter 'MachineConfigTests|ContainerConfigurationResourcesTests|ClientProcessSignalTests' -j 6
if [[ -n "${RELAY_TRIAL_FAILURE_FILE:-}" && -f "$RELAY_TRIAL_FAILURE_FILE" ]]; then
    echo 'Container checks completed after the Go race suite failed.'
else
    echo "Relay and Container fork checks passed. No VMs or installed services were started."
fi
