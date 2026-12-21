import SwiftUI

/// Wamda | Wamda — personal tvOS tracking & discovery app.
/// Ships empty: no bundled add-ons or content sources. The user connects
/// his own Stremio/Nuvio accounts and add-ons. See SPEC.md.
@main
struct WamdaApp: App {
    @StateObject private var store = AppStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(store)
                .onOpenURL { url in
                    // wamda://success / wamda://error returns from Infuse.
                    store.handleExternalCallback(url)
                }
                .task {
                    // Launch pull + automatic 5-minute refresh loop:
                    // Trakt progress/watched (incl. what Infuse
                    // scrobbled) merges into Wamda with no user action.
                    await store.trakt.pullSync()
                    store.trakt.startAutoRefresh()
                }
                .onChange(of: scenePhase) { _, phase in
                    switch phase {
                    case .active:
                        Task { await store.trakt.pullSync() }
                        store.trakt.startAutoRefresh()
                    case .background, .inactive:
                        store.trakt.stopAutoRefresh()
                    @unknown default:
                        break
                    }
                }
        }
    }
}
