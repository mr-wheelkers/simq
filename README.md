# simq

[![CI](https://github.com/mr-wheelkers/simq/actions/workflows/ci.yml/badge.svg)](https://github.com/mr-wheelkers/simq/actions/workflows/ci.yml)

**A queue for iOS simulator tests. Any number of sessions submit a test run; an always-on harness runs them one per
simulator, with warm DerivedData, and hands back the result.**

Several coding agents, scripts or people testing one iOS app on one Mac get in each other's way. Each runs a cold
`xcodebuild build test`, they fight over the same simulator, and a test that hangs blocks the session for good.

simq is a small broker and a pool of simulator workers that run those test runs instead. A session submits from the
project's folder and waits; the broker queues the run, a worker builds it only when the source changed, runs the
tests on its own simulator under timeouts, and returns pass/fail counts and the failing tests with their messages.

```bash
simq submit --wait            # from an iOS project: build if needed, test, print the result, exit 0/1/2/…
```

**Documentation: [mr-wheelkers.github.io/simq](https://mr-wheelkers.github.io/simq/docs/)** (the same pages are
in [docs/](docs/)).

## What it does

### Runs the tests, not the build again

- **Warm DerivedData per project.** A worker skips `build-for-testing` entirely when the source fingerprint (git
  tree, dirty diff and untracked files), the Xcode build and the settings are unchanged since the last build. On a
  large app that turns 42 s of an unchanged warm build, or 307 s of a cold one, into nothing
  ([Benchmarks](docs/benchmarks.md)).
- **One build at a time per project.** Two workers on one project build once; builds of different projects take
  turns too.
- **Worktrees share a build.** In snapshot mode a job carries the commit plus a patch of the dirty tree, and every
  worktree of a repository builds in one simq-owned checkout instead of cold.

### Shares the simulators

- **One job per simulator**, from a pool of `simq-1…N` cloned from a warm `simq-golden`, so sessions are served in
  order and never fight over a device.
- **Sharding.** `--shards N` deals the test classes over N workers, slowest first, using durations from earlier
  runs, and merges the results into one.
- **iPhone, iPad and Apple Watch.** Extra pools run other devices beside the main one; a watchOS project's
  tests go to a watch pool on their own.
- **Only `simq-*` simulators** are ever booted, erased, cloned or deleted.

### Survives hangs and crashes

- **Timeouts** for the build, the run and each test; a kill takes the whole xcodebuild process group.
- **Self-healing.** A run without results is retried once after rebooting the simulator; a simulator that will not
  boot is rebooted, erased, then re-cloned. A worker that stops heart-beating has its job re-queued (3 attempts at
  most), and launchd restarts crashed daemons.
- **Results that read the same way every time**: pass/fail counts, failing tests with messages, timings and
  artifact paths, as text or JSON, and an exit code per outcome.

Works with Claude Code as a plugin (a skill that steers the agent to simq, `/simq-setup`, `/simq-status`), and from
any shell. Runs on macOS with Xcode.

## Quick start

Needs Xcode (tested with 26.6) and at least one iOS simulator runtime. Install simq from its latest release:

```bash
git clone --depth 1 --branch v1.0.7 https://github.com/mr-wheelkers/simq.git ~/Library/Caches/simq/src
~/Library/Caches/simq/src/scripts/install.sh
```

Then add the plugin: from [Claude's plugin directory](https://claude.ai/customize/plugins/id/644a39da-add1-46a3-8b8a-2e466d9abefc%40anthropic-plugin-directory?via=directory), or in Claude Code:

1. `/plugin marketplace add mr-wheelkers/simq`
2. `/plugin install simq@simq`
3. `/simq-setup`, which checks the install; with `--pool` it adds Apple Watch or iPad simulators.

Options, updating and uninstalling are in [Install](docs/install.md).

Ask the agent in plain words; the skill steers it to simq:

- "Run the unit tests and tell me what failed." The agent runs `simq submit --wait --kind unit` and reads the `✗`
  lines: the test id and its assertion message.
- "Check the login UI test still passes." The agent submits only that test with `--only`.
- "Run everything, it's a big suite." The agent submits with `--shards 2`, and two simulators split the classes.

## Documentation

All of it is on [mr-wheelkers.github.io/simq](https://mr-wheelkers.github.io/simq/docs/), and in [docs/](docs/):

- [Install](docs/install.md): the plugin, the install script, what it sets up, updating, uninstalling.
- [Use](docs/use.md): the CLI, exit codes, the pool's `config.json`, Apple Watch and other pools, where simq keeps
  its files.
- [Projects](docs/projects.md): `.simq.toml`, the platform, generated projects, snapshot mode.
- [How it works](docs/how-it-works.md): broker and workers, the build fingerprint, self-healing, sharding, design
  notes.
- [Benchmarks](docs/benchmarks.md): build and test times with and without simq.
- [Privacy policy](docs/privacy.md): what simq stores and for how long; it collects nothing and makes no network
  connections of its own.
- [Develop](docs/develop.md): building, the fake `xcodebuild`, end-to-end tests.

## Status

simq runs its author's own iOS work on one Mac, driven by several agent sessions at once, and grows with that use.
Multi-machine is not built, but the seams are: jobs carry repo, commit and a patch of the dirty tree, workers
advertise what they can run, and results are self-contained, versioned JSON.

Report problems and ideas in [GitHub issues](https://github.com/mr-wheelkers/simq/issues).

## License

simq was created by Sviatoslav Kolesnyk and is licensed under the [Apache License 2.0](LICENSE): free to use, change
and share. Copies and derived works must keep the [NOTICE](NOTICE) file and mark what they changed. The licence
covers the code, not the name: a fork should use a name of its own rather than "simq".
