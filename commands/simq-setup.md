---
description: Install, update or check simq (binary + launchd agents for the broker and simulator workers)
argument-hint: "[--workers N] [--model \"iPhone 17\"] [--runtime 26.5] | doctor | uninstall"
---

Set up simq on this Mac, or check it.

- `doctor` (or simq is already installed and the user only wants a check): run `simq doctor` and report.
  If it shows problems, offer `simq doctor --fix`.
- `uninstall`: confirm with the user, then run `simq uninstall` (add `--delete-simulators` only if they want the
  `simq-*` simulators gone too).
- Otherwise install (or update):
  1. Check the toolchain: `xcodebuild -version`, `swift --version`, `xcrun simctl list runtimes`. simq needs Xcode
     with at least one iOS simulator runtime.
  2. Tell the user exactly what will happen and **ask before going ahead**:
     - build simq from `${CLAUDE_PLUGIN_ROOT}` (release build, under `~/Library/Caches/simq/build`);
     - copy the binary to `~/Library/Application Support/simq/bin/simq` and link it as `~/.local/bin/simq`;
     - write launchd agents `dev.simq.broker` and `dev.simq.worker.1…N` to `~/Library/LaunchAgents` and start them
       (they keep running and restart after a crash or a reboot);
     - the workers create their own simulators `simq-golden`, `simq-1…N` (default 2 workers, newest iOS runtime,
       iPhone 17). simq never touches simulators that are not named `simq-*`.
  3. On a yes: `bash "${CLAUDE_PLUGIN_ROOT}/scripts/install.sh" $ARGUMENTS` (allow several minutes for the first
     build). It ends with `simq doctor`; report its result. If `~/.local/bin` is not on PATH, say how to add it.
  4. Suggest a first run from an iOS project: `simq submit --wait --kind unit`.
