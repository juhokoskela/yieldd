# Relay and Container on fresh macOS runners

On yieldd’s four-vCPU M5 Pro runner, restoring the Swift package’s `.build` directory cut 6m 53s and 5m 09s from complete GitHub Actions jobs. Both kept the debug checks, race suite, release build and installer packaging. The 1.95 GiB gzip archive cost 6m 11s to save and evicted 10 entries across six other cache scopes on this Mac. Use build caching where the toolchain and checkout path recur and the archive store has room. Supplying zstd to the standard cache action applies across workflows. It reduced full-build compression from 143–146s to 14–15s on the same guest.

## Jobs on yieldd

Each row is a separate GitHub Actions job. Queue time runs from workflow creation to the job start. Job duration includes runner setup, cache transfer and post-job steps. All six ran serially on AC power with the same four-vCPU, 8 GiB guest template and the same warm Go cache. The first three ran in the order build cache, control, Git repositories. The next three ran in reverse order. An additional control stopped during packaging when the Mac switched power sources and entered Meeting Mode. Its replacement ran after the pause. Background host activity could vary between jobs. [Interrupted control](https://github.com/juhokoskela/yieldd/actions/runs/47080472551/job/144162783482)

| Cache | GitHub job | Queue | Assigned to finished | Swift cache restore | Check step | Build installer |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| No Swift cache | [Run A](https://github.com/juhokoskela/yieldd/actions/runs/47074852005/job/144143319513) | 33s | 11m 36s | none | 5m 59s | 4m 41s |
| No Swift cache | [Run B](https://github.com/juhokoskela/yieldd/actions/runs/47086621443/job/144184342958) | 32s | 9m 42s | none | 5m 24s | 3m 31s |
| Dependency repositories | [Run A](https://github.com/juhokoskela/yieldd/actions/runs/47076915503/job/144150444475) | 34s | 10m 32s | 3s | 5m 03s | 4m 34s |
| Dependency repositories | [Run B](https://github.com/juhokoskela/yieldd/actions/runs/47078797287/job/144156974928) | 27s | 9m 12s | 2s | 4m 49s | 3m 38s |
| Package build directory | [Run A](https://github.com/juhokoskela/yieldd/actions/runs/47073945751/job/144140183128) | 30s | 4m 43s | 24s | 2m 08s | 1m 28s |
| Package build directory | [Run B](https://github.com/juhokoskela/yieldd/actions/runs/47088377601/job/144190463579) | 26s | 4m 33s | 24s | 2m 15s | 1m 09s |

The cold job that seeded the cache took 20m 28s, plus 48s in the queue. The job restored the same Go cache, built the package from source and uploaded 2,089,334,285 bytes. It also spent 11s attempting to save a repository archive already present. About 3m 45s elapsed from starting tar to the first upload-progress record, then another 2m 23s to finish the transfer. Both warm jobs restored the archive in 24s. At the observed per-hit savings, one or two warm jobs would recover the initial build-archive save time. The preceding ordinary PR job at `97f74de` took 8m 50s after 1m 26s in the queue on the previous day. The same-day controls above measure the cache effect under this trial’s conditions. [Cold cache fill](https://github.com/juhokoskela/yieldd/actions/runs/47070485936/job/144128338829) · [Original PR job](https://github.com/juhokoskela/yieldd/actions/runs/46968692870/job/143777049846)

From workflow dispatch through completion, the build-cache jobs finished 6m 56s and 5m 15s sooner than their respective yieldd controls.

The 364 MiB Git-repository cache saved 1m 04s and 30s across the two yieldd comparisons. Its original save left every other cache entry in place. On a separate guest, resolving all 35 locked package revisions took 91.50s cold and 28.93s and 29.83s with the mirrors, plus 4s for the actual restore. The disk guard stopped the fourth resolution at 4.69 GiB of host free space. [Resolver comparison](https://github.com/juhokoskela/yieldd/actions/runs/47067519790/job/144118235723)

## Jobs on GitHub-hosted M1s

The two GitHub runner images reported the same macOS build, SDK, Xcode and Swift compiler. The November 30 image created the archive.

| GitHub runner image | No Swift cache | Git repositories | Package build directory | Time saved by the build cache |
| --- | ---: | ---: | ---: | ---: |
| 20261123.0526.1 | [22m 59s](https://github.com/juhokoskela/yieldd/actions/runs/47064930018/job/144109384422) | [25m 34s](https://github.com/juhokoskela/yieldd/actions/runs/47060572040/job/144094739197) | [19m 37s](https://github.com/juhokoskela/yieldd/actions/runs/47060559258/job/144094703009) | 3m 22s |
| 20261130.0538.1 | [24m 50s](https://github.com/juhokoskela/yieldd/actions/runs/47061068695/job/144096417386) | [24m 58s](https://github.com/juhokoskela/yieldd/actions/runs/47061079680/job/144096452618) | [11m 32s](https://github.com/juhokoskela/yieldd/actions/runs/47061057361/job/144096378721) | 13m 18s |

The hosted build archive was 1.79 GiB. GitHub took 50s to save it and 53–76s to restore it. On the image that wrote it, the release build logged 45 compilation steps. On the older image it logged 650. Both matching controls logged 958. Each image contributed one observation per strategy. The six jobs queued for 27m 53s to 1h 12m 35s. Including the queue, the older-image build-cache trial finished 3m 21s sooner than its control. On the newer image the cache-hit job queued 22m 46s longer and finished 9m 28s later from dispatch. [Hosted cache fill](https://github.com/juhokoskela/yieldd/actions/runs/47057011895/job/144082815420)

## The shared cache budget

The installed archive service allowed 8,417,947,648 published bytes. Immediately before the first full build archive, 1,994,010,565 bytes were available. The gzip save exceeded that by 95,323,720 bytes. The service then reclaimed old entries to bring usage below 90% of the budget. Consecutive commits in a read-only copy of the cache index showed 31 entries in other scopes before publication and 21 after eviction. The other scopes’ combined size fell from 5,794,862,263 bytes to 4,594,592,875 bytes. The ten evictions freed 1.12 GiB across six scopes. Seven of those entries had previously been downloaded. Their last use or creation was 8–14 days earlier. The effect on those workflows’ next runs is unknown. [Cache volume allowance](https://github.com/juhokoskela/yieldd/blob/97f74debe49650645bb42ad07309cc1b242fddeb/Sources/Yieldd/ArchiveCacheVolume.swift#L26-L33) · [Eviction target](https://github.com/falcondev-oss/github-actions-cache-server/blob/8786aa9a0b3d057aebad7d5932f36862d67c6299/src/storage.rs#L807-L831)

## The macOS runner’s compression tool

The first guest attempt found a runner-bundle build defect. Xcode 26.6’s `lipo` parsed the binary path as another architecture when it followed `-verify_arch arm64`. Putting the binary path first passed the arm64 check and rejected an x86_64 object on both the Xcode 26.6 guest and the Xcode 27.2 host. [Failed guest check](https://github.com/juhokoskela/yieldd/actions/runs/47089238892/job/144193459643) · [One-line packaging fix](https://github.com/juhokoskela/yieldd/commit/bc6d7c4)

A fresh yieldd guest restored the original full build before running the compiler. On this same tree it ran the pinned cache action’s BSD tar commands with zstd, gzip, gzip and zstd. Every extraction reproduced all 47,235 entries, including file contents, modes and symlink targets. All regular-file modification times matched at nanosecond precision. The normal checks and installer then ran from the final zstd extraction at the original package path. All 17 selected Container tests passed, and the release build logged 44 compilation steps and reproduced the installer file list. The zstd binary used the 1.5.7 source digest and arm64 build flags from PR #74’s macOS runner bundle. [Codec comparison and full job](https://github.com/juhokoskela/yieldd/actions/runs/47090041682/job/144196264774) · [Runner bundle](https://github.com/juhokoskela/yieldd/blob/97f74debe49650645bb42ad07309cc1b242fddeb/Guest/actions-runner/build.sh#L46-L64)

| Complete SwiftPM build | Compress | Extract | Compressed bytes |
| --- | ---: | ---: | ---: |
| gzip | 142.9s and 145.9s | 10.6s and 11.0s | 2,089,424,860 |
| zstd | 13.6s and 14.5s | 8.4s and 8.5s | 1,916,710,502 |

The full-build timings cover compression and extraction inside the guest. The zstd archive was 74 MiB below the headroom available immediately before the original gzip save. Switching codecs creates a new cache version, so both versions can occupy the store during a template change. [GitHub cache versioning](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching#cache-key-matching)

For an actual transfer on the deployed archive service, the guest also saved and restored the smaller dependency repositories using `actions/cache`. Gzip stored 381,188,541 bytes and zstd stored 370,825,939 bytes. The gzip save took 8s and the zstd save took 3s. Both same-guest restores took 3s. The two restored repository trees matched. The count and total bytes in other cache scopes stayed fixed during this transfer. After the trial, the experiment scope held 2.88 GiB in 4 entries, including setup-go’s cache. Those entries follow the store’s normal eviction policy. [Original gzip save](https://github.com/juhokoskela/yieldd/actions/runs/47063642926/job/144105025420) · [Paired restores](https://github.com/juhokoskela/yieldd/actions/runs/47090041682/job/144196264774)

## The ARM64 race build

The pinned September 2024 gVisor module loads a compare-and-swap operand into the wrong register in its ARM64 race build. Idle network workers repeatedly try to park. With `GOMAXPROCS=3` on the local Mac, an idle race-built relay used 2.96–3.02 CPU-seconds per second. Applying the upstream one-register fix reduced that to zero at 10ms measurement resolution. The ordinary relay was already idle. Six early GitHub-hosted M1 runs exceeded the existing 2s TCP burst limit, taking 2.42–3.01s. A complete M1 job passed the same assertion and built the installer after the single-register correction. [Upstream fix](https://github.com/google/gvisor/commit/1b2946c4fa59c1a64643bce962140b5686062601) · [Hosted job with just the upstream fix](https://github.com/juhokoskela/yieldd/actions/runs/47057617991/job/144084852786)

On one deployed four-core yieldd guest, the same race suite ran in both orders after compilation. All 22 enabled tests passed each time. The two opt-in tests followed their usual skip rules. [Four runs on the yieldd guest](https://github.com/juhokoskela/yieldd/actions/runs/47063642926/job/144105025420)

| gVisor module | Wall time | CPU time |
| --- | ---: | ---: |
| September 2024 | 28.12s and 27.42s | 77.63s and 80.56s |
| First fixed Go snapshot | 19.22s and 18.86s | 0.50s and 0.49s |

The tested upgrade uses the first Go snapshot containing the fix and the corresponding upstream UDP callback adaptation. It spans two years of network stack changes. The old netstack consumed the packet when UDP endpoint creation failed. The upstream adapter reports it as unhandled. The production relay built successfully. `go vet`, the uncached race suite, the signed archive helper integration and a live public HTTPS request through the relay passed locally. The separate one-line experiment isolates the cause of the timing change. [Dependency candidate](https://github.com/juhokoskela/yieldd/commit/4954aa8) · [Upstream UDP adapter](https://github.com/containers/gvisor-tap-vsock/commit/372f6603546fff2558f9de8e212e716fb539e4d2)

## Workload and cache validity

The jobs used Xcode 26.6 (17F113), Swift 6.3.3 and Go 1.27.4. The manual runs used PR #74’s build scripts and pull-request test selection. The harness cleared Go’s test-result cache, ran the Relay race suite and vet, built the debug CLI, exercised both CLI help checks, ran all 17 selected Container tests, built the release products and regenerated the unsigned installer. Each completed comparison produced `container CLI version 1.6.0+yieldd (build: release, commit: ca4884f)` and the same SHA-256 for the sorted installer payload paths. [Original workflow](https://github.com/juhokoskela/yieldd/blob/97f74debe49650645bb42ad07309cc1b242fddeb/.github/workflows/network-prototype.yml) · [Measured workflow](https://github.com/juhokoskela/yieldd/blob/9e0ec286861ba1e45588e67c65d1aa6e68c907de/.github/workflows/network-prototype.yml)

The repository cache held SwiftPM’s bare Git repositories. The build cache held the package’s `.build` directory for both configurations. Its key included the runner pool, OS build, Swift toolchain, Xcode, SDK, absolute package path and `Package.resolved`. The package path included the upstream revision and the fork patch digest. After a cache hit, introducing a Swift compiler error failed both debug and release builds. Restoring the tracked source passed the tests and reproduced the release identifier and installer file list. [Changed-source validation](https://github.com/juhokoskela/yieldd/actions/runs/47060589666/job/144094797768)

For 15 of 17 successful Relay PR jobs from November 30 through December 2, logs showed a previous successful build of the same Container revision and fork patch on the same PR merge ref or `main` before assignment. An actual hit also requires a retained archive, matching toolchain and matching path. [First PR job in the sample](https://github.com/juhokoskela/yieldd/actions/runs/46372113502) · [Last PR job in the sample](https://github.com/juhokoskela/yieldd/actions/runs/46968692870/job/143777049846)

The hosted trial’s first cache writer built and tested the Swift package, then finished red on the original Relay race assertion. The next green cold job reproduced the same installer file list. An initial hosted control missed its Go cache. The twelve timed comparisons all passed with the same warm Go dependency key on their respective pool. The yieldd comparison used one runner slot at a time. [Hosted cache creation](https://github.com/juhokoskela/yieldd/actions/runs/47057011895/job/144082815420) · [Green cold build](https://github.com/juhokoskela/yieldd/actions/runs/47058586855/job/144088082547)
