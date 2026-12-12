# Fleet sync performance

[Issue #61](https://github.com/atomantic/PortDeck/issues/61) tracks the cost of scanning an unchanged fleet when opening Fleet or choosing Sync now.

## Results

These are medians of three Debug samples per fleet size, on the same iPhone 17 Pro simulator running iOS 26.5 with Xcode 27.2 (27B52). Each cell shows the baseline (`035ce3b`) followed by the worker build (`c4e5ce1`). Each fleet also contains two deletion records.

| Live profiles | Reads | Writes | Main thread in Keychain (ms) | Main thread CPU (ms) | Entire sync (ms) | First Fleet display tick (ms) |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 1 | 5 → 5 | 0 → 0 | 28.16 → 0.00 | 1.42 → 2.50 | 29.91 → 33.99 | 119.17 → 99.09 |
| 20 | 24 → 24 | 0 → 0 | 134.15 → 0.00 | 4.48 → 4.15 | 138.34 → 152.91 | 248.63 → 97.78 |
| 100 | 104 → 104 | 0 → 0 | 582.41 → 0.00 | 17.61 → 10.98 | 597.67 → 656.17 | 721.06 → 122.16 |

With 100 profiles the median first display tick arrived about 599 ms earlier. The main thread spent zero time in the simulated Keychain in all nine worker samples. Full sync took about 59 ms longer at 100 profiles, so the benefit here is earlier interaction while reconciliation continues. These short runs on a shared machine cannot isolate scheduler overhead.

Each unchanged scan reads the account list once, reads each live and deleted profile separately and checks for the legacy index once. The Keychain double sleeps for 5 ms per read. The operating system can take longer to resume the thread. The measurements use disposable data and simulated responses. They do not predict iCloud propagation delays or device performance.

## What the probe measures

- The first pass times all nine unchanged syncs before any test windows are presented. This keeps window teardown outside the CPU timings. Main-thread Keychain time includes waiting. CPU time uses the main thread's CPU clock around the call and includes unrelated main-thread work while the sync is suspended. The entire sync measures wall time. These columns overlap.
- The second pass presents the actual Fleet screen in a new window. It measures from showing the window to the first display-link callback after layout, a proxy for when the UI can respond. This excludes app startup and does not require fresh health data. Simulated health checks drain before teardown.
- The worker handles Keychain access for reconciliation, JSON coding and merge decisions. SwiftData fetches, revision checks and model changes stay on the main actor. The time spent waiting for an explicit sync to finish still scales with the number of records.
- The probe covers unchanged fleets. See [the concurrency tests](../PortDeckTests/FleetSyncConcurrencyTests.swift) for overlapping requests, edits, removals and opt-out, and [the two-phone release check](ICLOUD_FLEET_RELEASE_CHECK.md) for live delivery.

## Reproduce

Use a checkout containing the [benchmark script](../scripts/benchmarks/run_fleet_benchmark.sh), XcodeGen, the built Tailcat bridge and a disposable booted iPhone simulator with no accounts. Set `UDID` to the simulator identifier. Run the commands sequentially from the repository root.

```sh
mkdir -p build
scripts/benchmarks/run_fleet_benchmark.sh 035ce3b "$UDID" > build/before.log 2>&1
scripts/benchmarks/run_fleet_benchmark.sh c4e5ce1 "$UDID" > build/after.log 2>&1
grep '^FLEET_SAMPLE ' build/before.log build/after.log
```

Each run uses an isolated export of the selected commit with the same [XCTest probe](../scripts/benchmarks/FleetSyncBenchmark.swift). Check both runs for `TEST SUCCEEDED` and nine samples each. Fields after `FLEET_SAMPLE` are live profile count, sample number, reads, writes, main-thread Keychain time, main-thread CPU time, elapsed sync time and first display tick. All times are in milliseconds.
