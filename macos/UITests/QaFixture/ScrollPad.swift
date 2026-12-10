import AppKit
import SwiftUI

// The next page arrives a moment later, as one read from an API does.
final class Feed: ObservableObject {
    @Published var count = 60
    private var loading = false

    func loadMore() {
        guard !loading, count < 180 else { return }
        loading = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            self.count += 60
            self.loading = false
        }
    }
}

struct Pages: View {
    @ObservedObject var feed: Feed

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(1...feed.count, id: \.self) { row in
                    Text("Page row \(row)")
                        .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
                        .onAppear { if row == feed.count { feed.loadMore() } }
                }
            }
        }
    }
}

struct ScrollFixture: View {
    let feed = Feed()

    var body: some View {
        HStack(spacing: 0) {
            Pages(feed: feed).frame(width: 300)
            List(1...200, id: \.self) { row in Text("List row \(row)") }.frame(width: 300)
        }
        .frame(width: 600, height: 400)
    }
}

// A window with a ScrollView whose LazyVStack loads another page of rows when its last row appears
// (60 at a time, up to 180, as a list of older runs does) and a List of 200 rows.
final class ScrollPad {
    let window: NSWindow

    init() {
        window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        window.title = "qa-scroll-fixture"
        window.contentView = NSHostingView(rootView: ScrollFixture())
    }

    static func start() -> ScrollPad {
        let pad = ScrollPad()
        NSApp.setActivationPolicy(.regular)
        pad.window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        return pad
    }
}
