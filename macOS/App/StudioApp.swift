import SwiftUI

/// Easy 3D Scanner Studio: o "módulo Mac" que faz a reconstrução pesada.
@main
struct StudioApp: App {
    @State private var server = StudioServer()

    var body: some Scene {
        WindowGroup("Easy 3D Scanner Studio") {
            StudioView()
                .environment(server)
                .frame(minWidth: 900, minHeight: 560)
                .onAppear { server.start() }
        }
    }
}
