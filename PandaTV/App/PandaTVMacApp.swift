import SwiftUI

@main
struct PandaTVMacApp: App {
    var body: some Scene {
        WindowGroup {
            MacMainView()
                .frame(minWidth: 960, minHeight: 640)
                .task {
                    await SourceManager.shared.syncDailyPresetSources(force: false)
                    if CloudSyncManager.shared.isSignedIn {
                        await CloudSyncManager.shared.syncAll(isInitialMerge: true)
                    }
                }
        }
        .windowStyle(.titleBar)
    }
}
