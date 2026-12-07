# Benchmarks

Measured on an Apple Silicon MacBook Air, Xcode 26.6, iOS 26.5, iPhone 17 simulator, wall-clock seconds.

| step | small app (plain `.xcodeproj`, 5 tests) | large app (XcodeGen + SwiftPM, 417 tests, 41 UI) |
| --- | --- | --- |
| `build-for-testing`, empty DerivedData | 9 s | 307 s |
| `build-for-testing`, warm, nothing changed | 2 s | 42 s — simq skips this entirely |
| `build-for-testing`, warm, one file touched | – | 65 s |
| `test-without-building`, unit bundle only | 13 s | 40 s |
| `test-without-building`, everything | 76 s | 869 s |

A cold `xcodebuild build test` in a fresh checkout pays the first row every time. Through simq an unchanged tree
goes straight to testing, and a small change rebuilds incrementally.
