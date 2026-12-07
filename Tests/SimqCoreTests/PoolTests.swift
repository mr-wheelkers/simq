import XCTest
@testable import SimqCore

/// Extra pools (Apple Watch beside iPhone), platform matching, and runtime choice.
final class PoolTests: XCTestCase {
    func watchConfig() -> PoolConfig {
        var c = PoolConfig()
        c.workers = 2
        c.pools = [ExtraPool(name: "watch", model: "Apple Watch Series 11 (46mm)", workers: 2)]
        return c
    }

    func testSlotsNumberExtraPoolsAfterTheMainPool() {
        let c = watchConfig()
        XCTAssertEqual(c.totalWorkers, 4)
        XCTAssertEqual(c.slot(1).simulatorName, "simq-1")
        XCTAssertEqual(c.slot(2).goldenName, "simq-golden")
        XCTAssertEqual(c.slot(3).simulatorName, "simq-watch-1")
        XCTAssertEqual(c.slot(4).simulatorName, "simq-watch-2")
        XCTAssertEqual(c.slot(4).goldenName, "simq-watch-golden")
        XCTAssertEqual(c.slot(4).model, "Apple Watch Series 11 (46mm)")
        XCTAssertNil(c.slot(1).pool)
    }

    func testOldConfigWithoutPoolsStillDecodes() throws {
        let c = try JSON.decoder.decode(PoolConfig.self, from: Data(#"{"workers": 3, "model": "iPhone 17"}"#.utf8))
        XCTAssertEqual(c.pools, [])
        XCTAssertEqual(c.totalWorkers, 3)
    }

    func testPlatformMatching() {
        let phone = WorkerCapabilities(xcodeBuild: "X", runtime: "26.5", model: "iPhone 17", host: "h", platform: "iOS")
        let legacy = WorkerCapabilities(xcodeBuild: "X", runtime: "26.5", model: "iPhone 17", host: "h")
        let watch = WorkerCapabilities(xcodeBuild: "X", runtime: "26.5", model: "Apple Watch Series 11 (46mm)", host: "h", platform: "watchOS")
        XCTAssertTrue(phone.accepts(DeviceSpec()))
        XCTAssertTrue(legacy.accepts(DeviceSpec()))
        XCTAssertFalse(watch.accepts(DeviceSpec()), "a job with no platform is an iOS job")
        XCTAssertTrue(watch.accepts(DeviceSpec(platform: "watchOS")))
        XCTAssertFalse(phone.accepts(DeviceSpec(platform: "watchOS")))
        XCTAssertFalse(legacy.accepts(DeviceSpec(platform: "watchOS")))
    }

    func testRuntimeSupportsDeviceType() {
        let general = SimRuntime(identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-2", version: "27.2", name: "iOS 27.2",
                                 platform: "iOS", supportedDeviceTypes: ["iPhone-17", "iPhone-19-4"])
        let single = SimRuntime(identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4", version: "27.2", name: "iOS 27.2",
                                platform: "iOS", supportedDeviceTypes: ["iPhone-19-4"])
        XCTAssertTrue(general.supports(deviceType: "iPhone-17"))
        XCTAssertFalse(single.supports(deviceType: "iPhone-17"))
        let watch = SimRuntime(identifier: "com.apple.CoreSimulator.SimRuntime.watchOS-26-5", version: "26.5", name: "watchOS 26.5")
        XCTAssertEqual(watch.platform, "watchOS")
        XCTAssertEqual(watch.destinationPlatform, "watchOS Simulator")
        XCTAssertTrue(watch.supports(deviceType: "anything"), "no list from simctl: assume it can")
    }

    func testPlatformInference() throws {
        let dir = tempDir("simq-platform")
        let proj = dir.appendingPathComponent("Watch.xcodeproj")
        try FileManager.default.createDirectory(at: proj, withIntermediateDirectories: true)
        try "\t\t\t\tSDKROOT = watchos;\n\t\t\t\tSDKROOT = watchos;\n".write(to: proj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        var cfg = try ProjectConfig.load(from: dir.path)
        XCTAssertEqual(cfg.inferredPlatform(), "watchOS")
        XCTAssertEqual(cfg.inferredPlatform(device: "iPhone 17"), "iOS", "an explicit device wins over the project")
        cfg.platform = "iOS"
        XCTAssertEqual(cfg.inferredPlatform(device: "Apple Watch SE 3 (40mm)"), "iOS", "platform wins over everything")

        try "SDKROOT = iphoneos;\nSDKROOT = watchos;\n".write(to: proj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
        XCTAssertNil(try ProjectConfig.load(from: dir.path).inferredPlatform(), "a mixed project stays iOS")
        XCTAssertEqual(ProjectConfig().inferredPlatform(device: "Apple Watch Ultra 3 (49mm)"), "watchOS")
    }

    func testPlatformKeyInToml() throws {
        let dir = tempDir("simq-platform-toml")
        try "scheme = \"W\"\nplatform = \"watchos\"\n".write(to: dir.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        XCTAssertEqual(try ProjectConfig.load(from: dir.path).platform, "watchOS")
        try "scheme = \"W\"\nplatform = \"tvos\"\n".write(to: dir.appendingPathComponent(".simq.toml"), atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try ProjectConfig.load(from: dir.path))
    }

    func testFakeSimulatorsFollowThePools() throws {
        let sims = FakeSimulators(config: watchConfig())
        XCTAssertEqual(try sims.describe(index: 1).platform, "iOS")
        XCTAssertEqual(try sims.describe(index: 3).platform, "watchOS")
        XCTAssertEqual(sims.simulatorName(index: 3), "simq-watch-1")
    }
}

private extension ProjectConfig {
    init() { self.init(configFile: nil, baseDir: "/", workdir: "/") }
}
