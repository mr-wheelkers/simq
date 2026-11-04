# simq

A queue for iOS simulator tests. Any number of sessions (people, scripts, Claude Code agents) submit a test run;
an always-on harness runs them one per simulator, with warm DerivedData, and hands back the result. Nobody runs a
cold `xcodebuild build test` behind a lock any more, and nobody fights over a simulator.

```
simq submit --wait            # from an iOS project: build if needed, test, print the result, exit 0/1/2/…
```

## How it works

```
 clients ──submit/get/cancel──▶  simq broker  ◀──claim/heartbeat/report──  simq worker 1 ─▶ simq-1 (simulator)
 (simq CLI)     Unix socket      disk queue                                 simq worker 2 ─▶ simq-2
                                 leases                                          │
                                 results                                    shared per-project DerivedData
                                                                            (build lock: one build at a time)
```

- **Broker** (`simq broker`, launchd `dev.simq.broker`): owns the queue on disk
  (`~/Library/Application Support/simq/queue/{incoming,running,done}`), hands jobs out as leases, re-queues a job
  when its worker stops heart-beating (crash, `kill -9`), gives up after 3 attempts, stores results. Clients only talk
  to the broker.
- **Workers** (`simq worker N`, launchd `dev.simq.worker.N`): one per simulator. A worker claims a job, then
  1. runs the project's `generate` hook (e.g. `xcodegen`) and `xcodebuild build-for-testing` into a DerivedData
     directory per project, **skipped** when the source fingerprint (git tree + dirty diff + untracked files, or file
     mtimes outside git), Xcode build and settings are unchanged since the last build;
  2. `xcodebuild test-without-building -xctestrun …` on its own simulator, parallel testing off (parallelism comes
     from the pool), per-test timeouts on so a hanging test fails instead of hanging the run;
  3. `xcresulttool get test-results summary` → pass/fail counts, failing tests with messages, timings, artifact paths.
- **Hang watchdogs**: xcodebuild (build or tests) that prints nothing for `idle_timeout` is killed as hung; default
  max(900s, per-test allowance + 300s), so a single slow test can still run to its XCTest limit. Heartbeats carry
  the time of the last output; the broker takes back a job that has been silent for the idle limit + 5 minutes even
  if its worker still heart-beats, and gives up on a job after 2 attempts (`maxAttempts` in the pool config).
- **Self-healing**: wall-clock timeouts for build and tests (the whole xcodebuild process group is killed); a run
  without results is retried once after rebooting the simulator; booting escalates reboot → erase → delete and
  re-clone from `simq-golden` (→ restart CoreSimulatorService, only if `allowSimulatorServiceRestart` is set, since
  that disturbs every simulator). A restarted worker kills what its previous self left running and re-sends an
  undelivered result. launchd restarts crashed daemons.
- **Only `simq-*` simulators** are ever booted, erased, cloned or deleted.

Multi-machine is not built, but the seams are: jobs carry repo + sha + a saved patch of the dirty tree, workers
advertise capabilities (Xcode build, runtime, model) that jobs match on, results are self-contained JSON, and both
schemas are versioned.

## Install

Needs Xcode (tested with 26.6) and at least one iOS simulator runtime.

```bash
scripts/install.sh                 # or: scripts/install.sh --workers 3 --model "iPhone 17" --runtime 26.5
```

This builds a release binary, copies it to `~/Library/Application Support/simq/bin/simq`, links
`~/.local/bin/simq`, writes `~/Library/LaunchAgents/dev.simq.{broker,worker.N}.plist`, starts them, and runs
`simq doctor`. Run it again to update. The first start takes a few minutes: the workers create `simq-golden`,
boot it once (a new simulator's first boot runs a data migration), and clone `simq-1…N` from it. `simq uninstall [--delete-simulators] [--purge]` removes it.

As a Claude Code plugin: this repository is a plugin and a one-plugin marketplace. Add it (`/plugin marketplace add
<path or repo>`, then `/plugin install simq@simq`), then run `/simq-setup`. The plugin gives sessions a skill (when
and how to submit, how to read results), `/simq-status`, and `/simq-setup` (install, update, doctor, uninstall).

## Use

```bash
simq submit --wait                                # all tests of the project in the current directory
simq submit ~/src/App --wait --kind unit          # unit test bundles only
simq submit --wait --only AppTests/ParserTests --only AppUITests/LoginTests/testLogin
simq submit --wait --shards 2                     # split by test class over 2 workers, one merged result
simq submit --wait --json                         # job + result as JSON
simq submit                                       # queue and print the id; later: simq wait ID
simq status [ID]                                  # workers, queue, recent results / one job
simq log ID [--build] [--follow]
simq cancel ID
simq prune [--days 7] [--derived-days 14] [--dry-run]   # the broker also does this every 6h
simq doctor [--fix]
```

Exit codes of `submit --wait` / `wait`: 0 passed, 1 tests failed, 2 build failed, 3 timeout, 4 infrastructure
error, 5 cancelled, 6 still running, 64 usage.

`--wait`, `wait` and `log --follow` block for at most `--max-wait` seconds (default 540, `SIMQ_MAX_WAIT`; 0 = no
limit). When that runs out they print `ID still running` and exit 6; the job carries on, `simq wait ID` picks it up.
The default fits under an agent's 10-minute shell timeout, so a session never sits on simq for hours.

### `.simq.toml`

Optional; looked up from the submit directory to the git root. Without it simq uses the single
`.xcworkspace`/`.xcodeproj` in the directory and a scheme of the same name.

```toml
workdir = "ios"                    # where xcodebuild runs, relative to this file
project = "App.xcodeproj"          # or: workspace = "App.xcworkspace"
scheme = "App"
test_plan = "Fast"
generate = "xcodegen"              # run before a build (only when one is needed)
build_args = ["-skipPackagePluginValidation", "-skipMacroValidation"]
skip = ["AppUITests/SlowTests"]    # default skips, dropped when --only is given
fingerprint = ["ios"]              # what counts as "the source changed" (default: workdir)
device = "iPhone 17"
runtime = "26.5"
timeout = 1800                     # test run wall clock, seconds
build_timeout = 1800
test_timeout = 600                 # per test (XCTest rounds up to minutes)
idle_timeout = 900                 # kill xcodebuild after this long without output (0 = off)
shards = 2                         # split each run over up to 2 workers by test class
```

Generated projects (`generate`) should be git-ignored, or regenerating them changes the fingerprint.

### Pool config

`~/Library/Application Support/simq/config.json` (written by `install`; `simq config` prints it): `workers`,
`model`, `runtime` (null = newest), `leaseSeconds` (30), `maxAttempts` (2), `maxConcurrentBuilds` (1: builds of different projects take
turns too), `allowSimulatorServiceRestart` (false), `pruneResultDays` (7), `pruneDerivedDays` (14),
`pruneIntervalHours` (6; the broker cleans up on its own, 0 = off), `diskWarnGB` (60; `simq doctor` warns above it),
`xcodebuild`, `xcrun`. Restart the agents after editing
(`scripts/install.sh` again).

`SIMQ_HOME` moves everything (queue, DerivedData, artifacts, socket); `SIMQ_SOCKET` moves only the socket.

## Develop

```bash
swift build
swift test          # queue logic, parsing, worker pipeline and real daemons against a fake xcodebuild
scripts/e2e.sh      # end to end with real simulators: FaultApp (pass/fail/hang) and an optional real project
```

`Tests/SimqCoreTests/Shims/xcodebuild` is the fake: it records builds and test runs, can fail, hang, or produce no
result bundle, and detects two runs on one simulator. `Fixtures/FaultApp` is a tiny XcodeGen app whose tests pass,
fail, run slowly and hang on purpose.

## Benchmarks

Measured on an Apple Silicon MacBook Air, Xcode 26.6, iOS 26.5, iPhone 17 simulator, wall-clock seconds.

| step | small app (plain `.xcodeproj`, 5 tests) | large app (XcodeGen + SwiftPM, 417 tests, 41 UI) |
| --- | --- | --- |
| `build-for-testing`, empty DerivedData | 9s | 307s |
| `build-for-testing`, warm, nothing changed | 2s | 42s — simq skips this entirely |
| `build-for-testing`, warm, one file touched | – | 65s |
| `test-without-building`, unit bundle only | 13s | 40s |
| `test-without-building`, everything | 76s | 869s |

A cold `xcodebuild build test` in a fresh checkout pays the first row every time. Through simq an unchanged tree
goes straight to testing, and a small change rebuilds incrementally.

## Design notes

- **Parallel testing is off in workers.** With xcodebuild's default, the small app's run cloned the destination
  three times, relaunched after `(ipc/mig) server died`, and took 146s instead of 76s. Parallelism comes from the
  pool: one job per simulator, several simulators.
- **Golden simulator.** A new simulator's first boot runs a data migration that can take minutes. simq boots
  `simq-golden` once and clones worker simulators from it; clones boot in well under a minute.
- **Snapshot mode** (`snapshot = true`): DerivedData is per project path, so every new worktree of a repository would
  build cold. A snapshot job carries the commit plus a patch of the dirty tree (untracked files included, built in a
  temporary index and object directory, so the submitter's repository is never written to); the worker applies it in
  one simq-owned checkout per repository (`git clone --shared`), shared by all worktrees.
- **Sharding** (`--shards N`): the worker that claims the job builds it, lists its tests (`-enumerate-tests`, cached
  per build), and deals the test classes into N groups, slowest first onto the lightest group, using per-class
  durations recorded from earlier runs. The broker queues one shard per group ahead of other work, any worker takes
  them (the build is warm, so they skip it), and the parent's result is the merge: counts summed, failures
  concatenated, test time = the slowest shard.
- **Builds are serialised per project** with a file lock: exclusive while building, shared while tests read the
  products, so two workers on one project build once.

## Roadmap

Planned work is tracked in [GitHub issues](https://github.com/mr-wheelkers/simq/issues) and the
[simq roadmap](https://github.com/users/mr-wheelkers/projects/4) project.

## License

MIT — see [LICENSE](LICENSE).
