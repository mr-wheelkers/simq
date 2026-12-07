# How it works

```
 clients ──submit/get/cancel──▶  simq broker  ◀──claim/heartbeat/report──  simq worker 1 ─▶ simq-1 (simulator)
 (simq CLI)     Unix socket      disk queue                                 simq worker 2 ─▶ simq-2
                                 leases                                          │
                                 results                                    shared per-project DerivedData
                                                                            (build lock: one build at a time)
```

## Broker

`simq broker`, launchd `dev.simq.broker`. It owns the queue on disk
(`~/Library/Application Support/simq/queue/{incoming,running,done}`), hands jobs out as leases, re-queues a job
when its worker stops heart-beating (crash, `kill -9`), gives up after 3 attempts, and stores results. Clients only
talk to the broker.

## Workers

`simq worker N`, launchd `dev.simq.worker.N`: one per simulator. A worker claims a job, then

1. runs the project's `generate` hook (e.g. `xcodegen`) and `xcodebuild build-for-testing` into a DerivedData
   directory per project, **skipped** when the source fingerprint (git tree + dirty diff + untracked files, or file
   mtimes outside git), Xcode build and settings are unchanged since the last build;
2. runs `xcodebuild test-without-building -xctestrun …` on its own simulator, parallel testing off (parallelism
   comes from the pool), per-test timeouts on so a hanging test fails instead of hanging the run;
3. reads `xcresulttool get test-results summary`: pass/fail counts, failing tests with messages, timings, artifact
   paths.

## Self-healing

- Wall-clock timeouts for build and tests; the whole xcodebuild process group is killed.
- A hang watchdog: xcodebuild (build or tests) that prints nothing for `idle_timeout` is killed as hung; by default
  max(900 s, the per-test allowance + 300 s), so a single slow test can still run to its XCTest limit. Heartbeats
  carry the time of the last output, and the broker takes back a job silent for the idle limit + 5 minutes even
  while its worker still heart-beats; it gives up after 2 attempts (`maxAttempts`).
- A run without results is retried once after rebooting the simulator.
- Booting escalates reboot → erase → delete and re-clone from `simq-golden` (→ restart CoreSimulatorService, only
  if `allowSimulatorServiceRestart` is set, since that disturbs every simulator).
- A restarted worker kills what its previous self left running and re-sends an undelivered result.
- launchd restarts crashed daemons.
- **Only `simq-*` simulators** are ever booted, erased, cloned or deleted.

## Design notes

- **Parallel testing is off in workers.** With xcodebuild's default, the small app's run cloned the destination
  three times, relaunched after `(ipc/mig) server died`, and took 146 s instead of 76 s. Parallelism comes from the
  pool: one job per simulator, several simulators.
- **Golden simulator.** A new simulator's first boot runs a data migration that can take minutes. simq boots
  `simq-golden` once and clones worker simulators from it; clones boot in well under a minute.
- **Snapshot mode** ([Projects](projects.md#snapshot-mode)): one simq-owned checkout per repository, shared by all
  its worktrees, so a new worktree does not build cold.
- **Sharding** (`--shards N`): the worker that claims the job builds it, lists its tests (`-enumerate-tests`, cached
  per build), and deals the test classes into N groups, slowest first onto the lightest group, using per-class
  durations recorded from earlier runs. The broker queues one shard per group ahead of other work, any worker takes
  them (the build is warm, so they skip it), and the parent's result is the merge: counts summed, failures
  concatenated, test time = the slowest shard.
- **Builds are serialised per project** with a file lock: exclusive while building, shared while tests read the
  products, so two workers on one project build once.

## Several machines

Not built, but the seams are: jobs carry repo + commit + a saved patch of the dirty tree, workers advertise
capabilities (Xcode build, runtime, model) that jobs match on, results are self-contained JSON, and both schemas are
versioned.
