import AVKit
import MapKit
import SwiftUI

struct TourMapView: View {
    let tour: Tour
    let startsPlayer: Bool
    let startingStopID: String?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @EnvironmentObject private var player: AudioPlayerModel
    @EnvironmentObject private var library: TourLibrary
    @EnvironmentObject private var connectivity: ConnectivityModel
    @EnvironmentObject private var location: LocationModel
    @EnvironmentObject private var activeTourSession: ActiveTourSession
    @State private var selectedStop: TourStop?
    @State private var position: MapCameraPosition
    @State private var directionTarget: TourStop?
    @State private var visitedStopIDs: Set<String> = []
    @State private var arrivedStopIDs: Set<String> = []
    @State private var arrivalMessage: String?
    @State private var showsPlayer = false
    @State private var playerDockHeight: CGFloat = 160
    @State private var opensDirectionsAfterPlayer = false
    @State private var stopSelectionHapticTrigger = 0
    @State private var showsEndTourConfirmation = false

    init(tour: Tour, startsPlayer: Bool, startingStopID: String? = nil) {
        self.tour = tour
        self.startsPlayer = startsPlayer
        self.startingStopID = startingStopID
        let points = tour.routeCoordinates
        _position = State(initialValue: .region(Self.region(for: points)))
        _visitedStopIDs = State(initialValue: TourProgress.visitedStopIDs(for: tour.id))
    }

    var body: some View {
        GeometryReader { geometry in
            mapContent
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    ScrollView {
                        MapPlayerDock(
                            tour: tour, stop: activeStop, nextStop: navigationStop,
                            onExpand: { showsPlayer = true }, onDirections: openDirections
                        )
                        .fixedSize(horizontal: false, vertical: true)
                        .background {
                            GeometryReader { dockGeometry in
                                Color.clear
                                    .onAppear { playerDockHeight = dockGeometry.size.height }
                                    .onChange(of: dockGeometry.size.height) { _, height in playerDockHeight = height }
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .frame(
                        height: min(
                            playerDockHeight, geometry.size.height * (typeSize.isAccessibilitySize ? 0.4 : 0.32))
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                }
        }
        .toolbar(.hidden, for: .navigationBar)
        .toolbar(.visible, for: .tabBar)
        .sheet(isPresented: $showsPlayer, onDismiss: playerDidDismiss) {
            ScrollView {
                PlayerSheet(
                    tour: tour, stop: activeStop, nextStop: navigationStop,
                    onDirections: {
                        opensDirectionsAfterPlayer = true
                        showsPlayer = false
                    },
                )
            }
            .scrollBounceBehavior(.basedOnSize)
            .padding(.top, 20)
            .background(TrailColor.paper)
            .presentationDetents(playerPresentationDetents)
            .presentationDragIndicator(.visible)
            .presentationCornerRadius(TrailShape.card)
        }
        .overlay {
            if let completion = activeTourSession.completion, completion.tourID == tour.id {
                TourCompletionCard(
                    tourTitle: completion.tourTitle,
                    onFinish: {
                        activeTourSession.dismissCompletion()
                        dismiss()
                    },
                    onReplay: {
                        if let stop = tour.playbackStops.first(where: { $0.id == completion.finalStopID }) {
                            player.load(tour: tour, stop: stop, autoplay: true)
                        }
                        activeTourSession.dismissCompletion()
                    },
                    onViewMap: activeTourSession.dismissCompletion
                )
            }
        }
    }

    private var playerPresentationDetents: Set<PresentationDetent> {
        if typeSize.isAccessibilitySize || verticalSizeClass == .compact {
            return [.large]
        }
        return [.fraction(0.75)]
    }

    private var mapContent: some View {
        VStack(spacing: 0) {
            Map(position: $position, selection: selectedStopBinding) {
                MapPolyline(coordinates: tour.routeCoordinates)
                    .stroke(TrailColor.green, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [4, 9]))
                ForEach(tour.routeArrows) { arrow in
                    Annotation("Route direction", coordinate: arrow.coordinate, anchor: .center) {
                        Image(systemName: "arrowtriangle.up.fill")
                            .font(.system(size: 14, weight: .black))
                            .foregroundStyle(TrailColor.green)
                            .rotationEffect(.degrees(arrow.bearing))
                            .accessibilityHidden(true)
                    }
                }
                ForEach(tour.stops) { stop in
                    Annotation(stop.title, coordinate: stop.coordinate, anchor: .center) {
                        StopMapPin(
                            number: stop.number, active: activeStop.id == stop.id,
                            visited: visitedStopIDs.contains(stop.id))
                    }
                    .tag(stop)
                }
                UserAnnotation()
            }
            .mapStyle(.standard(elevation: .flat, pointsOfInterest: .excludingAll))
            .overlay(alignment: .top) {
                VStack(spacing: 10) {
                    HStack {
                        RoundIconButton(systemName: "chevron.left") { dismiss() }
                            .accessibilityLabel("Back to tour")
                            .accessibilityHint("Returns to tour details")
                        Spacer()
                        if activeTourSession.isActive(for: tour) {
                            Button("End Tour") { showsEndTourConfirmation = true }
                                .font(.trailBody(14, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 18)
                                .frame(height: 42)
                                .background(TrailColor.coral, in: Capsule())
                                .buttonStyle(TrailPressStyle())
                                .accessibilityHint("Stops location tracking and ends the current tour")
                        }
                        Spacer()
                        RoundIconButton(systemName: "location") { recenter() }
                            .accessibilityLabel("Recenter map")
                            .accessibilityHint(
                                "Centers on your location, or shows the route if location is unavailable")
                    }

                    if let arrivalMessage {
                        Label(arrivalMessage, systemImage: "checkmark.circle.fill")
                            .font(.trailBody(14, weight: .bold))
                            .foregroundStyle(TrailColor.ink)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(TrailColor.action, in: Capsule())
                            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                    } else if connectivity.isOffline {
                        Button(action: openDirections) {
                            Label("Offline — GPS and compass still work", systemImage: "wifi.slash")
                                .font(.trailBody(13, weight: .bold))
                                .foregroundStyle(TrailColor.cream)
                                .padding(.horizontal, 14).padding(.vertical, 10)
                                .background(TrailColor.yellow, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens compass directions to the next stop")
                    } else if location.authorization == .denied || location.authorization == .restricted {
                        Label(
                            "Location is off — stops can still be selected manually", systemImage: "location.slash.fill"
                        )
                        .font(.trailBody(13, weight: .semibold))
                        .foregroundStyle(TrailColor.cream)
                        .padding(.horizontal, 14).padding(.vertical, 9)
                        .background(TrailColor.yellow, in: Capsule())
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 8)
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: stopSelectionHapticTrigger)
        .onAppear {
            WidgetSnapshotPublisher.activate(tour, in: library.tours, savedIDs: library.savedTourIDs)
            if startsPlayer {
                activeTourSession.start(tour: tour, at: startingStop, player: player, library: library)
            } else if player.currentTour?.id != tour.id {
                player.load(tour: tour, stop: resumeStop, autoplay: false)
            }
            location.requestLocation()
        }
        .onChange(of: selectedStop) { _, stop in
            guard let stop else { return }
            guard player.currentTour?.id != tour.id || player.currentStop?.id != stop.id else { return }
            player.load(tour: tour, stop: stop, autoplay: false)
            activeTourSession.updateCurrentStop(tour: tour, stop: stop)
        }
        .onChange(of: activeTourSession.arrival) { _, arrival in
            guard let arrival, activeTourSession.activeTourID == tour.id else { return }
            let eventStop = arrival.stop
            let playbackResult = arrival.result
            if tour.stops.contains(where: { $0.id == eventStop.id }) {
                visitedStopIDs.insert(eventStop.id)
                arrivedStopIDs.insert(eventStop.id)
            }
            withAnimation(reduceMotion ? nil : .default) {
                switch playbackResult {
                case .playing:
                    arrivalMessage = "Playing Stop \(eventStop.number)"
                case .queued:
                    arrivalMessage = "Stop \(eventStop.number) queued"
                case .arrived:
                    arrivalMessage = "Arrived at Stop \(eventStop.number)"
                case .ignoredOutOfSequence:
                    arrivalMessage = nil
                }
            }
            UIAccessibility.post(
                notification: .announcement,
                argument: arrivalAnnouncement(for: eventStop, result: playbackResult),
            )
            Task {
                try? await Task.sleep(for: .seconds(3))
                withAnimation(reduceMotion ? nil : .default) { arrivalMessage = nil }
            }
        }
        .alert("End this tour?", isPresented: $showsEndTourConfirmation) {
            Button("Keep Touring", role: .cancel) {}
            Button("End Tour", role: .destructive) {
                activeTourSession.endTour()
                dismiss()
            }
        } message: {
            Text("Audio playback and continuous location tracking will stop.")
        }
        .fullScreenCover(item: $directionTarget) { target in
            DirectionView(tour: tour, target: target, location: location)
        }
        .activateTourSessionOnPlayback(tour: tour)
    }

    private var activeStop: TourStop {
        if player.currentTour?.id == tour.id, let current = player.currentStop { return current }
        return selectedStop ?? tour.stops[0]
    }

    private var selectedStopBinding: Binding<TourStop?> {
        Binding(
            get: { selectedStop },
            set: { stop in
                selectedStop = stop
                if stop != nil {
                    stopSelectionHapticTrigger += 1
                }
            }
        )
    }

    private var navigationStop: TourStop? {
        TourNavigation.destination(stops: tour.stops, activeStop: activeStop, arrivedStopIDs: arrivedStopIDs)
    }

    private var resumeStop: TourStop {
        if let unvisitedStop = tour.stops.first(where: { !visitedStopIDs.contains($0.id) }) {
            return unvisitedStop
        }
        guard let lastStop = tour.stops.last else {
            preconditionFailure("A tour must contain at least one stop")
        }
        return lastStop
    }

    private var startingStop: TourStop {
        if let startingStopID, let stop = tour.stops.first(where: { $0.id == startingStopID }) {
            return stop
        }
        return resumeStop
    }

    private func previous() {
        guard let index = tour.stops.firstIndex(where: { $0.id == activeStop.id }), index > 0 else { return }
        choose(tour.stops[index - 1])
    }

    private func next() {
        guard let index = tour.stops.firstIndex(where: { $0.id == activeStop.id }), index < tour.stops.count - 1 else {
            return
        }
        choose(tour.stops[index + 1])
    }

    private func choose(_ stop: TourStop) {
        selectedStop = stop
        player.load(tour: tour, stop: stop, autoplay: false)
        activeTourSession.updateCurrentStop(tour: tour, stop: stop)
        position = .region(
            MKCoordinateRegion(center: stop.coordinate, latitudinalMeters: 700, longitudinalMeters: 700))
    }

    private func openDirections() {
        directionTarget = navigationStop ?? activeStop
    }

    private func playerDidDismiss() {
        if opensDirectionsAfterPlayer {
            opensDirectionsAfterPlayer = false
            openDirections()
        }
    }

    private func recenter() {
        location.requestLocation()
        if let coordinate = location.location?.coordinate {
            position = .region(MKCoordinateRegion(center: coordinate, latitudinalMeters: 800, longitudinalMeters: 800))
        } else {
            position = .region(Self.region(for: tour.routeCoordinates))
        }
    }

    private func arrivalAnnouncement(for stop: TourStop, result: ProximityPlaybackResult) -> String {
        switch result {
        case .playing:
            return "Arrived at stop \(stop.number), \(stop.title). Audio playing."
        case .queued:
            return "Arrived at stop \(stop.number), \(stop.title). Audio will play after the current stop finishes."
        case .arrived:
            return "Arrived at stop \(stop.number), \(stop.title)."
        case .ignoredOutOfSequence:
            return ""
        }
    }

    private static func region(for coordinates: [CLLocationCoordinate2D]) -> MKCoordinateRegion {
        guard let first = coordinates.first else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 48.422, longitude: -123.368), latitudinalMeters: 1800,
                longitudinalMeters: 1800)
        }
        let minLat = coordinates.map(\.latitude).min() ?? first.latitude
        let maxLat = coordinates.map(\.latitude).max() ?? first.latitude
        let minLon = coordinates.map(\.longitude).min() ?? first.longitude
        let maxLon = coordinates.map(\.longitude).max() ?? first.longitude
        return MKCoordinateRegion(
            center: CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2, longitude: (minLon + maxLon) / 2),
            span: MKCoordinateSpan(
                latitudeDelta: max(0.008, (maxLat - minLat) * 1.6),
                longitudeDelta: max(0.008, (maxLon - minLon) * 1.6)),
        )
    }
}

private struct TourPlaybackSessionModifier: ViewModifier {
    let tour: Tour

    @EnvironmentObject private var player: AudioPlayerModel
    @EnvironmentObject private var library: TourLibrary
    @EnvironmentObject private var activeTourSession: ActiveTourSession

    func body(content: Content) -> some View {
        content
            .onChange(of: player.isPlaying) { _, isPlaying in
                guard isPlaying,
                    player.playbackMode == .tour,
                    player.currentTour?.id == tour.id,
                    let stop = player.currentStop,
                    !activeTourSession.isActive(for: tour)
                else { return }
                activeTourSession.start(tour: tour, at: stop, player: player, library: library)
            }
    }
}

extension View {
    fileprivate func activateTourSessionOnPlayback(tour: Tour) -> some View {
        modifier(TourPlaybackSessionModifier(tour: tour))
    }
}

private struct TourCompletionCard: View {
    let tourTitle: String
    let onFinish: () -> Void
    let onReplay: () -> Void
    let onViewMap: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 42, weight: .bold))
                    .foregroundStyle(TrailColor.green)
                    .accessibilityHidden(true)
                Text("Tour Complete")
                    .font(.trailTitle(28))
                    .foregroundStyle(TrailColor.ink)
                Text("You’ve completed \(tourTitle). Location tracking has stopped.")
                    .font(.trailBody(16))
                    .foregroundStyle(TrailColor.muted)
                    .multilineTextAlignment(.center)
                Button("Finish Tour", action: onFinish)
                    .font(.trailBody(16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(TrailColor.green, in: RoundedRectangle(cornerRadius: TrailShape.button))
                    .buttonStyle(TrailPressStyle())
                HStack(spacing: 12) {
                    Button("Replay Last Stop", action: onReplay)
                    Button("View Tour Map", action: onViewMap)
                }
                .font(.trailBody(14, weight: .bold))
                .foregroundStyle(TrailColor.coral)
            }
            .padding(24)
            .frame(maxWidth: 360)
            .background(TrailColor.paper, in: RoundedRectangle(cornerRadius: TrailShape.card))
            .padding(20)
        }
        .accessibilityElement(children: .contain)
    }
}

private struct SystemAudioRoutePicker: UIViewRepresentable {
    func makeUIView(context: Context) -> AVRoutePickerView {
        let routePicker = AVRoutePickerView()
        configure(routePicker)
        return routePicker
    }

    func updateUIView(_ routePicker: AVRoutePickerView, context: Context) {
        configure(routePicker)
    }

    private func configure(_ routePicker: AVRoutePickerView) {
        let green = UIColor(TrailColor.green)
        routePicker.tintColor = green
        routePicker.activeTintColor = green
        routePicker.prioritizesVideoDevices = false
    }
}

struct StopMapPin: View {
    let number: Int
    let active: Bool
    let visited: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        Text("\(number)")
            // Keep geographic markers compact; VoiceOver exposes their number and state.
            .font(.system(size: active ? 16 : 14, weight: .bold, design: .rounded))
            .foregroundStyle(active ? TrailColor.cream : TrailColor.ink)
            .frame(width: active ? 48 : 44, height: active ? 48 : 44)
            .background(active ? TrailColor.coral : TrailColor.action, in: Circle())
            .overlay(Circle().stroke(.white, lineWidth: 3))
            .shadow(color: .black.opacity(0.18), radius: 5, y: 2)
            .animation(reduceMotion ? nil : .spring(response: 0.3), value: active)
            .accessibilityLabel("Stop \(number)")
            .accessibilityValue(active ? "Selected" : visited ? "Visited" : "Not visited")
    }
}

struct MapPlayerDock: View {
    let tour: Tour
    let stop: TourStop
    let nextStop: TourStop?
    let onExpand: () -> Void
    let onDirections: () -> Void
    @EnvironmentObject private var player: AudioPlayerModel
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
                Button(action: onExpand) {
                    HStack(spacing: 10) {
                        if !typeSize.isAccessibilitySize {
                            Text("\(stop.number)")
                                .font(.trailBody(15, weight: .bold))
                                .frame(minWidth: 32, minHeight: 32)
                                .background(TrailColor.coral.opacity(0.18), in: Circle())
                                .accessibilityHidden(true)
                        }
                        VStack(alignment: .leading, spacing: 3) {
                            if !typeSize.isAccessibilitySize {
                                Text("\(tour.title) · Stop \(stop.number) of \(tour.stops.count)")
                                    .font(.trailBody(12, weight: .semibold))
                                    .foregroundStyle(TrailColor.muted)
                                    .lineLimit(1)
                            }
                            Text(stop.title)
                                .font(.trailBody(17, weight: .bold))
                                .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                                .multilineTextAlignment(.leading)
                            if typeSize.isAccessibilitySize {
                                Text("Stop \(stop.number) of \(tour.stops.count)")
                                    .font(.trailBody(12, weight: .semibold))
                                    .foregroundStyle(TrailColor.muted)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        Image(systemName: "chevron.up")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(TrailColor.muted)
                    }
                    .foregroundStyle(TrailColor.ink)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop \(stop.number) of \(tour.stops.count), \(stop.title)")
                .accessibilityValue(player.isPlaying ? "Playing" : "Paused")
                .accessibilityHint("Opens story details, playback controls, and the audio scrubber")

                StoryPlaybackButton(tour: tour, stop: stop, diameter: 48)
            }

            StoryAudioStatus(tour: tour, stop: stop)

            ProgressView(value: player.duration > 0 ? player.progress / player.duration : 0)
                .tint(TrailColor.green)
                .accessibilityHidden(true)

            CollapsedPlayerFooterControls(nextStop: nextStop, onDirections: onDirections)
        }
        .padding(.horizontal, 14)
        .padding(.top, 14)
        .padding(.bottom, 4)
        .background(TrailColor.paper, in: RoundedRectangle(cornerRadius: TrailShape.card))
        .overlay(RoundedRectangle(cornerRadius: TrailShape.card).stroke(TrailColor.line.opacity(0.55)))
        .shadow(color: .black.opacity(0.1), radius: 10, y: 3)
    }
}

private struct CollapsedPlayerFooterControls: View {
    let nextStop: TourStop?
    let onDirections: () -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                if let nextStop {
                    CollapsedCompassButton(
                        nextStop: nextStop,
                        fixesHorizontalSize: true,
                        action: onDirections
                    )
                }
                Spacer(minLength: 0)
                CollapsedSkipControls()
            }

            VStack(alignment: .leading, spacing: 0) {
                if let nextStop {
                    CollapsedCompassButton(
                        nextStop: nextStop,
                        fixesHorizontalSize: false,
                        action: onDirections
                    )
                }
                CollapsedSkipControls()
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
    }
}

private struct CollapsedCompassButton: View {
    let nextStop: TourStop
    let fixesHorizontalSize: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Compass Navigation", systemImage: "location.north")
                .font(.trailBody(14, weight: .bold))
                .foregroundStyle(TrailColor.green)
                .frame(minHeight: 44)
                .fixedSize(horizontal: fixesHorizontalSize, vertical: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Directions to stop \(nextStop.number), \(nextStop.title)")
        .accessibilityHint("Opens GPS and compass directions, available offline")
    }
}

private struct CollapsedSkipControls: View {
    @EnvironmentObject private var player: AudioPlayerModel
    @State private var skipHapticTrigger = 0

    var body: some View {
        HStack(spacing: 4) {
            Button {
                skipHapticTrigger += 1
                player.skip(seconds: -15)
            } label: {
                Image(systemName: "gobackward.15")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Rewind 15 seconds")

            Button {
                skipHapticTrigger += 1
                player.skip(seconds: 15)
            } label: {
                Image(systemName: "goforward.15")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("Forward 15 seconds")
        }
        .font(.system(size: 22, weight: .semibold))
        .foregroundStyle(TrailColor.ink)
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: skipHapticTrigger)
    }
}

struct StoryPlaybackButton: View {
    let tour: Tour
    let stop: TourStop
    let diameter: CGFloat
    @EnvironmentObject private var player: AudioPlayerModel
    @State private var playbackHapticTrigger = 0

    private var isCurrentStop: Bool { player.currentTour?.id == tour.id && player.currentStop?.id == stop.id }

    var body: some View {
        Button {
            playbackHapticTrigger += 1
            if !isCurrentStop {
                player.load(tour: tour, stop: stop, autoplay: true)
            } else {
                player.toggle()
            }
        } label: {
            Group {
                if isCurrentStop && player.isLoading {
                    ProgressView().tint(TrailColor.ink)
                } else {
                    Image(systemName: isCurrentStop && player.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: diameter > 48 ? 25 : 19, weight: .bold))
                }
            }
            .foregroundStyle(TrailColor.ink)
            .frame(width: diameter, height: diameter)
            .background(TrailColor.coral, in: Circle())
        }
        .buttonStyle(.plain)
        .sensoryFeedback(.impact(weight: .light), trigger: playbackHapticTrigger)
        .disabled(isCurrentStop && player.isLoading)
        .accessibilityLabel(
            isCurrentStop && player.isLoading
                ? "Loading story" : isCurrentStop && player.isPlaying ? "Pause story" : "Play story")
    }
}

struct StoryAudioStatus: View {
    let tour: Tour
    let stop: TourStop
    @EnvironmentObject private var player: AudioPlayerModel

    var body: some View {
        if player.currentTour?.id == tour.id, player.currentStop?.id == stop.id {
            if player.isLoading {
                Label("Loading story…", systemImage: "arrow.down.circle")
                    .font(.trailBody(13, weight: .semibold))
                    .foregroundStyle(TrailColor.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else if let error = player.lastError {
                HStack(spacing: 10) {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.trailBody(12, weight: .semibold))
                        .foregroundStyle(TrailColor.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Retry") { player.load(tour: tour, stop: stop, autoplay: true) }
                        .font(.trailBody(13, weight: .bold))
                        .foregroundStyle(TrailColor.green)
                        .frame(minWidth: 44, minHeight: 44)
                }
            }
        }
    }
}

struct PlayerSheet: View {
    let tour: Tour
    let stop: TourStop
    let nextStop: TourStop?
    let onDirections: () -> Void
    @EnvironmentObject private var player: AudioPlayerModel
    @State private var showsTourStops = false
    @ScaledMetric(relativeTo: .title2) private var numberDiameter = 46.0

    private var displayTitle: String {
        switch tour.id {
        case "inner-harbour":
            "Victoria Inner Harbour"
        case "old-town":
            "Victoria Old Town"
        default:
            tour.title
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            Text(displayTitle)
                .font(.trailBody(15, weight: .semibold))
                .foregroundStyle(TrailColor.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
            HStack(alignment: .top, spacing: 13) {
                Text("\(stop.number)")
                    .font(.trailTitle(20))
                    .foregroundStyle(TrailColor.ink)
                    .frame(width: numberDiameter, height: numberDiameter)
                    .background(TrailColor.coral, in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    TrailEyebrow(text: "Stop \(stop.number) of \(tour.stops.count)")
                    Text(stop.title).font(.trailTitle(22)).foregroundStyle(TrailColor.ink)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let imageName = stop.imageName {
                TourStopArtwork(
                    imageName: imageName,
                    accessibilityLabel: "Photo of \(stop.title)"
                )
                .frame(maxWidth: 320, maxHeight: 180)
                .padding(.top, 4)
            }

            if nextStop != nil {
                Button(action: onDirections) {
                    Label("Compass Navigation", systemImage: "location.north.fill")
                        .font(.trailBody(14, weight: .bold))
                        .foregroundStyle(TrailColor.ink)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .frame(maxWidth: .infinity)
                        .background(TrailColor.action, in: RoundedRectangle(cornerRadius: TrailShape.button))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: 320)
            }

            StoryAudioStatus(tour: tour, stop: stop)

            Slider(
                value: Binding(
                    get: { player.duration > 0 ? player.progress / player.duration : 0 },
                    set: { player.seek(to: $0) },
                )
            )
            .tint(TrailColor.coral)
            .disabled(player.isLoading || player.duration == 0)
            .accessibilityLabel("Playback position")
            .accessibilityValue("\(playbackTime(player.progress)) of \(playbackTime(player.duration))")

            HStack {
                Text(playbackTime(player.progress))
                Spacer()
                Text(player.isLoading ? "Loading…" : playbackTime(player.duration))
            }
            .font(.trailBody(12, weight: .semibold))
            .foregroundStyle(TrailColor.muted)

            HStack(spacing: 36) {
                Button {
                    player.skip(seconds: -15)
                } label: {
                    Image(systemName: "gobackward.15")
                        .frame(width: 58, height: 58)
                }
                .accessibilityLabel("Rewind 15 seconds")

                StoryPlaybackButton(tour: tour, stop: stop, diameter: 74)

                Button {
                    player.skip(seconds: 15)
                } label: {
                    Image(systemName: "goforward.15")
                        .frame(width: 58, height: 58)
                }
                .accessibilityLabel("Forward 15 seconds")
            }
            .font(.system(size: 30, weight: .semibold))
            .foregroundStyle(TrailColor.ink)

            HStack {
                SystemAudioRoutePicker()
                    .frame(width: 44, height: 44)

                Spacer()

                Button {
                    showsTourStops = true
                } label: {
                    Image(systemName: "list.number")
                        .font(.system(size: 22, weight: .semibold))
                        .foregroundStyle(TrailColor.green)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Tour stops")
            }
        }
        .padding(.horizontal, 22)
        .padding(.top, 18)
        .padding(.bottom, 12)
        .sheet(isPresented: $showsTourStops) {
            TourStopListSheet(
                tour: tour,
                currentStopID: player.currentTour?.id == tour.id ? player.currentStop?.id : nil
            )
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }
}

private struct TourStopListSheet: View {
    let tour: Tour
    let currentStopID: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 3) {
                Text("Tour Stops")
                    .font(.trailTitle(24))
                    .foregroundStyle(TrailColor.ink)
                Text(tour.title)
                    .font(.trailBody(14, weight: .semibold))
                    .foregroundStyle(TrailColor.muted)
            }
            .padding(.horizontal, 20)
            .padding(.top, 24)
            .padding(.bottom, 12)

            ScrollViewReader { proxy in
                List(tour.stops) { stop in
                    TourStopListRow(stop: stop, isCurrentStop: stop.id == currentStopID)
                        .id(stop.id)
                        .listRowBackground(
                            stop.id == currentStopID ? TrailColor.action.opacity(0.12) : TrailColor.paper
                        )
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .task(id: currentStopID) {
                    guard let currentStopID else { return }
                    await Task.yield()
                    proxy.scrollTo(currentStopID, anchor: .center)
                }
            }
        }
        .background(TrailColor.paper)
    }
}

private struct TourStopListRow: View {
    let stop: TourStop
    let isCurrentStop: Bool

    var body: some View {
        HStack(spacing: 12) {
            TourStopListThumbnail(imageName: stop.imageName)

            Text("\(stop.number)")
                .font(.trailBody(16, weight: .bold))
                .foregroundStyle(TrailColor.ink)
                .frame(width: 36, height: 36)
                .background(TrailColor.action, in: Circle())
                .accessibilityHidden(true)

            Text(stop.title)
                .font(.trailBody(16, weight: .semibold))
                .foregroundStyle(TrailColor.ink)
                .frame(maxWidth: .infinity, alignment: .leading)

            if isCurrentStop {
                Label("Playing", systemImage: "waveform")
                    .font(.trailBody(12, weight: .bold))
                    .foregroundStyle(TrailColor.green)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            isCurrentStop
                ? "Stop \(stop.number), \(stop.title), Playing"
                : "Stop \(stop.number), \(stop.title)"
        )
    }
}

private struct TourStopListThumbnail: View {
    let imageName: String?

    var body: some View {
        ZStack {
            TrailColor.line.opacity(0.25)

            if let imageName {
                Image(imageName)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(TrailColor.muted)
            }
        }
        .frame(width: 72, height: 48)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
    }
}
