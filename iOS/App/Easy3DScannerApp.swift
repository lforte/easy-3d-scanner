import SwiftUI

@main
struct Easy3DScannerApp: App {
    @State private var library = ScanLibrary()
    @State private var macLink = MacLinkClient()

    var body: some Scene {
        WindowGroup {
            HomeView()
                .environment(library)
                .environment(macLink)
                .onAppear { macLink.startBrowsing() }
        }
    }
}
