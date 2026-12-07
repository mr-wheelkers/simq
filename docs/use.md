# Use

## CLI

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
simq config                                       # print the pool config
```

`--only` and `--skip` take xcodebuild test identifiers: `Target`, `Target/Class` or `Target/Class/test`. `submit`
also takes `--scheme`, `--priority`, `--timeout`, `--test-timeout`, `--device`, `--runtime` and `--label`, which
override the project's [`.simq.toml`](projects.md) for one run, and `--snapshot` or `--in-place` to choose
[snapshot mode](projects.md#snapshot-mode).

`submit --wait` prints progress to stderr (`queued (position 2)`, `running on host/1: building`, `… testing`) and
the result to stdout: pass/fail counts, the failing tests with their messages, timings and artifact paths.

## Exit codes

Of `submit --wait` and `wait`:

| exit | meaning |
| --- | --- |
| 0 | all tests passed |
| 1 | tests failed |
| 2 | build failed (`simq log ID --build` has the full log) |
| 3 | timeout: a test or the run hung |
| 4 | infrastructure error: simulator, xcodebuild crash |
| 5 | cancelled |
| 6 | still running: the wait ran past `--max-wait`; the job carries on, and `simq wait ID` picks it up |
| 64 | usage |

`--wait`, `wait` and `log --follow` block for at most `--max-wait` seconds (default 540, `SIMQ_MAX_WAIT`; 0 = no
limit). The default fits under an agent's 10-minute shell timeout, so a session never sits on simq for hours.

## Pool config

`~/Library/Application Support/simq/config.json`, written by `install`; `simq config` prints it.

| key | default | |
| --- | --- | --- |
| `workers` | 2 | simulators in the pool, one worker each |
| `model` | iPhone 17 | simulator device type |
| `runtime` | null | iOS runtime; null is the newest |
| `leaseSeconds` | 30 | a job is re-queued when its worker stops heart-beating for this long |
| `maxAttempts` | 2 | a job re-queued this many times fails as an infrastructure error |
| `maxConcurrentBuilds` | 1 | builds of different projects take turns too |
| `allowSimulatorServiceRestart` | false | let healing restart CoreSimulatorService, which disturbs every simulator |
| `pruneResultDays` | 7 | |
| `pruneDerivedDays` | 14 | |
| `pruneIntervalHours` | 6 | the broker cleans up on its own; 0 is off |
| `diskWarnGB` | 60 | `simq doctor` warns above it |
| `xcodebuild`, `xcrun` | | the tools to run |
| `pools` | [] | more pools beside the main one, below |

Restart the agents after editing (`scripts/install.sh` again).

## Apple Watch and other pools

`workers` × `model` is the main pool. `pools` adds more, each with its own simulators, for example Apple Watch beside
iPhone:

```bash
scripts/install.sh --pool "watch:Apple Watch Series 11 (46mm):1"   # NAME:MODEL[:WORKERS]
scripts/install.sh --pool "watch:0"                                # remove it
```

which writes

```json
"pools": [{ "name": "watch", "model": "Apple Watch Series 11 (46mm)", "workers": 1 }]
```

A pool's workers are numbered after the main pool's (`dev.simq.worker.3`, …) and its simulators are named
`simq-<name>-N`, cloned from `simq-<name>-golden`. Each pool runs the newest installed runtime that can create its
model, or `runtime` when set. An iPad pool works the same way (`--pool "ipad:iPad Air 11-inch (M3):1"`).

A job only goes to a worker of its platform: watchOS jobs to watch pools, every other job to iOS pools. The platform
comes from the project ([`platform`](projects.md#platform)). Among workers of one platform, `device` and `runtime` in
`.simq.toml` pick the pool.

## Home

Everything lives in `~/Library/Application Support/simq`: the queue (`queue/{incoming,running,done}`), DerivedData,
artifacts and the socket. `SIMQ_HOME` moves all of it; `SIMQ_SOCKET` moves only the socket.
