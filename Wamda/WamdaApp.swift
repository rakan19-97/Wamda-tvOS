import SwiftUI
import UIKit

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
                // App-wide focus treatment (2026-12-22): no
                // system focus effect anywhere, and every
                // Button/NavigationLink without a closer style
                // uses the scale-only style. Both are
                // environment values, so they propagate to the
                // whole subtree (incl. sheets/covers); explicit
                // styles closer to a button still win. This is
                // what actually kills the tvOS white focus
                // pill: .plain/default styles draw it
                // themselves, focusEffectDisabled alone does
                // not stop a style's own focused drawing.
                .focusEffectDisabled()
                .buttonStyle(WamdaScaleFocusButtonStyle(
                    scale: 1.06))
                .environmentObject(store)
                .onReceive(NotificationCenter.default.publisher(
                    for: UIApplication
                        .didReceiveMemoryWarningNotification)
                ) { _ in
                    ArtworkImageCache.shared.purgeMemory()
                    DiscoveryService.clearTrailerCache()
                    TrailerService.clearCache()
                }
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
                        CrashBreadcrumb.markActive()
                        store.noteUserActivity()
                        store.refreshCatalogRows()
                        Task { await store.trakt.pullSync() }
                        store.trakt.startAutoRefresh()
                    case .background, .inactive:
                        CrashBreadcrumb.markCleanExit()
                        // Flush coalesced persistence before the
                        // system can suspend/kill the app, so an
                        // update installed right after cannot lose
                        // the last changes (item 16).
                        store.flushPersistence()
                        store.trakt.stopAutoRefresh()
                    @unknown default:
                        break
                    }
                }
        }
    }
}
