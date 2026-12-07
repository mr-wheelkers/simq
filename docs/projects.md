# Projects: `.simq.toml`

Optional; looked up from the submit directory to the git root. Without it simq uses the single
`.xcworkspace`/`.xcodeproj` in the directory and a scheme of the same name.

```toml
workdir = "ios"                    # where xcodebuild runs, relative to this file
project = "App.xcodeproj"          # or: workspace = "App.xcworkspace"
scheme = "App"
test_plan = "Fast"
configuration = "Debug"
generate = "xcodegen"              # run before a build (only when one is needed)
build_args = ["-skipPackagePluginValidation", "-skipMacroValidation"]
skip = ["AppUITests/SlowTests"]    # default skips, dropped when --only is given
fingerprint = ["ios"]              # what counts as "the source changed" (default: workdir)
device = "iPhone 17"
runtime = "26.5"
platform = "watchOS"               # iOS or watchOS; usually inferred, see below
timeout = 1800                     # test run wall clock, seconds
build_timeout = 1800
test_timeout = 600                 # per test (XCTest rounds up to minutes)
idle_timeout = 900                 # kill xcodebuild after this long without output (0 = off)
shards = 2                         # split each run over up to 2 workers by test class
snapshot = true                    # build in a shared checkout; see below
```

## Platform

A job runs on iOS simulators unless it is a watchOS job. simq takes the platform from `platform`, else from
`device` (an `Apple Watch …` model is watchOS), else from the project file: a project whose targets all build for
watchOS (`SDKROOT = watchos`) is a watchOS project. So a watch-only app needs no setting; a project with both iOS and
watchOS targets sets `platform` or `device` for its watch scheme. `simq submit --platform watchOS` overrides it for
one run. A watchOS job needs a [watch pool](use.md#apple-watch-and-other-pools).

## Generated projects

Generated projects (`generate`) should be git-ignored, or regenerating them changes the fingerprint and every run
builds again.

## Snapshot mode

DerivedData is kept per project path, so every new worktree of a repository would build cold. With
`snapshot = true` (or `submit --snapshot`; `--in-place` turns it off for one run), a job carries the commit plus a
patch of the dirty tree, untracked files included. The patch is built in a temporary index and object directory, so
the submitter's repository is never written to. The worker applies it in one simq-owned checkout per repository
(`git clone --shared`), shared by all worktrees. Snapshot mode needs a git checkout.
