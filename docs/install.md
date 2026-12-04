# Install

Needs Xcode (tested with 26.6) and at least one iOS simulator runtime.

As a Claude Code plugin:

1. `/plugin marketplace add mr-wheelkers/simq`
2. `/plugin install simq@simq`
3. `/simq-setup`. It checks the toolchain, says what it will install and asks before going ahead, then checks out
   simq's source at the release matching the plugin's version (into `~/Library/Caches/simq/src`), runs the install
   script below from there and reports what `simq doctor` says.

The plugin brings the `simq` skill, which tells the agent when and how to submit and how to read results,
`/simq-status`, and `/simq-setup` (install, update, `doctor`, `uninstall`).

## Installing without the plugin

From a checkout of this repository:

```bash
scripts/install.sh                 # or: scripts/install.sh --workers 3 --model "iPhone 17" --runtime 26.5
```

It builds a release binary (under `~/Library/Caches/simq/build`), copies it to
`~/Library/Application Support/simq/bin/simq`, links `~/.local/bin/simq`, writes
`~/Library/LaunchAgents/dev.simq.{broker,worker.N}.plist`, starts them, and runs `simq doctor`. If `~/.local/bin`
is not on your `PATH`, add it.

The defaults are 2 workers, an iPhone 17 and the newest iOS runtime. `--no-agents` installs the binary only.

## The first start

The first start takes a few minutes: the workers create `simq-golden`, boot it once (a new simulator's first boot
runs a data migration), and clone `simq-1…N` from it. simq never touches simulators that are not named `simq-*`.

## Checking the install

```bash
simq doctor          # Xcode, runtimes, simulators, daemons
simq doctor --fix
```

## Updating

Run `scripts/install.sh` (or `/simq-setup`) again. It rebuilds the binary and restarts the agents.

## Uninstall

```bash
simq uninstall                       # the launchd agents and the ~/.local/bin/simq link
simq uninstall --delete-simulators   # and the simq-* simulators
simq uninstall --purge               # and the simulators, and everything under simq's home
```
