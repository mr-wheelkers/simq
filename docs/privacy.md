# Privacy policy

Effective 5 December 2026. This policy covers simq: the `simq` command, its broker and worker daemons, and the
simq plugin for Claude Code.

## In short

simq runs entirely on your Mac. It collects nothing about you, has no telemetry or analytics, and makes no network
connections of its own. Nothing it stores is sent to its author or to anyone else.

## What simq stores

simq keeps its state in its home, `~/Library/Application Support/simq` (or `$SIMQ_HOME` if you set it):

| what | where | kept |
| --- | --- | --- |
| Each job: the project path, repository URL and commit, scheme and test selection, and its result (pass/fail counts, failing tests and their messages, timings) | `queue/` | 7 days after it finishes (`pruneResultDays`) |
| Build and test logs, result bundles, and failure attachments such as UI screenshots | `artifacts/<job>/` | 7 days |
| A patch of your uncommitted changes, untracked files included, made at submit | `patches/` | 7 days |
| Build products (DerivedData) and recorded test durations, per project | `derived/` | 14 days after last use (`pruneDerivedDays`) |
| A checkout of each repository built in [snapshot mode](projects.md#snapshot-mode) | `checkouts/` | until you remove it |
| Daemon logs, pool settings (`config.json`) and the local socket | `logs/`, `config.json`, `broker.sock` | until you uninstall |

The broker removes expired files on its own every 6 hours, and `simq prune` does it on demand. By default macOS lets
only you read `~/Library/Application Support`; if you move simq's home with `SIMQ_HOME`, choose a folder only you can
read, as it holds copies of your source changes. `simq uninstall --purge` deletes all of it, and
`--delete-simulators` (or `--purge`) deletes the `simq-*` simulators.

simq also creates and runs iOS and watchOS simulators named `simq-*`. What your app and its tests store inside them
stays there, until the simulator is erased or deleted.

## Network

simq itself makes no network connections. The `simq` command talks to the broker over a Unix socket on your Mac,
which other machines cannot reach.

Some of the tools simq runs for you can use the network, as they would if you ran them yourself: `xcodebuild` may
resolve Swift packages that your project depends on, a project's `generate` command (such as `xcodegen`) does what
it is written to do, and your tests can reach whatever they reach.

Installing simq is a `git clone` from GitHub that you run yourself ([Install](install.md)); GitHub's own privacy
terms apply to that.

## The Claude Code plugin

The plugin adds a skill and two commands that run `simq` on your Mac. When Claude runs a test job, its output, such
as test names, failure messages and file paths, becomes part of your Claude Code conversation, and is handled under
the terms that apply to your use of Claude Code. The plugin sends nothing anywhere else, and holds no keys or
credentials.

## Changes and contact

Changes to this policy are made in [simq's repository](https://github.com/mr-wheelkers/simq), so its history shows
every version. Questions go to [GitHub issues](https://github.com/mr-wheelkers/simq/issues).
