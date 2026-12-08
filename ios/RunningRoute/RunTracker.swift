import CoreLocation
import Observation

/// Records GPS during a run and works out live pace and the next turn.
@Observable @MainActor
final class RunTracker {
    let route: Route
    private(set) var track: [TrackPoint] = []
    private(set) var feetToNextStep: Double?  // along the route; nil while you're off it
    var isHeadingToStart: Bool { progress.isHeadingToStart }
    private(set) var isFinished = false
    private(set) var traveledMeters = 0.0
    private var endedAt: Date?

    private var startedAt = Date.now
    private var background: CLBackgroundActivitySession?
    private var updates: Task<Void, Never>?

    private var progress: RouteProgress
    private var traveledAtJoin = 0.0  // ground covered getting to the route doesn't count toward finishing it
    // Walking directions from where you were to the route's start, while you're heading there.
    private var approach: (route: Route, progress: RouteProgress)?
    private var lastApproachRequest = Date.distantPast

    init(route: Route) {
        self.route = route
        progress = RouteProgress(route: route)
    }

    // The turns being followed: the way to the start while heading there, then the route's own.
    private var steps: [Step] { isHeadingToStart ? approach?.route.steps ?? [] : route.steps }
    private var stepIndex: Int { isHeadingToStart ? approach?.progress.stepIndex ?? 0 : progress.stepIndex }
    var currentStep: Step? { steps.indices.contains(stepIndex) ? steps[stepIndex] : nil }
    var upcomingSteps: ArraySlice<Step> { steps.dropFirst(stepIndex + 1).prefix(2) }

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

    /// Pace over roughly the last 20 seconds, so it reflects how fast you're going right now.
    var currentPace: Double? {
        guard let last = track.last else { return nil }
        let recent = track.filter { last.t.timeIntervalSince($0.t) <= 20 }
        guard let first = recent.first else { return nil }
        let seconds = last.t.timeIntervalSince(first.t)
        let meters = recent.meters
        guard seconds >= 8, meters > 5 else { return nil }
        return seconds / meters * metersPerMile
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
        let wasOnRoute = progress.joinedAt != nil
        progress.update(location)
        if !wasOnRoute, progress.joinedAt != nil {
            traveledAtJoin = traveledMeters
            approach = nil
        }
        if progress.isHeadingToStart {
            followApproach(location)
        } else {
            feetToNextStep = progress.metersToNextStep.map { $0 * feetPerMeter }
            finishIfDone(location)
        }
    }

    /// Follows walking directions to the route's start, asking Apple again if you go another way.
    /// Apple limits how often directions can be requested, so at most one request every 15 seconds.
    private func followApproach(_ location: CLLocation) {
        approach?.progress.update(location)
        if let p = approach?.progress, p.isOffRoute || p.isHeadingToStart { approach = nil }  // left the directions
        feetToNextStep = approach?.progress.metersToNextStep.map { $0 * feetPerMeter }
        guard approach == nil, Date.now.timeIntervalSince(lastApproachRequest) > 15,
              let start = route.path.first else { return }
        lastApproachRequest = .now
        Task {
            let way = await walkingDirections(through: [location.coordinate, start.coordinate], finish: "Start of the route")
            guard progress.isHeadingToStart, !way.path.isEmpty else { return }
            let r = Route(name: "", distanceMi: way.meters / metersPerMile, elevationGainFt: nil,
                          path: way.path, waypoints: [], steps: way.steps)
            var p = RouteProgress(route: r)
            if let here = track.last { p.update(here.location) }
            approach = (r, p)
            feetToNextStep = p.metersToNextStep.map { $0 * feetPerMeter }
        }
    }

    /// Stops tracking once you're back at the end of the route. You must have actually covered
    /// most of the route's distance, AND either passed every turn or be standing near the end
    /// (in case a turn was missed by cutting a corner). Requiring both means one bad GPS fix near
    /// the start (which is also the end) can't finish the run early.
    private func finishIfDone(_ location: CLLocation) {
        guard let end = route.path.last, let joinedAt = progress.joinedAt else { return }
        let nearEnd = location.distance(from: CLLocation(latitude: end.lat, longitude: end.lng)) < 30
        let passedAllTurns = !route.steps.isEmpty && currentStep == nil
        // Measured from where you joined the route, so starting midway can still finish.
        let remaining = progress.totalMeters - joinedAt
        let coveredMost = traveledMeters - traveledAtJoin >= remaining * 0.75
        if coveredMost && (passedAllTurns || nearEnd) {
            isFinished = true
            stop()
        }
    }
}

/// Where you are along the route, in meters from its start.
/// ponytail: no rerouting mid-run; off the route, it waits for you to come back.
struct RouteProgress {
    private(set) var meters = 0.0
    private(set) var joinedAt: Double?  // where on the route this run began (0 unless you started midway)
    private(set) var isOffRoute = false
    private(set) var isHeadingToStart = false  // began off the route, so it only joins at the start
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
        guard joinedAt != nil, !isOffRoute, stepMeters.indices.contains(stepIndex) else { return nil }
        return max(0, stepMeters[stepIndex] - meters)
    }

    mutating func update(_ location: CLLocation) {
        guard let start = path.first else { return }
        if joinedAt == nil {
            // At the start, begin at the beginning (on a loop the start is also the end, and matching
            // the end would mean "already finished"). Already on the route: join there, as if you'd run
            // it from the start. Anywhere else: head to the start, and join only once you reach it.
            if location.distance(from: start) <= 50 {
                join(at: 0, location)
            } else if !isHeadingToStart, let match = resync(location) {
                join(at: match, location)
            } else {
                isHeadingToStart = true
                return
            }
        }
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

    private mutating func join(at m: Double, _ location: CLLocation) {
        joinedAt = m
        isHeadingToStart = false
        onRoute(at: m, location)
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

