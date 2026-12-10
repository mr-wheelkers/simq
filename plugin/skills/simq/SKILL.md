---
name: simq
description: Run iOS and watchOS simulator tests (xcodebuild test, XCTest, XCUITest) through simq, the queued test harness, instead of calling xcodebuild yourself. Use whenever you need to build-and-test an iPhone, iPad or Apple Watch app on a simulator, check whether its tests pass, or run a subset of them — submit a job, wait, read the result.
---

# Running iOS and watchOS tests through simq

simq is an always-on harness on this Mac: a broker holds a queue, workers (one per simulator `simq-1`, `simq-2`, …)
build with warm DerivedData and run the tests. Many sessions can submit at once; they are served in order, never
fight over a simulator, and an unchanged tree skips the build entirely.

A watchOS project's tests run on a watch pool (simulators `simq-watch-N`) by themselves: simq tells from the
project, or `platform = "watchOS"` in `.simq.toml`. If `simq status` lists no watchOS worker, the user can add one
with `/simq-setup --pool "watch:Apple Watch Series 11 (46mm):1"`.

**Do not run `xcodebuild test` / `build test` yourself, and do not boot or erase simulators for testing** when simq
is installed — submit to simq instead. Check with `simq doctor` (or `/simq-status`); if `simq` is not found, tell the
user it is installed from simq's install guide, in its documentation (this plugin's listing links to it); `/simq-setup`
says the same, and fall back to their usual way only if they say so. Do not install it yourself.

## Submit and wait

From the project directory (where the `.xcodeproj` / `.xcworkspace` or a `.simq.toml` is):

```bash
simq submit --wait
```

It prints progress to stderr (`queued (position 2)`, `running on host/1: building`, `… testing`) and the result to
stdout, and its exit code is the result:

| exit | meaning | what to do |
| --- | --- | --- |
| 0 | all tests passed | done |
| 1 | tests failed | read the `✗` lines: test id + assertion message; fix and resubmit |
| 2 | build failed | the error lines are printed; `simq log ID --build` for the full log |
| 3 | timeout (a test or the run hung) | `simq log ID`; look for the test that never finished |
| 4 | infrastructure error (simulator, xcodebuild crash) | retry once; if it repeats, `simq doctor` and tell the user |
| 5 | cancelled | someone ran `simq cancel` |
| 6 | still running: `--wait` handed back after `--max-wait` (default 540s) | `simq wait ID` (the id is on stdout) — the job kept going |

Run `simq submit --wait` in the **foreground** with a Bash timeout of 600000 ms. It never blocks longer than
`--max-wait` (default 540s, under that timeout): if the job is not done by then it prints `ID still running` and
exits 6, and `simq wait ID` picks it up again (same exit codes). Repeat while it exits 6. Do not run it in the
background, do not pass `--max-wait 0`, and do not poll in a loop of your own.

Hung runs end on their own: xcodebuild that prints nothing for `idle_timeout` (default 15 min, or the per-test
allowance + 5 min) is killed and the job finishes as a timeout (exit 3, "printed nothing for …"). `simq status ID`
shows "no output for …" while a run is quiet.

## Run less

Prefer the smallest run that answers your question; the queue is shared.

```bash
simq submit --wait --kind unit                          # unit test bundles only (no UI tests)
simq submit --wait --kind ui
simq submit --wait --only AppTests/ParserTests          # a class
simq submit --wait --only AppTests/ParserTests/testEmpty --only AppUITests/LoginTests
simq submit --wait --skip AppUITests/SlowTests
```

For a big suite (many UI tests), `--shards 2` (or `shards = 2` in `.simq.toml`) splits it by test class over two
workers and returns one merged result; it only pays off when at least two workers are free.

`--only` / `--skip` take xcodebuild test identifiers: `Target`, `Target/Class`, `Target/Class/testMethod`
(Swift Testing: `Target/Suite/test()`). They repeat and accept comma lists.

Other options: `--scheme S`, `--test-plan P`, `--device "iPhone 17"`, `--runtime 26.5`, `--timeout SEC` (whole
test run), `--test-timeout SEC` (per test), `--idle-timeout SEC` (no output → killed; 0 = off), `--priority N` (higher first; leave it alone unless the user asks),
`--label TEXT` (shown in `simq status`; e.g. your branch or task), `--json` (the whole job and result as JSON).

## Reading results

- The summary names each failed test with its message and any `attachment:` files XCTest recorded for it (a
  failing UI test gets a screenshot — look at it with the Read tool before guessing what the screen showed), the timings (`build skipped` when the tree was unchanged)
  and the `.xcresult` path. `--json` gives `result.failures[]`, `result.buildErrors[]`, `result.timings`,
  `result.artifacts` (logs, xcresult).
- `simq log ID` prints the test log (`--build` for the build log, `--follow` to stream it while it runs).
- `simq status` shows the workers and the queue; `simq status ID` one job's history.
- For details beyond the summary: `xcrun xcresulttool get test-results tests --path <xcresult>`.
- "note: the source changed after submitting" means you edited files while it was queued; the result is for the
  newer tree.

simq builds the working tree **in place** at submit time: commit or not, what is on disk is what gets tested. Avoid
editing the project while your job is building.

## Project settings: `.simq.toml`

Optional, at the project (or repository) root. Needed when the project is generated (XcodeGen, Tuist), lives in a
subdirectory, or needs extra build flags:

```toml
workdir = "ios"                          # where xcodebuild runs, relative to this file
project = "App.xcodeproj"                # or: workspace = "App.xcworkspace"
scheme = "App"
generate = "xcodegen"                    # run before building when the source changed
build_args = ["-skipPackagePluginValidation", "-skipMacroValidation"]
skip = ["AppUITests/SlowTests"]          # skipped unless --only is given
test_timeout = 600
idle_timeout = 900                       # kill xcodebuild after this long without output
```

`simq submit --dry-run` prints the resolved job without queueing it.

## Housekeeping

`simq cancel ID` (your own jobs only), `simq prune` (old results, unused DerivedData), `simq doctor [--fix]`.
