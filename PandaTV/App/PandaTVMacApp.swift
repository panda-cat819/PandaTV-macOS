import SwiftUI

@main
struct PandaTVMacApp: App {
    var body: some Scene {
        WindowGroup {
            MacMainView()
                .frame(minWidth: 960, minHeight: 640)
        }
        .windowStyle(.titleBar)
    }
}
