---
description: Install, update or check simq (binary + launchd agents for the broker and simulator workers)
argument-hint: "[--workers N] [--model \"iPhone 17\"] [--runtime 26.5] [--pool NAME:MODEL[:N]] | doctor | uninstall"
---

Set up simq on this Mac, or check it.

- `doctor` (or simq is already installed and the user only wants a check): run `simq doctor` and report.
  If it shows problems, offer `simq doctor --fix`.
- `uninstall`: confirm with the user, then run `simq uninstall` (add `--delete-simulators` only if they want the
  `simq-*` simulators gone too).
- Otherwise install (or update):
  1. Check the toolchain: `xcodebuild -version`, `swift --version`, `git --version`, `xcrun simctl list runtimes`.
     simq needs Xcode with at least one iOS (or, for watch pools, watchOS) simulator runtime.
  2. Read this plugin's version from `.claude-plugin/plugin.json` in the plugin's folder: simq is built from the
     release with the same version, tag `v<version>` of https://github.com/mr-wheelkers/simq.
  3. Tell the user exactly what will happen and **ask before going ahead**:
     - check out simq's source at that tag into `~/Library/Caches/simq/src` (a shallow `git` clone; an existing
       checkout there is moved to that tag);
     - build it there (release build, under `~/Library/Caches/simq/build`);
     - copy the binary to `~/Library/Application Support/simq/bin/simq` and link it as `~/.local/bin/simq`;
     - write launchd agents `dev.simq.broker` and `dev.simq.worker.1…N` to `~/Library/LaunchAgents` and start them
       (they keep running and restart after a crash or a reboot);
     - the workers create their own simulators `simq-golden`, `simq-1…N` (default 2 workers, newest runtime that
       can run the model, iPhone 17), and `simq-<pool>-golden`, `simq-<pool>-1…N` for each `--pool`. simq never
       touches simulators that are not named `simq-*`.
  4. On a yes, check out the source (replace `<version>` with the version from step 2):

     ```bash
     src="$HOME/Library/Caches/simq/src"
     if [ -d "$src/.git" ]; then
       git -C "$src" fetch --depth 1 origin tag "v<version>" && git -C "$src" -c advice.detachedHead=false checkout --quiet "v<version>"
     else
       git -c advice.detachedHead=false clone --quiet --depth 1 --branch "v<version>" https://github.com/mr-wheelkers/simq.git "$src"
     fi
     ```

     Then run the install script from that checkout, passing the user's arguments:

     ```bash
     bash "$HOME/Library/Caches/simq/src/scripts/install.sh" <arguments>
     ```

     Allow several minutes for the first build. It ends with `simq doctor`; report its result. If `~/.local/bin`
     is not on PATH, say how to add it.
  5. Suggest a first run from an iOS project: `simq submit --wait --kind unit`. For an Apple Watch app, a watch pool
     is needed first: `/simq-setup --pool "watch:Apple Watch Series 11 (46mm):1"`.
