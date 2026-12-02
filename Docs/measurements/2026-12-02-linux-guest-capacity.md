# Mixed-workload runner capacity, 2 December 2026 UTC

An 8 GiB Bootstrap guest got Coordinator’s result to developers 24–26 seconds earlier when all four jobs arrived together. Relay and Container finished last in every run. The two batches took 10 and 26 seconds longer with the smaller guest. Keep the existing 12 GiB default for this workload.

| Simultaneous pair | Guest | Fourth job started | Coordinator finished | All four finished |
| --- | ---: | ---: | ---: | ---: |
| 1, smaller guest ran first | [12 GiB](https://github.com/juhokoskela/yieldd/actions/runs/46983162469) | 47s | 107s | 544s |
| | [8 GiB](https://github.com/juhokoskela/yieldd/actions/runs/46981494611) | 35s | 81s | 554s |
| 2, stock guest ran first | [12 GiB](https://github.com/juhokoskela/yieldd/actions/runs/46984793275) | 46s | 104s | 537s |
| | [8 GiB](https://github.com/juhokoskela/yieldd/actions/runs/46986354881) | 36s | 80s | 563s |

Both stock bursts assigned Bootstrap first. Coordinator waited 44s each time. With the smaller guest it waited 13s and 14s. Bootstrap took 18s in all four bursts. In both 8 GiB bursts it finished before the last macOS job started.

| Job | Median queue, 12 GiB | Median queue, 8 GiB | Median job duration, 12 GiB | Median job duration, 8 GiB |
| --- | ---: | ---: | ---: | ---: |
| Bootstrap | 12s | 13.5s | 18s | 18s |
| Coordinator | 44s | 13.5s | 59s | 65s |
| Swift | 27.5s | 28.5s | 189.5s | 191.5s |
| Relay and Container | 29s | 33.5s | 509s | 523s |

Before the trials, the threshold for a repeatable slowdown was the larger of 5s or 5% of the stock job duration. Coordinator exceeded its 5s threshold in both pairs, taking 6s longer after starting. Its original workload took 5s longer in each pair, including 5s and 3s of extra Go setup time. Swift took 3s and 1s longer, and Relay took 6s and 22s longer. Those increases were within their respective thresholds. Two reversed-order pairs describe this workload on one Mac.

## What ran

One Apple M5 Pro with 48 GiB of physical memory and a 36 GiB runner budget ran four real GitHub Actions jobs. Swift and Relay each used their normal 8 GiB macOS guest. Coordinator used its normal 12 GiB Linux guest. Bootstrap ran the same 21 Node tests on the same Linux image with four vCPUs in both arms. With stock sizing all four guests request 40 GiB. With an 8 GiB Bootstrap guest they request 36 GiB.

The stock Linux scale set reserves memory before the runner learns which job it will receive. To select Bootstrap, the experiment cold-started a repository JIT runner with a unique label on the same Mac. The host started it when the two macOS reservations and Coordinator's Linux reservation left 8 GiB available. This comparison measures the combined effect of sizing and routing. Each measured run used the same commit, warm cache keys and job steps, including the signed app build, Rust tests, Go race tests, archive transfers and Container installer build. The simultaneous bursts used one workflow dispatch each. [Experiment workflow](https://github.com/juhokoskela/yieldd/blob/0d9ac6e6cf3074aa0e816de76dec43c1019f0336/.github/workflows/ci.yml)

The staged pair submitted Bootstrap after GitHub identified the three running peers. Its queue fell from 51s to 14s. Bootstrap took 18s on either guest, Relay took 525s in each batch, and the final check finished in 562s and 555s. All four original jobs had timed steps in progress together for 12s on the smaller guest, while Relay was setting up Go. [Stock peers](https://github.com/juhokoskela/yieldd/actions/runs/46977555646) · [Stock Bootstrap](https://github.com/juhokoskela/yieldd/actions/runs/46977675571) · [8 GiB peers](https://github.com/juhokoskela/yieldd/actions/runs/46979817060) · [8 GiB Bootstrap](https://github.com/juhokoskela/yieldd/actions/runs/46979920186)

Queue time starts at GitHub job creation. Job duration uses GitHub’s start and completion timestamps. The batch clock starts at workflow creation and stops when GitHub records the last successful job. The peer jobs also checked that the experiment guest had been removed before releasing their reservations. The CSV records the duration of that check and the span from checkout through the last original workload step separately. [Per-job timestamps](2026-12-02-linux-guest-capacity.csv)

## Host load and exclusions

In the first 90s of each simultaneous burst, macOS reported warning-level memory pressure in 32 of 45 samples with the 8 GiB guest, compared with 13 and 2 samples at stock sizing. The host recorded zero swap-outs during those 90s in all four bursts. Across the complete bursts it swapped out 604 MiB in the first stock run and zero in the other three. Thermal readings stayed nominal and the host heartbeat timer’s 95th-percentile delay stayed around 10ms. The Bootstrap job’s cgroup peaked at 356–362 MiB across all six batches. Its out-of-memory kill count was zero throughout. The host timer measures scheduler delay. Interactive application latency remains unmeasured.

All 24 jobs in the six measured batches passed. Two attempts were excluded. The cache warm-up exposed a test-harness dependency on Python, absent from the Linux guest. In an early staged attempt, the smaller guest passed Bootstrap but its host-side cleanup left a socket, so the harness canceled the three peers. The harness removed that socket on subsequent runs. After the experiment, the host had zero active jobs, runner reservations, experiment VMs or experiment registrations. [Warm-up](https://github.com/juhokoskela/yieldd/actions/runs/46975636874) · [Interrupted attempt](https://github.com/juhokoskela/yieldd/actions/runs/46979293337)
