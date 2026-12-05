---
description: Check simq, change its workers and simulator pools, or uninstall it; points to the install guide when simq is missing
argument-hint: "[doctor] | [--workers N] [--model \"iPhone 17\"] [--runtime 26.5] [--pool NAME:MODEL[:N]] | uninstall"
---

Look after simq on this Mac. This command never downloads or builds simq: installing and updating it are the user's
own steps, from the install guide.

1. Check whether simq is installed: `simq version`.
   - Not found: tell the user that simq itself is installed from its source, once, and point them to the install
     guide, https://mr-wheelkers.github.io/simq/docs/install/ (it needs Xcode with an iOS simulator runtime, and
     takes a few minutes). Do not run the install yourself. Stop here; once they have installed it, run this
     command again.
   - Found: compare its version with this plugin's version (`.claude-plugin/plugin.json` in the plugin's folder).
     If simq is older, say so and point to the "Updating" section of the install guide; carry on with what was
     asked.
2. Then, by argument:
   - none or `doctor`: run `simq doctor` and report. If it shows problems, offer `simq doctor --fix`.
   - `uninstall`: confirm with the user, then run `simq uninstall` (add `--delete-simulators` only if they want the
     `simq-*` simulators gone too).
   - pool or worker options (`--workers`, `--model`, `--runtime`, `--pool NAME:MODEL[:N]`, `--pool NAME:0` to
     remove one): tell the user what will change, then, on a yes, run the installed binary:
     `simq install <arguments>`. It rewrites the pool settings, restarts the broker and worker agents (a running
     test job is re-queued), and ends with `simq doctor`; report its result. New simulators are created by their
     workers, which can take a few minutes the first time. simq never touches simulators not named `simq-*`.
3. Suggest a first run from an iOS project: `simq submit --wait --kind unit`. For an Apple Watch app, a watch pool
   is needed first: `/simq-setup --pool "watch:Apple Watch Series 11 (46mm):1"`.
