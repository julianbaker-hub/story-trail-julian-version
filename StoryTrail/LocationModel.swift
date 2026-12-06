@preconcurrency import CoreLocation
import MapKit
import Network
import OSLog
import UIKit
import UserNotifications

enum ConnectivityStatus: Equatable {
    case checking
    case online
    case offline
}

@MainActor
final class ConnectivityModel: ObservableObject {
    @Published private(set) var status: ConnectivityStatus = .checking

    private let monitor: NWPathMonitor
    private let queue = DispatchQueue(label: "com.storytrailguide.connectivity")

    init(monitor: NWPathMonitor = NWPathMonitor()) {
        self.monitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.status = path.status == .satisfied ? .online : .offline
            }
        }
        monitor.start(queue: queue)
    }

    deinit {
        monitor.cancel()
    }

    var isOffline: Bool { status == .offline }
}

struct ProximityEvent: Equatable {
    let sequence: Int
    let stop: TourStop
    let distance: CLLocationDistance
}

struct ActiveTourArrival: Equatable {
    let sequence: Int
    let stop: TourStop
    let result: ProximityPlaybackResult
}

struct TourCompletion: Identifiable, Equatable {
    let tourID: String
    let tourTitle: String
    let finalStopID: String

    var id: String { tourID }
}

struct ActiveTourSessionSnapshot: Codable, Equatable {
    let tourID: String
    let triggerID: String
}

struct ActiveTourSessionStore {
    private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults = .standard, key: String = "active-tour-session") {
        self.defaults = defaults
        self.key = key
    }

    func load() -> ActiveTourSessionSnapshot? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(ActiveTourSessionSnapshot.self, from: data)
    }

    func save(_ snapshot: ActiveTourSessionSnapshot) {
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: key)
    }

    func clear() {
        defaults.removeObject(forKey: key)
    }
}

enum TourStartLocationState: Equatable {
    case requestingPermission
    case denied
    case locating
    case inaccurate
    case outside(distance: CLLocationDistance)
    case arrived
}

struct TourStartLocationGate {
    static let radius: CLLocationDistance = 25
    static let maximumAccuracy: CLLocationAccuracy = 65

    static func state(
        authorization: CLAuthorizationStatus,
        location: CLLocation?,
        stop: TourStop
    ) -> TourStartLocationState {
        switch authorization {
        case .denied, .restricted:
            return .denied
        case .notDetermined:
            return .requestingPermission
        case .authorizedAlways, .authorizedWhenInUse:
            break
        @unknown default:
            return .requestingPermission
        }

        guard let location else { return .locating }
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= maximumAccuracy else {
            return .inaccurate
        }
        let stopLocation = CLLocation(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude)
        let distance = location.distance(from: stopLocation)
        return distance <= radius ? .arrived : .outside(distance: distance)
    }
}

struct ProximityEngine {
    let enterRadius: CLLocationDistance
    let exitRadius: CLLocationDistance
    let maximumAccuracy: CLLocationAccuracy

    private(set) var insideStopIDs: Set<String> = []
    private var deferredStopIDs: Set<String> = []
    private var sequence = 0

    init(
        enterRadius: CLLocationDistance = 20, exitRadius: CLLocationDistance = 35,
        maximumAccuracy: CLLocationAccuracy = 65,
    ) {
        precondition(exitRadius > enterRadius)
        self.enterRadius = enterRadius
        self.exitRadius = exitRadius
        self.maximumAccuracy = maximumAccuracy
    }

    mutating func update(location: CLLocation, stops: [TourStop]) -> ProximityEvent? {
        guard location.horizontalAccuracy >= 0, location.horizontalAccuracy <= maximumAccuracy else { return nil }

        let measured = stops.map { stop in
            (
                stop,
                location.distance(
                    from: CLLocation(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude)),
            )
        }

        for (stop, distance) in measured where distance > max(exitRadius, stop.triggerRadiusMeters + 15) {
            insideStopIDs.remove(stop.id)
            deferredStopIDs.remove(stop.id)
        }

        let entered =
            measured
            .filter { stop, distance in
                distance <= max(1, stop.triggerRadiusMeters) && !insideStopIDs.contains(stop.id)
            }
            .sorted { $0.1 < $1.1 }

        guard let nearest = entered.first else { return nil }
        // Emit one arrival per location update. Other overlapping stops remain
        // eligible for the next update so every audio cue can enter the playback queue.
        insideStopIDs.insert(nearest.0.id)
        sequence += 1
        return ProximityEvent(sequence: sequence, stop: nearest.0, distance: nearest.1)
    }

    mutating func resolve(_ event: ProximityEvent, accepted: Bool) {
        guard insideStopIDs.contains(event.stop.id) else { return }
        if accepted {
            insideStopIDs.subtract(deferredStopIDs)
            deferredStopIDs.removeAll()
        } else {
            deferredStopIDs.insert(event.stop.id)
        }
    }
}

@MainActor
final class LocationModel: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    @Published private(set) var location: CLLocation?
    @Published private(set) var authorization: CLAuthorizationStatus = .notDetermined
    @Published private(set) var proximityEvent: ProximityEvent?
    @Published private(set) var headingDegrees: CLLocationDirection?
    @Published private(set) var headingAccuracy: CLLocationDirection = -1
    @Published private(set) var lastError: String?

    private let manager = CLLocationManager()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StoryTrail", category: "Location")
    private var stops: [TourStop] = []
    private var proximity = ProximityEngine()
    var onProximityEvent: ((ProximityEvent) -> Void)?

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 3
        manager.activityType = .fitness
        manager.pausesLocationUpdatesAutomatically = false
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        authorization = manager.authorizationStatus
    }

    func begin(for stops: [TourStop]) {
        self.stops = stops
        proximity = ProximityEngine()
        proximityEvent = nil
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if isAuthorized {
            startSensors()
        }
    }

    func stop() {
        manager.stopUpdatingLocation()
        manager.stopUpdatingHeading()
    }

    func requestLocation() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        } else if isAuthorized {
            manager.requestLocation()
        }
    }

    func distance(to stop: TourStop) -> CLLocationDistance? {
        location?.distance(from: CLLocation(latitude: stop.coordinate.latitude, longitude: stop.coordinate.longitude))
    }

    func resolveProximityEvent(_ event: ProximityEvent, accepted: Bool) {
        proximity.resolve(event, accepted: accepted)
    }

    func bearing(to stop: TourStop) -> CLLocationDirection? {
        guard let coordinate = location?.coordinate else { return nil }
        return NavigationMath.bearing(from: coordinate, to: stop.coordinate)
    }

    func relativeBearing(to stop: TourStop) -> CLLocationDirection? {
        guard let bearing = bearing(to: stop), let headingDegrees else { return nil }
        return NavigationMath.normalizedDegrees(bearing - headingDegrees)
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        authorization = manager.authorizationStatus
        if isAuthorized { startSensors() } else if authorization == .denied || authorization == .restricted { stop() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last else { return }
        location = latest
        if let nearestDistance = stops.map({
            latest.distance(from: CLLocation(latitude: $0.coordinate.latitude, longitude: $0.coordinate.longitude))
        }).min() {
            logger.debug(
                "Location update: accuracy=\(latest.horizontalAccuracy, format: .fixed(precision: 1))m nearestStop=\(nearestDistance, format: .fixed(precision: 1))m"
            )
        }
        if let event = proximity.update(location: latest, stops: stops) {
            proximityEvent = event
            onProximityEvent?(event)
            logger.notice(
                "Entered trigger radius for \(event.stop.id, privacy: .public) at \(event.distance, format: .fixed(precision: 1))m"
            )
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading newHeading: CLHeading) {
        guard newHeading.headingAccuracy >= 0 else { return }
        headingAccuracy = newHeading.headingAccuracy
        headingDegrees = newHeading.trueHeading >= 0 ? newHeading.trueHeading : newHeading.magneticHeading
    }

    func locationManagerShouldDisplayHeadingCalibration(_ manager: CLLocationManager) -> Bool {
        headingAccuracy < 0 || headingAccuracy > 25
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        guard (error as? CLError)?.code != .locationUnknown else { return }
        lastError = error.localizedDescription
        logger.error("Location failed: \(error.localizedDescription, privacy: .public)")
    }

    private var isAuthorized: Bool {
        authorization == .authorizedWhenInUse || authorization == .authorizedAlways
    }

    private func startSensors() {
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() {
            manager.headingFilter = 1
            manager.headingOrientation = .portrait
            manager.startUpdatingHeading()
        }
    }
}

@MainActor
final class ActiveTourSession: ObservableObject {
    @Published private(set) var activeTourID: String?
    @Published private(set) var currentTriggerID: String?
    @Published private(set) var arrival: ActiveTourArrival?
    @Published var completion: TourCompletion?

    private let location: LocationModel
    private let store: ActiveTourSessionStore
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "StoryTrail", category: "TourSession")
    private weak var player: AudioPlayerModel?
    private weak var library: TourLibrary?
    private var activeTour: Tour?
    private var isAppActive = true

    init(location: LocationModel, store: ActiveTourSessionStore = ActiveTourSessionStore()) {
        self.location = location
        self.store = store
        location.onProximityEvent = { [weak self] event in
            self?.handleProximityEvent(event)
        }
    }

    func start(tour: Tour, at stop: TourStop, player: AudioPlayerModel, library: TourLibrary) {
        configure(tour: tour, player: player, library: library)
        completion = nil
        activeTourID = tour.id
        let playbackStop = tour.playbackStop(for: stop)
        currentTriggerID = playbackStop.id
        persist(tourID: tour.id, triggerID: playbackStop.id)
        location.begin(for: tour.playbackStops)
        if player.currentTour?.id != tour.id || player.currentStop?.id != playbackStop.id {
            player.load(tour: tour, stop: playbackStop, autoplay: false)
        }
        requestNotificationAuthorization()
    }

    func restoreIfNeeded(tours: [Tour], player: AudioPlayerModel, library: TourLibrary) {
        guard activeTourID == nil, let snapshot = store.load() else { return }
        guard let tour = tours.first(where: { $0.id == snapshot.tourID }) else {
            store.clear()
            return
        }
        let stop = tour.playbackStops.first(where: { $0.id == snapshot.triggerID }) ?? tour.playbackStops.first
        guard let stop else {
            store.clear()
            return
        }
        configure(tour: tour, player: player, library: library)
        activeTourID = tour.id
        currentTriggerID = stop.id
        location.begin(for: tour.playbackStops)
        if player.currentTour?.id != tour.id || player.currentStop?.id != stop.id {
            player.load(tour: tour, stop: stop, autoplay: false)
        }
    }

    func updateCurrentStop(tour: Tour, stop: TourStop) {
        guard activeTourID == tour.id else { return }
        let playbackStop = tour.playbackStop(for: stop)
        currentTriggerID = playbackStop.id
        persist(tourID: tour.id, triggerID: playbackStop.id)
    }

    func setAppActive(_ active: Bool) {
        isAppActive = active
    }

    func isActive(for tour: Tour) -> Bool {
        activeTourID == tour.id
    }

    func endTour(resetPlayer: Bool = true) {
        location.stop()
        store.clear()
        activeTourID = nil
        currentTriggerID = nil
        activeTour = nil
        arrival = nil
        if resetPlayer {
            player?.resetSession()
        }
    }

    func dismissCompletion() {
        completion = nil
    }

    private func configure(tour: Tour, player: AudioPlayerModel, library: TourLibrary) {
        activeTour = tour
        self.player = player
        self.library = library
        player.onTourStopChanged = { [weak self] changedTour, stop in
            guard self?.activeTourID == changedTour.id else { return }
            self?.currentTriggerID = stop.id
            self?.persist(tourID: changedTour.id, triggerID: stop.id)
        }
        player.onTourPlaybackFinished = { [weak self] finishedTour, stop in
            self?.finishIfFinalStop(tour: finishedTour, stop: stop)
        }
    }

    private func handleProximityEvent(_ event: ProximityEvent) {
        guard let tour = activeTour, let player, let library else { return }
        let result = player.handleProximityArrival(tour: tour, stop: event.stop, autoplay: true)
        location.resolveProximityEvent(event, accepted: result.acceptsArrival)
        guard result.acceptsArrival else { return }
        if tour.stops.contains(where: { $0.id == event.stop.id }) {
            TourProgress.markVisited(stopID: event.stop.id, in: tour.id)
            WidgetSnapshotPublisher.publish(tours: library.tours, savedIDs: library.savedTourIDs)
        }
        arrival = ActiveTourArrival(sequence: event.sequence, stop: event.stop, result: result)
    }

    private func finishIfFinalStop(tour: Tour, stop: TourStop) {
        guard activeTourID == tour.id, tour.playbackStops.last?.id == stop.id else { return }
        location.stop()
        store.clear()
        activeTourID = nil
        currentTriggerID = nil
        activeTour = nil
        completion = TourCompletion(tourID: tour.id, tourTitle: tour.title, finalStopID: stop.id)
        UIAccessibility.post(notification: .announcement, argument: "Tour complete. Location tracking stopped.")
        if !isAppActive {
            scheduleCompletionNotification(for: tour)
        }
    }

    private func persist(tourID: String, triggerID: String) {
        store.save(ActiveTourSessionSnapshot(tourID: tourID, triggerID: triggerID))
    }

    private func requestNotificationAuthorization() {
        Task {
            do {
                try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
            } catch {
                logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    private func scheduleCompletionNotification(for tour: Tour) {
        let content = UNMutableNotificationContent()
        content.title = "Tour complete"
        content.body = "You’ve completed \(tour.title). Location tracking has stopped."
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "tour-complete-\(tour.id)",
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        Task {
            do {
                try await UNUserNotificationCenter.current().add(request)
            } catch {
                logger.error(
                    "Could not schedule completion notification: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
