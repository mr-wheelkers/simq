# simq plugin for Claude Code

simq is a queue for iPhone, iPad and Apple Watch simulator tests on a Mac: any session submits a test run, an
always-on harness with warm DerivedData and a pool of simulators runs it and hands back the result.

simq itself is installed from source first, following the
[install guide](https://mr-wheelkers.github.io/simq/docs/install/). Then install this plugin in Claude Code and run
`/simq-setup`:

```
/plugin install simq --marketplace mr-wheelkers/simq
```

This folder is the Claude Code plugin:

- the `simq` skill, which tells Claude to submit iOS and watchOS tests to simq instead of running `xcodebuild test`
  itself, and how to read the result;
- `/simq-setup`, which checks simq (`doctor`), changes its workers and Apple Watch or iPad pools, or uninstalls it;
  it never downloads or builds simq, and points to the install guide when simq is missing or out of date;
- `/simq-status`, which shows the queue, the workers and recent results.

simq itself (the Swift source, the install script and the tests) is in the rest of
[the repository](https://github.com/mr-wheelkers/simq). Documentation:
[mr-wheelkers.github.io/simq](https://mr-wheelkers.github.io/simq/docs/).

## Privacy

simq runs entirely on your Mac and collects nothing; the plugin sends nothing anywhere. See the
[privacy policy](https://mr-wheelkers.github.io/simq/docs/privacy/).

## License

simq was created by Sviatoslav Kolesnyk and is licensed under the Apache License 2.0 ([LICENSE](LICENSE)). Copies
and derived works must keep the notice in [NOTICE.md](NOTICE.md) and mark what they changed.
