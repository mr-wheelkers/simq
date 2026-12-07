import XCTest
@testable import SimqCore

final class ParsingTests: XCTestCase {
    func testMiniTOML() throws {
        let v = try MiniTOML.parse("""
        # comment
        scheme = "App"   # trailing
        workdir = 'ios'
        timeout = 900
        generate = "xcodegen --spec 'a#b.yml'"
        build_args = ["-skipPackagePluginValidation", "-skipMacroValidation"]
        skip = []
        [extra]
        flag = true
        """)
        XCTAssertEqual(v["scheme"], .string("App"))
        XCTAssertEqual(v["workdir"], .string("ios"))
        XCTAssertEqual(v["timeout"], .int(900))
        XCTAssertEqual(v["generate"], .string("xcodegen --spec 'a#b.yml'"))
        XCTAssertEqual(v["build_args"], .array(["-skipPackagePluginValidation", "-skipMacroValidation"]))
        XCTAssertEqual(v["skip"], .array([]))
        XCTAssertEqual(v["extra.flag"], .bool(true))
        XCTAssertThrowsError(try MiniTOML.parse("nope"))
    }

    func testProjectConfigFromToml() throws {
        let root = tempDir("cfg")
        let ios = root.appendingPathComponent("ios")
        try FileManager.default.createDirectory(at: ios, withIntermediateDirectories: true)
        try "workdir = \"ios\"\nscheme = \"App\"\ngenerate = \"xcodegen\"\nskip = [\"AppUITests/Slow\"]\n"
            .write(to: root.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        let cfg = try ProjectConfig.load(from: ios.path)
        XCTAssertEqual(cfg.workdir, ios.standardizedFileURL.path)
        let spec = try cfg.buildSpec()
        XCTAssertEqual(spec.scheme, "App")
        XCTAssertEqual(spec.generate, "xcodegen")
        XCTAssertEqual(cfg.skip, ["AppUITests/Slow"])
    }

    func testProjectConfigAutodetect() throws {
        let root = tempDir("auto")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Thing.xcodeproj"), withIntermediateDirectories: true)
        let cfg = try ProjectConfig.load(from: root.path)
        XCTAssertNil(cfg.configFile)
        XCTAssertEqual(cfg.project, "Thing.xcodeproj")
        XCTAssertEqual(cfg.scheme, "Thing")
    }

    func testGeneratedProjectIsNotAutodetected() throws {
        let root = tempDir("gen")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
        try "generate = \"xcodegen\"\nscheme = \"App\"\n".write(to: root.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        XCTAssertNil(try ProjectConfig.load(from: root.path).project, "same config, same build key, whether or not the project was generated yet")
    }

    func testUnknownTomlKeyIsAnError() throws {
        let root = tempDir("bad")
        try "scheem = \"A\"\n".write(to: root.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProjectConfig.load(from: root.path))
    }

    func testXCTestRunFilters() throws {
        let shims = Bundle.module.url(forResource: "Shims", withExtension: nil)!
        let dd = tempDir("dd")
        let state = tempDir("state")
        setenv("FAKE_STATE", state.path, 1)
        XCTAssertEqual(shell(shims.appendingPathComponent("xcodebuild").path, ["build-for-testing", "-derivedDataPath", dd.path]).status, 0)
        let info = try XCTestRunInfo.read(dd.appendingPathComponent("Build/Products/Fake_iphonesimulator26.5-arm64.xctestrun"))
        XCTAssertEqual(info.targets, [.init(name: "FakeTests", isUI: false), .init(name: "FakeUITests", isUI: true)])
        XCTAssertEqual(info.filterArgs(kind: .unit, only: [], skip: []), ["-only-testing:FakeTests"])
        XCTAssertEqual(info.filterArgs(kind: .ui, only: [], skip: ["FakeUITests/Slow"]), ["-only-testing:FakeUITests", "-skip-testing:FakeUITests/Slow"])
        XCTAssertEqual(info.filterArgs(kind: .unit, only: ["FakeTests/A"], skip: []), ["-only-testing:FakeTests/A"])
        XCTAssertEqual(info.filterArgs(kind: .all, only: [], skip: []), [])
    }

    func testXCResultSummary() throws {
        let json = """
        {"result":"Failed","passedTests":3,"failedTests":1,"skippedTests":1,"totalTestCount":5,
         "testFailures":[{"testName":"testBad()","targetName":"T","testIdentifierString":"Suite/testBad()","failureText":"boom"}]}
        """
        let s = try XCResultSummary.parse(Data(json.utf8))
        XCTAssertEqual(s.failed, 1)
        XCTAssertEqual(s.total, 5)
        XCTAssertEqual(s.failures, [TestFailure(test: "T/Suite/testBad()", target: "T", message: "boom")])
    }

    func testShardPlannerBalancesByDuration() {
        let tests = ["T/A/a()", "T/A/b()", "T/B/a()", "T/C/a()", "T/D/a()", "UI/Login/a()", "UI/Login/b()"]
        // History: Login is slow, A medium; B, C, D unknown → test count × median per-test time.
        let groups = ShardPlanner.plan(tests: tests, shards: 2, durations: ["UI/Login": 100, "T/A": 20])
        XCTAssertEqual(groups.count, 2)
        XCTAssertTrue(groups.contains(["UI/Login"]), "the slow class gets a shard of its own: \(groups)")
        XCTAssertEqual(Set(groups.flatMap { $0 }), ["T/A", "T/B", "T/C", "T/D", "UI/Login"])
        XCTAssertEqual(ShardPlanner.plan(tests: tests, shards: 10, durations: [:]).count, 5, "never more shards than classes")
        XCTAssertEqual(ShardPlanner.plan(tests: ["T/A/a()"], shards: 3, durations: [:]), [["T/A"]])
        XCTAssertEqual(ShardPlanner.classOf("Pkg/Suite/Nested/test()"), "Pkg/Suite")
    }

    func testEnumerationAndDurationsParsing() throws {
        let e = #"{"errors":[],"values":[{"enabledTests":[{"identifier":"T/A/a()"},{"identifier":"T/B/b()"}],"disabledTests":[]}]}"#
        XCTAssertEqual(try TestEnumeration.parse(Data(e.utf8)), ["T/A/a()", "T/B/b()"])
        // XCTest: suite name = class. Swift Testing: the suite shows its display name; the identifier has the type.
        let t = #"{"testNodes":[{"nodeType":"Test Plan","children":[{"nodeType":"UI test bundle","name":"AppUITests","children":[{"nodeType":"Test Suite","name":"LoginTests","children":[{"nodeType":"Test Case","nodeIdentifier":"LoginTests/testA()","durationInSeconds":3.5},{"nodeType":"Test Case","nodeIdentifier":"LoginTests/testB()","durationInSeconds":1.5}]}]},{"nodeType":"Unit test bundle","name":"FeatureTests","children":[{"nodeType":"Test Suite","name":"Brief cards: evening preview","children":[{"nodeType":"Test Suite","name":"EveningPreviewTests","children":[{"nodeType":"Test Case","nodeIdentifier":"EveningPreviewTests/moves()","durationInSeconds":2}]}]}]}]}]}"#
        XCTAssertEqual(try ShardPlanner.classDurations(fromTestResults: Data(t.utf8)),
                       ["AppUITests/LoginTests": 5, "FeatureTests/EveningPreviewTests": 2])
    }

    func testAttachmentManifest() throws {
        let json = #"[{"testIdentifier":"LoginTests/testLogin()","attachments":[{"exportedFileName":"a.png"},{"exportedFileName":"b.png"}]},{"testIdentifier":"Other/testX()","attachments":[]}]"#
        let files = try AttachmentManifest.parse(Data(json.utf8), directory: URL(fileURLWithPath: "/art"))
        let out = AttachmentManifest.attach(files, to: [TestFailure(test: "AppUITests/LoginTests/testLogin()", target: "AppUITests", message: "m"),
                                                         TestFailure(test: "AppTests/Unrelated/testY()", target: "AppTests", message: "m")])
        XCTAssertEqual(out[0].attachments, ["/art/a.png", "/art/b.png"])
        XCTAssertNil(out[1].attachments)
    }

    func testBuildErrors() {
        let log = "CompileSwift\n/a/B.swift:3:1: error: cannot find 'x' in scope\nwarning: meh\n/a/B.swift:3:1: error: cannot find 'x' in scope\nxcodebuild: error: Scheme Foo is not currently configured\n"
        XCTAssertEqual(buildErrors(fromLog: log), ["/a/B.swift:3:1: error: cannot find 'x' in scope", "xcodebuild: error: Scheme Foo is not currently configured"])
    }

    func testFingerprintGit() throws {
        let repo = tempDir("git")
        let git = { (args: [String]) in XCTAssertEqual(shell("/usr/bin/git", ["-C", repo.path] + args).status, 0) }
        git(["init", "-q"])
        git(["config", "user.email", "t@t"]); git(["config", "user.name", "t"])
        let app = repo.appendingPathComponent("ios")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        try "a".write(to: app.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "x".write(to: repo.appendingPathComponent("README"), atomically: true, encoding: .utf8)
        git(["add", "."]); git(["commit", "-qm", "one"])
        let clean = Fingerprint.compute(dir: app.path)
        XCTAssertFalse(clean.dirty)
        XCTAssertNotNil(clean.sha)
        XCTAssertEqual(Fingerprint.compute(dir: app.path).fingerprint, clean.fingerprint)
        // Changes outside the scope do not count.
        try "y".write(to: repo.appendingPathComponent("README"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Fingerprint.compute(dir: app.path).fingerprint, clean.fingerprint)
        try "b".write(to: app.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        let edited = Fingerprint.compute(dir: app.path)
        XCTAssertTrue(edited.dirty)
        XCTAssertNotEqual(edited.fingerprint, clean.fingerprint)
        try "new".write(to: app.appendingPathComponent("B.swift"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(Fingerprint.compute(dir: app.path).fingerprint, edited.fingerprint)
    }

    func testFullPatchDoesNotWriteToTheRepository() throws {
        let repo = tempDir("ro")
        let git = { (args: [String]) in shell("/usr/bin/git", ["-C", repo.path] + args) }
        _ = git(["init", "-q"]); _ = git(["config", "user.email", "t@t"]); _ = git(["config", "user.name", "t"])
        try "a".write(to: repo.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        _ = git(["add", "."]); _ = git(["commit", "-qm", "one"])
        try "b".write(to: repo.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        try "untracked \(UUID())".write(to: repo.appendingPathComponent("New.swift"), atomically: true, encoding: .utf8)
        let before = git(["count-objects", "-v"]).output
        let index = try Data(contentsOf: repo.appendingPathComponent(".git/index"))
        let patch = String(decoding: Fingerprint.fullPatch(root: repo.path) ?? Data(), as: UTF8.self)
        XCTAssertTrue(patch.contains("New.swift") && patch.contains("A.swift"), patch)
        _ = Fingerprint.compute(dir: repo.path)
        XCTAssertEqual(git(["count-objects", "-v"]).output, before, "no new objects in the user's repository")
        XCTAssertEqual(try Data(contentsOf: repo.appendingPathComponent(".git/index")), index, "index untouched")
    }

    func testFingerprintWalk() throws {
        let dir = tempDir("walk")
        try "a".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        let one = Fingerprint.compute(dir: dir.path)
        XCTAssertNil(one.sha)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("build"), withIntermediateDirectories: true)
        try "out".write(to: dir.appendingPathComponent("build/x.o"), atomically: true, encoding: .utf8)
        XCTAssertEqual(Fingerprint.compute(dir: dir.path).fingerprint, one.fingerprint, "build output is ignored")
        try "abc".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
        XCTAssertNotEqual(Fingerprint.compute(dir: dir.path).fingerprint, one.fingerprint)
    }

    func testCommandRunnerTimeoutKillsGroup() {
        let r = CommandRunner().run("/bin/sh", ["-c", "sleep 30 & sleep 30; echo never"], capture: true, timeout: 1)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(r.duration, 8)
        XCTAssertFalse(r.output.contains("never"))
    }

    func testCommandRunnerIdleTimeoutKillsASilentCommand() {
        let r = CommandRunner().run("/bin/sh", ["-c", "echo started; sleep 30 & sleep 30; echo never"], capture: true,
                                    timeout: 60, idleTimeout: 1)
        XCTAssertTrue(r.idleTimedOut)
        XCTAssertTrue(r.timedOut)
        XCTAssertLessThan(r.duration, 8)
        XCTAssertFalse(r.output.contains("never"))
    }

    func testCommandRunnerIdleTimeoutSparesAChattyCommand() {
        let runner = CommandRunner()
        XCTAssertNil(runner.lastOutputAt)
        let r = runner.run("/bin/sh", ["-c", "i=0; while [ $i -lt 15 ]; do echo tick; sleep 0.2; i=$((i+1)); done"],
                           idleTimeout: 1)
        XCTAssertFalse(r.idleTimedOut)
        XCTAssertEqual(r.status, 0)
        XCTAssertNil(runner.lastOutputAt, "cleared when nothing runs")
    }

    func testCommandRunnerExitStatusAndCancel() {
        XCTAssertEqual(CommandRunner().run("/bin/sh", ["-c", "exit 3"]).status, 3)
        let runner = CommandRunner()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { runner.cancel() }
        let r = runner.run("/bin/sleep", ["30"])
        XCTAssertTrue(r.cancelled)
        XCTAssertLessThan(r.duration, 8)
    }

    func testSimctlRefusesForeignSimulators() {
        let s = Simctl(xcrun: "/usr/bin/false")
        let foreign = SimDevice(name: "iPhone 17", udid: "X", state: "Shutdown", runtime: "r")
        XCTAssertThrowsError(try s.erase(foreign))
        XCTAssertThrowsError(try s.delete(foreign))
        XCTAssertThrowsError(try s.boot(foreign))
        XCTAssertThrowsError(try s.create(name: "Mine", deviceType: "t", runtime: "r"))
    }
}
