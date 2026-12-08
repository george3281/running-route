import CoreLocation
import Observation

/// Records GPS during a run and works out live pace and the next turn.
@Observable @MainActor
final class RunTracker {
    let route: Route
    private(set) var track: [TrackPoint] = []
    private(set) var feetToNextStep: Double?  // along the route; nil while you're off it
    private(set) var isFinished = false
    private(set) var traveledMeters = 0.0
    private var endedAt: Date?

    private var startedAt = Date.now
    private var background: CLBackgroundActivitySession?
    private var updates: Task<Void, Never>?

    private var progress: RouteProgress

    init(route: Route) {
        self.route = route
        progress = RouteProgress(route: route)
    }

    var currentStep: Step? { route.steps.indices.contains(progress.stepIndex) ? route.steps[progress.stepIndex] : nil }
    var upcomingSteps: ArraySlice<Step> { route.steps.dropFirst(progress.stepIndex + 1).prefix(2) }

    func start() {
        startedAt = .now
        Location.requestPermission()
        background = CLBackgroundActivitySession()  // keeps GPS alive with the screen locked
        updates = Task {
            do {
                for try await update in CLLocationUpdate.liveUpdates(.fitness) {
                    if let location = update.location { record(location) }
                }
            } catch {}
        }
    }

    func elapsed(at now: Date) -> TimeInterval {
        (endedAt ?? now).timeIntervalSince(startedAt)  // freezes once the run ends
    }

    /// Seconds per mile over the whole run so far; nil until there's enough distance to mean anything.
    func averagePace(at now: Date) -> Double? {
        let miles = traveledMeters / metersPerMile
        return miles > 0.05 ? elapsed(at: now) / miles : nil
    }

    func stop() {
        if endedAt == nil { endedAt = .now }
        updates?.cancel()
        background?.invalidate()
    }

    private func record(_ location: CLLocation) {
        guard !isFinished, location.horizontalAccuracy >= 0, location.horizontalAccuracy < 30 else { return }
        // After switching apps, iOS can hand back a cached fix from earlier; ignore anything stale.
        guard Date.now.timeIntervalSince(location.timestamp) < 10 else { return }
        if let last = track.last {
            // A rough fix can "teleport" you hundreds of meters. Nobody runs faster than ~10 m/s,
            // so treat anything faster as a bad reading rather than distance covered.
            let seconds = location.timestamp.timeIntervalSince(last.t)
            let meters = location.distance(from: last.location)
            guard seconds > 0, meters / seconds < 10 else { return }
            traveledMeters += meters
        }
        track.append(TrackPoint(lat: location.coordinate.latitude, lng: location.coordinate.longitude,
                                eleFt: location.altitude * feetPerMeter, t: location.timestamp))
        progress.update(location)
        feetToNextStep = progress.metersToNextStep.map { $0 * feetPerMeter }
        finishIfDone(location)
    }

    /// Stops tracking once you're back at the end of the route. You must have actually covered
    /// most of the route's distance, AND either passed every turn or be standing near the end
    /// (in case a turn was missed by cutting a corner). Requiring both means one bad GPS fix near
    /// the start (which is also the end) can't finish the run early.
    private func finishIfDone(_ location: CLLocation) {
        guard let end = route.path.last else { return }
        let nearEnd = location.distance(from: CLLocation(latitude: end.lat, longitude: end.lng)) < 30
        let passedAllTurns = !route.steps.isEmpty && currentStep == nil
        let coveredMost = traveledMeters >= progress.totalMeters * 0.75
        if coveredMost && (passedAllTurns || nearEnd) {
            isFinished = true
            stop()
        }
    }
}

/// Where you are along the route, in meters from its start. Runs begin at the start (the route
/// is planned from your location), so it starts at 0.
/// ponytail: no rerouting mid-run; off the route, it waits for you to come back.
struct RouteProgress {
    private(set) var meters = 0.0
    private(set) var isOffRoute = false
    private(set) var stepIndex = 0
    private let path: [CLLocation]
    private let pathMeters: [Double]  // distance along the route up to each path point
    private let stepMeters: [Double]  // each turn's distance along the route
    private var lastMatch: CLLocation?
    private var misses = 0

    // Tuning knobs, in meters.
    private static let onRouteWithin = 40.0
    private static let lookAhead = 100.0
    private static let turnReached = 15.0
    private static let missesUntilResync = 5  // fixes, about a second apart

    init(route: Route) {
        let path = route.path.map { CLLocation(latitude: $0.lat, longitude: $0.lng) }
        var pathMeters: [Double] = []
        var total = 0.0
        for i in path.indices {
            if i > 0 { total += path[i].distance(from: path[i - 1]) }
            pathMeters.append(total)
        }
        // Place each turn on the path, in order. Where the route passes the same corner twice, the
        // turn's distance from the previous one says which pass it belongs to.
        var stepMeters: [Double] = []
        var from = 0
        var expected = 0.0
        for step in route.steps where !path.isEmpty {
            expected += step.distanceFt / feetPerMeter
            let location = step.location
            func score(_ i: Int) -> Double { location.distance(from: path[i]) + 0.1 * abs(pathMeters[i] - expected) }
            from = (from..<path.count).map { ($0, score($0)) }.min { $0.1 < $1.1 }!.0
            stepMeters.append(pathMeters[from])
        }
        self.path = path
        self.pathMeters = pathMeters
        self.stepMeters = stepMeters
    }

    var totalMeters: Double { pathMeters.last ?? 0 }

    /// Measured along the route, so it can't grow while you move forward.
    var metersToNextStep: Double? {
        guard !isOffRoute, stepMeters.indices.contains(stepIndex) else { return nil }
        return max(0, stepMeters[stepIndex] - meters)
    }

    mutating func update(_ location: CLLocation) {
        // Only look a little way ahead, so where the route crosses or retraces itself you don't jump
        // to the wrong section. Allow for ground covered while there was no good fix.
        let reach = Self.lookAhead + (lastMatch.map { location.distance(from: $0) } ?? 0)
        let nearby = matches(location, from: meters, to: meters + reach).filter { $0.off < Self.onRouteWithin }
        // Being further along costs a little, so overlapping sections resolve to the nearer one.
        if let best = nearby.min(by: { $0.off + 0.5 * ($0.meters - meters) < $1.off + 0.5 * ($1.meters - meters) }) {
            onRoute(at: best.meters, location)
        } else {
            misses += 1
            if misses >= Self.missesUntilResync {
                if let match = resync(location) { onRoute(at: match, location) } else { isOffRoute = true }
            }
        }
        stepIndex = stepMeters.firstIndex { $0 > meters + Self.turnReached } ?? stepMeters.count
    }

    private mutating func onRoute(at m: Double, _ location: CLLocation) {
        meters = m
        lastMatch = location
        misses = 0
        isOffRoute = false
    }

    /// Finds you anywhere on the route. If several sections are about equally close, picks the first
    /// one ahead of where you were; only goes back if there's nothing ahead.
    private func resync(_ location: CLLocation) -> Double? {
        let all = matches(location, from: 0, to: totalMeters).filter { $0.off < Self.onRouteWithin }
        guard let closest = all.map(\.off).min() else { return nil }
        let candidates = all.filter { $0.off <= closest + 10 }.map(\.meters)
        return candidates.filter { $0 >= meters }.min() ?? candidates.max()
    }

    /// The closest spot on each line segment of the route between `from` and `to`, and how far off it you are.
    private func matches(_ location: CLLocation, from: Double, to: Double) -> [(meters: Double, off: Double)] {
        // Flat-earth meters centered on you; accurate at these distances.
        let c = location.coordinate
        let perLat = 111_195.0, perLng = 111_195.0 * cos(c.latitude * .pi / 180)
        var found: [(meters: Double, off: Double)] = []
        for i in path.indices.dropFirst() {
            let length = pathMeters[i] - pathMeters[i - 1]
            guard length > 0, pathMeters[i] >= from, pathMeters[i - 1] <= to else { continue }
            let a = path[i - 1].coordinate, b = path[i].coordinate
            let ax = (a.longitude - c.longitude) * perLng, ay = (a.latitude - c.latitude) * perLat
            let dx = (b.longitude - a.longitude) * perLng, dy = (b.latitude - a.latitude) * perLat
            let along = -(ax * dx + ay * dy) / (dx * dx + dy * dy)  // 0 at a, 1 at b
            let low = max(0, (from - pathMeters[i - 1]) / length)
            let high = min(1, (to - pathMeters[i - 1]) / length)
            let t = min(max(along, low), high)
            found.append((pathMeters[i - 1] + t * length, hypot(ax + t * dx, ay + t * dy)))
        }
        return found
    }
}

@MainActor
enum Location {
    private static let manager = CLLocationManager()

    static func requestPermission() {
        if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
    }

    /// Current position, or a spot in Riverside Park if it can't be found within 5 seconds
    /// (e.g. the simulator with no location set).
    static func current() async -> CLLocationCoordinate2D {
        requestPermission()
        let fallback = CLLocationCoordinate2D(latitude: 40.7801, longitude: -73.9851)
        return await withTaskGroup(of: CLLocationCoordinate2D?.self) { group in
            group.addTask {
                do {
                    for try await update in CLLocationUpdate.liveUpdates() {
                        if let c = update.location?.coordinate { return c }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(5))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? fallback
        }
    }
}

