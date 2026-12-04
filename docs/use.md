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
| 64 | usage |

## Pool config

`~/Library/Application Support/simq/config.json`, written by `install`; `simq config` prints it.

| key | default | |
| --- | --- | --- |
| `workers` | 2 | simulators in the pool, one worker each |
| `model` | iPhone 17 | simulator device type |
| `runtime` | null | iOS runtime; null is the newest |
| `leaseSeconds` | 30 | a job is re-queued when its worker stops heart-beating for this long |
| `maxConcurrentBuilds` | 1 | builds of different projects take turns too |
| `allowSimulatorServiceRestart` | false | let healing restart CoreSimulatorService, which disturbs every simulator |
| `pruneResultDays` | 7 | |
| `pruneDerivedDays` | 14 | |
| `pruneIntervalHours` | 6 | the broker cleans up on its own; 0 is off |
| `diskWarnGB` | 60 | `simq doctor` warns above it |
| `xcodebuild`, `xcrun` | | the tools to run |

Restart the agents after editing (`scripts/install.sh` again).

## Home

Everything lives in `~/Library/Application Support/simq`: the queue (`queue/{incoming,running,done}`), DerivedData,
artifacts and the socket. `SIMQ_HOME` moves all of it; `SIMQ_SOCKET` moves only the socket.
