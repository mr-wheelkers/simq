# Install

Needs Xcode (tested with 26.6) and at least one iOS simulator runtime.

Two steps: simq itself (the broker, the workers and the `simq` command), then, for Claude Code, the plugin.

## Installing simq

simq is built from source on your Mac. Check out its latest release and run the install script:

```bash
git clone --depth 1 --branch v1.0.7 https://github.com/mr-wheelkers/simq.git ~/Library/Caches/simq/src
~/Library/Caches/simq/src/scripts/install.sh      # or add: --workers 3 --model "iPhone 17" --runtime 26.5
```

The latest release is on the [releases page](https://github.com/mr-wheelkers/simq/releases); use its tag in place
of `v1.0.7`.

The script builds a release binary (under `~/Library/Caches/simq/build`), copies it to
`~/Library/Application Support/simq/bin/simq`, links `~/.local/bin/simq`, writes
`~/Library/LaunchAgents/dev.simq.{broker,worker.N}.plist`, starts them, and runs `simq doctor`. If `~/.local/bin`
is not on your `PATH`, add it.

The defaults are 2 workers, an iPhone 17 and the newest runtime that can run it. `--no-agents` installs the binary
only. Apple Watch and iPad pools are added with `--pool` ([Use](use.md#apple-watch-and-other-pools)).

## The Claude Code plugin

Add it from [Claude's plugin directory](https://claude.ai/customize/plugins/id/644a39da-add1-46a3-8b8a-2e466d9abefc%40anthropic-plugin-directory?via=directory), or in Claude Code:

1. `/plugin marketplace add mr-wheelkers/simq`
2. `/plugin install simq@simq`
3. `/simq-setup`, which checks the install with `simq doctor`.

The plugin brings the `simq` skill, which tells the agent when and how to submit and how to read results,
`/simq-status`, and `/simq-setup`: it checks simq (`doctor`), changes its workers and pools (`--workers`,
`--pool`, through the installed `simq install`) and uninstalls it. It never downloads or builds simq: when simq is
missing or older than the plugin, it points here.

## The first start

The first start takes a few minutes: the workers create `simq-golden`, boot it once (a new simulator's first boot
runs a data migration), and clone `simq-1…N` from it. simq never touches simulators that are not named `simq-*`.

## Checking the install

```bash
simq doctor          # Xcode, runtimes, simulators, daemons
simq doctor --fix
```

## Updating

Move the checkout to the new release and run the install script again. It rebuilds the binary, keeps your pool
settings and restarts the agents:

```bash
git -C ~/Library/Caches/simq/src fetch --depth 1 origin tag v1.0.7
git -C ~/Library/Caches/simq/src checkout v1.0.7
~/Library/Caches/simq/src/scripts/install.sh
```

with the new release's tag in place of `v1.0.7`. Update the plugin too: `/plugin marketplace update simq`.

## Uninstall

```bash
simq uninstall                       # the launchd agents and the ~/.local/bin/simq link
simq uninstall --delete-simulators   # and the simq-* simulators
simq uninstall --purge               # and the simulators, and everything under simq's home
```
