import SwiftUI

@main
struct FaultApp: App {
    var body: some Scene {
        WindowGroup { Text("FaultApp").accessibilityIdentifier("title") }
    }
}

/// Something for the unit tests to call.
enum Arithmetic {
    static func add(_ a: Int, _ b: Int) -> Int { a + b }
}
