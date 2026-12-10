import SwiftUI

@main
struct HelloApp: App {
    @State private var greeted = false

    var body: some Scene {
        WindowGroup("Hello") {
            VStack(spacing: 12) {
                Text(greeted ? "Hello, world!" : "Not yet").accessibilityIdentifier("greeting")
                Button("Greet") { greeted = true }.accessibilityIdentifier("greet")
            }
            .padding(40)
        }
    }
}
