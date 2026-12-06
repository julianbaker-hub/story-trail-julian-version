import SwiftUI

@main
struct StoryTrailApp: App {
    @StateObject private var player: AudioPlayerModel
    @StateObject private var library = TourLibrary()
    @StateObject private var connectivity = ConnectivityModel()
    @StateObject private var purchaseStore = PurchaseStore()
    @StateObject private var location: LocationModel
    @StateObject private var activeTourSession: ActiveTourSession

    init() {
        let player = AudioPlayerModel()
        let location = LocationModel()
        _player = StateObject(wrappedValue: player)
        _location = StateObject(wrappedValue: location)
        _activeTourSession = StateObject(wrappedValue: ActiveTourSession(location: location))
        StoryTrailShortcuts.updateAppShortcutParameters()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(player)
                .environmentObject(library)
                .environmentObject(connectivity)
                .environmentObject(purchaseStore)
                .environmentObject(location)
                .environmentObject(activeTourSession)
        }
    }
}
