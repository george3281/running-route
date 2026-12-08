import MapKit
import SwiftUI


/// Manual route planning: tap the map to add points.
struct PlanRouteView: View {
    @State private var route = Route(name: "", distanceMi: 0, elevationGainFt: nil, path: [], waypoints: [], steps: [])
    @State private var camera = MapCameraPosition.automatic
    @State private var isRunning = false
    @State private var isLoading = true  // shows the logo until your location is found
    @State private var isRouting = false
    @State private var drag = DragState()
    @State private var landedIndex: Int?  // point that was just dropped, for its little bounce
    @AppStorage(lastPaceKey) private var lastPace = defaultPace  // seconds per mile, from your last run
    @State private var elevationTask: Task<Void, Never>?  // the latest elevation lookup, so an older one can be cancelled

    var body: some View {
            VStack(alignment: .leading, spacing: 12) {
                ScreenTitle(route.name.isEmpty ? "Plan route" : route.name)
                map
                startRow
            }
            .padding(.horizontal, 24)
        .tint(.primary)
        // The system bar can't left-align a small title, so it's hidden and ScreenTitle takes its place.
        .toolbar(.hidden, for: .navigationBar)

        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 20) {
                StatsRow(stats: [
                    Stat(label: "Distance", value: route.distanceMi.formatted(.number.precision(.fractionLength(1))), unit: "mi"),
                    Stat(label: "Est. time", value: "\(Int(route.distanceMi * lastPace / 60))", unit: "min at \(clock(lastPace)) / mi"),
                    Stat(label: "Elevation", value: route.elevationGainFt.map { "+\(Int($0))" } ?? "–", unit: "ft gained"),
                ], showsDividers: false)
                Button { isRunning = true } label: {
                    Label("Start run", systemImage: "arrow.right")
                        .font(.title3.weight(.medium))
                        .frame(maxWidth: .infinity, minHeight: 60)
                }
                // Greyed out until there's a route, i.e. at least one point placed on the map.
                .foregroundStyle(route.path.isEmpty ? Color(.systemGray) : .paper)
                .background(route.path.isEmpty ? Color(.systemGray5) : .ink, in: .rect(cornerRadius: 10))
                .disabled(route.path.isEmpty)
            }
            .padding(.horizontal, 24)
            .padding(.top, 12)
            .background(Color.paper)
        }
        .fullScreenCover(isPresented: $isRunning) { LiveRunView(route: route) }
        .task {
            guard route.waypoints.isEmpty else { return }
            await useCurrentLocationAsStart()
        }
        // Loading screen: the same logo, in the same spot, as the launch screen, so the two read
        // as one. It fades once your location is in and the map can center on it.
        .overlay {
            if isLoading {
                Color.paper
                    .overlay { Image("LaunchLogo") }
                    .ignoresSafeArea()
                    .transition(.opacity)
            }
        }
        .onChange(of: route.waypoints.isEmpty) { _, empty in
            if !empty { withAnimation(.easeOut(duration: 0.35)) { isLoading = false } }
        }
    }

    /// The start is always your current location.
    private var startRow: some View {
        HStack(spacing: 14) {
            // The black circle: always resets the start to where you are.
            Button { Task { await useCurrentLocationAsStart() } } label: {
                Image(systemName: "location").font(.subheadline)
                    .foregroundStyle(Color.paper)
                    .frame(width: 36, height: 36)
                    .background(Color.ink, in: .circle)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(route.waypoints.first?.title ?? "Locating…")
                    .font(.body.weight(.medium))
                if let start = route.waypoints.first {
                    Text(start.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    private func useCurrentLocationAsStart() async {
        let here = await Location.current()
        camera = .region(MKCoordinateRegion(center: here, latitudinalMeters: 2000, longitudinalMeters: 2000))
        // Coordinates show right away; the street address replaces them once it's looked up.
        let start = Waypoint(label: nil, title: "Current location",
                             subtitle: "\(here.latitude.formatted(.number.precision(.fractionLength(5)))), \(here.longitude.formatted(.number.precision(.fractionLength(5))))",
                             lat: here.latitude, lng: here.longitude)
        if let old = route.waypoints.first {
            // Only reroute if you've actually moved; GPS jitter shouldn't redraw the route.
            let moved = CLLocation(latitude: old.lat, longitude: old.lng)
                .distance(from: CLLocation(latitude: here.latitude, longitude: here.longitude))
            guard moved > 20 else { return }
            route.waypoints[0] = start
        } else {
            route.waypoints = [start]
        }
        Task {
            if let address = await address(of: here), route.waypoints.first?.lat == here.latitude {
                route.waypoints[0].subtitle = address
            }
        }
        await reroute()
    }

    /// "123 W 72nd St" style address, or nil if it can't be looked up (e.g. offline).
    private func address(of c: CLLocationCoordinate2D) async -> String? {
        let place = try? await CLGeocoder()
            .reverseGeocodeLocation(CLLocation(latitude: c.latitude, longitude: c.longitude)).first
        guard let place else { return nil }
        let street = [place.subThoroughfare, place.thoroughfare].compactMap { $0 }.joined(separator: " ")
        return [street.isEmpty ? place.name : street, place.locality].compactMap { $0 }.joined(separator: ", ")
    }


    private var map: some View {
        MapReader { proxy in
            Map(position: $camera) {
                UserAnnotation()
                MapPolyline(coordinates: route.path.map(\.coordinate))
                    .stroke(Color.ink, style: StrokeStyle(lineWidth: 5, lineJoin: .round))
                ForEach(Array(route.waypoints.enumerated()), id: \.offset) { i, point in
                    Annotation("", coordinate: point.coordinate) {
                        Group {
                            if drag.index == i {
                                // While dragging, a small dot marks where the point came from.
                                Circle().fill(Color.ink).frame(width: 8, height: 8)
                            } else {
                                marker(for: point)
                            }
                        }
                            .scaleEffect(landedIndex == i ? 1.3 : 1)
                            // Invisible, larger tap target around the 28pt marker, so it's easy to hit.
                            .frame(width: 70, height: 70)
                            .contentShape(.circle)
                            .onTapGesture {}  // a tap on a point does nothing (and doesn't add one under it)
                            .gesture(moveGesture(for: i, proxy: proxy), including: i > 0 ? .all : .none)
                    }
                }
            }
            // The point being dragged is drawn by its own small view, so following the finger
            // only redraws the ring, never this screen or the map.
            .overlay {
                DragPin(drag: drag, letter: dragLabelPoint.label ?? "")
            }
            // Warm up the haptics up front so the first pick-up doesn't stall while they start.
            .onAppear {
                drag.pickupHaptic.prepare()
                drag.dropHaptic.prepare()
            }
            .onTapGesture { point in
                guard !isRouting, !isNearMarker(point, proxy: proxy) else { return }
                guard let c = proxy.convert(point, from: .local) else { return }
                route.waypoints.append(Waypoint(label: nil, title: "", subtitle: "", lat: c.latitude, lng: c.longitude))
                relabel()
                Task { await reroute() }
            }
        }
        .mapStyle(.standard(emphasis: .muted, pointsOfInterest: .excludingAll))
        .frame(maxHeight: .infinity)
        .clipShape(.rect(cornerRadius: 20))
        .overlay(alignment: .bottom) {
            if drag.index != nil {
                // While a point is being dragged: drop it here to delete it.
                Image(systemName: "trash")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(drag.overTrash ? Color.paper : .ink)
                    .frame(width: 30, height: 30)
                    .background(drag.overTrash ? Color.ink : .paper, in: .circle)
                    .scaleEffect(drag.overTrash ? 1.2 : 1)
                    .animation(.spring(duration: 0.2, bounce: 0.4), value: drag.overTrash)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { drag.trashFrame = $0 }
                    .padding(.bottom, 12)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
            } else {
                Group {
                    if route.waypoints.count > 1 {
                        Button("Clear") {
                            route.waypoints = Array(route.waypoints.prefix(1))
                            Task { await reroute() }
                        }
                    } else {
                        Label {
                            Text("Tap the map to add a point")
                        } icon: {
                            Image(systemName: "plus")
                        }
                    }
                }
                .font(.footnote)
                .padding(.horizontal, 14).padding(.vertical, 8)
                .background(Color.paper, in: .capsule)
                // Swallow taps on the pill and a margin around it, so a near-miss doesn't drop a point.
                .padding(12)
                .contentShape(.rect)
                .onTapGesture {}
            }
        }
        // A tick when a dragged point moves onto the trash.
        .sensoryFeedback(.selection, trigger: drag.overTrash) { _, over in over }
    }

    /// The point the drag ring shows above itself. Falls back to a stand-in "A" so the ring
    /// can be built (invisibly) before any drag happens.
    private var dragLabelPoint: Waypoint {
        if let i = drag.index ?? drag.lastIndex, route.waypoints.indices.contains(i) { return route.waypoints[i] }
        return Waypoint(label: "A", title: "", subtitle: "", lat: 0, lng: 0)
    }

    @ViewBuilder
    private func marker(for point: Waypoint) -> some View {
        if let label = point.label {
            Text(label).font(.caption.bold()).foregroundStyle(Color.paper)
                .frame(width: 28, height: 28).background(Color.ink, in: .circle)
        } else {
            Circle().fill(Color.paper).frame(width: 8, height: 8)
                .padding(7).background(Color.ink, in: .circle)
        }
    }

    /// Hold a marker briefly, then drag it. The route is recalculated when you let go.
    private func moveGesture(for i: Int, proxy: MapProxy) -> some Gesture {
        LongPressGesture(minimumDuration: 0.12)
            .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .global))
            .onChanged { value in
                // prepare() only keeps the haptics warm for a few seconds, so also do it on touch-down.
                if case .first(true) = value { drag.pickupHaptic.prepare() }
                guard case .second(true, let value?) = value else { return }
                drag.point = value.location  // never animated, so the pin sits exactly over the finger
                // Over the trash if either the finger or the floating pin touches it (with a little slack).
                let zone = drag.trashFrame.insetBy(dx: -16, dy: -16)
                let tip = DragState.tip(of: value.location)
                let pin = CGRect(x: tip.x - 15, y: tip.y - 36, width: 30, height: 36)  // the pin's 30 x 36pt shape
                let over = zone.contains(value.location) || zone.intersects(pin)
                if drag.overTrash != over { drag.overTrash = over }
                if drag.index != i {
                    drag.lastIndex = i
                    drag.pickupHaptic.impactOccurred()  // firm tap on pick-up
                    drag.dropHaptic.prepare()
                    withAnimation(.spring(duration: 0.25, bounce: 0.35)) { drag.index = i }
                }
            }
            .onEnded { _ in
                if drag.overTrash, route.waypoints.indices.contains(i) {
                    // Dropped on the trash: delete the point.
                    route.waypoints.remove(at: i)
                    relabel()
                    Task { await reroute() }
                // Otherwise move it. Only now touch the route, so the map and route line redraw once.
                } else if let point = drag.point, let c = proxy.convert(DragState.tip(of: point), from: .global),
                   route.waypoints.indices.contains(i) {
                    route.waypoints[i].lat = c.latitude
                    route.waypoints[i].lng = c.longitude
                    landedIndex = i
                    Task {
                        try? await Task.sleep(for: .milliseconds(30))
                        withAnimation(.spring(duration: 0.35, bounce: 0.5)) { landedIndex = nil }
                    }
                    Task { await reroute() }
                }
                if drag.index != nil {
                    drag.dropHaptic.impactOccurred()  // light tap on drop
                    drag.pickupHaptic.prepare()
                }
                if drag.overTrash {
                    // Deleted: the pin and trash can just vanish, no fade-out.
                    var t = Transaction()
                    t.disablesAnimations = true
                    withTransaction(t) {
                        drag.index = nil
                        drag.overTrash = false
                    }
                } else {
                    withAnimation(.easeOut(duration: 0.18)) { drag.index = nil }
                }
            }
    }

    // A tap on a marker shouldn't also add a new point underneath it.
    private func isNearMarker(_ point: CGPoint, proxy: MapProxy) -> Bool {
        route.waypoints.contains { wp in
            guard let p = proxy.convert(wp.coordinate, to: .local) else { return false }
            return hypot(p.x - point.x, p.y - point.y) < 35  // matches the markers' 65pt tap target
        }
    }

    /// Start keeps no label; the rest are A, B, C... in order.
    private func relabel() {
        for i in route.waypoints.indices.dropFirst() {
            let label = String(UnicodeScalar(UInt8(64 + min(i, 26))))
            route.waypoints[i].label = label
            route.waypoints[i].title = "Point \(label)"
        }
    }

    /// Manual routes are routed on the phone with Apple's walking directions, looping back to the start.
    private func reroute() async {
        elevationTask?.cancel()  // an older lookup is for a route that no longer exists
        guard route.waypoints.count > 1 else {
            route.path = []; route.steps = []
            withAnimation { route.distanceMi = 0; route.elevationGainFt = nil }
            return
        }
        isRouting = true
        defer { isRouting = false }
        let stops = (route.waypoints + [route.waypoints[0]]).map(\.coordinate)
        let (path, steps, meters) = await walkingDirections(through: stops, finish: "Back at the start")
        route.path = path
        route.steps = steps

        // The line updates now; the stats wait for the climb so all three change together.
        // If the Go server isn't running or fails, Elevation shows "–".
        elevationTask = Task {
            let gain = try? await API.elevation(of: path).gainFt
            guard !Task.isCancelled else { return }  // a newer route replaced this one
            withAnimation {
                route.distanceMi = meters / metersPerMile
                route.elevationGainFt = gain
            }
        }
    }

}


/// Apple's walking directions through `stops` in order. A leg Apple can't route is skipped.
/// The final arrival becomes an .arrive step named `finish`; other legs' start and arrival steps aren't turns.
func walkingDirections(through stops: [CLLocationCoordinate2D], finish: String) async -> (path: [PathPoint], steps: [Step], meters: Double) {
    var path: [PathPoint] = []
    var steps: [Step] = []
    var meters = 0.0
    var sinceLastTurn = 0.0  // meters walked since the last turn we kept
    let legCount = stops.count - 1
    for (legIndex, (a, b)) in zip(stops, stops.dropFirst()).enumerated() {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: a))
        request.destination = MKMapItem(placemark: MKPlacemark(coordinate: b))
        request.transportType = .walking
        request.requestsAlternateRoutes = true
        guard let options = try? await MKDirections(request: request).calculate().routes,
              let leg = leastRetracing(options, comparedTo: path) else { continue }
        meters += leg.distance
        path += leg.polyline.coordinates.map { PathPoint(lat: $0.latitude, lng: $0.longitude, eleFt: nil) }
        // Apple's steps: each one is the stretch you walk *up to* its maneuver, so the maneuver
        // is at the END of the step's line and step.distance is how far before it you are.
        // Every leg also starts with a 0 m "Start on …" step and ends with "Arrive at the
        // destination". Those aren't turns: drop them, except the very last arrival (back at
        // the start), which becomes the Finish.
        for (i, step) in leg.steps.enumerated() {
            sinceLastTurn += step.distance
            let isLegStart = i == 0
            let isArrival = i == leg.steps.count - 1
            let isFinish = isArrival && legIndex == legCount - 1
            guard !isLegStart, !isArrival || isFinish, !step.instructions.isEmpty,
                  let at = step.polyline.coordinates.last else { continue }
            steps.append(Step(turn: isFinish ? .arrive : Turn(instructions: step.instructions),
                              road: isFinish ? finish : road(from: step.instructions),
                              distanceFt: sinceLastTurn * feetPerMeter, lat: at.latitude, lng: at.longitude))
            sinceLastTurn = 0
        }
    }
    return (path, steps, meters)
}

/// Of Apple's route options for one leg, the one that reuses the fewest streets already on the
/// route, so a loop comes back a different way instead of going out and back. Detours more
/// than 30% longer than the shortest option don't count.
/// ponytail: Apple often returns just one walking option, so this helps sometimes, not always.
/// The Go route generator can avoid reused streets properly by penalizing them in its search.
private func leastRetracing(_ options: [MKRoute], comparedTo path: [PathPoint]) -> MKRoute? {
    guard let shortest = options.map(\.distance).min() else { return nil }
    let earlier = path.enumerated().filter { $0.offset % 3 == 0 }  // every 3rd point is plenty
        .map { CLLocation(latitude: $0.element.lat, longitude: $0.element.lng) }
    func reused(_ route: MKRoute) -> Double {
        guard !earlier.isEmpty else { return 0 }
        let points = route.polyline.coordinates.map { CLLocation(latitude: $0.latitude, longitude: $0.longitude) }
        let onEarlier = points.filter { p in earlier.contains { $0.distance(from: p) < 20 } }
        return Double(onEarlier.count) / Double(max(points.count, 1))
    }
    return options.filter { $0.distance <= shortest * 1.3 }
        .min { (reused($0), $0.distance) < (reused($1), $1.distance) }
}

// "Turn right onto Riverside Dr" -> "Riverside Dr"
private func road(from instructions: String) -> String {
    instructions.components(separatedBy: " onto ").last ?? instructions
}

private extension Turn {
    // ponytail: guesses the turn from Apple's English instruction text. The Go server returns real turn types.
    init(instructions: String) {
        let s = instructions.lowercased()
        self = s.contains("u-turn") || s.contains("turn around") ? .uturn
            : s.contains("left") ? .left : s.contains("right") ? .right : .straight
    }
}

private extension MKPolyline {
    var coordinates: [CLLocationCoordinate2D] {
        var coords = [CLLocationCoordinate2D](repeating: kCLLocationCoordinate2DInvalid, count: pointCount)
        getCoordinates(&coords, range: NSRange(location: 0, length: pointCount))
        return coords
    }
}

struct Stat: View {
    let label: String
    let value: String
    let unit: String

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label.uppercased()).font(.caption2).foregroundStyle(.secondary)
            Text(value).font(.system(size: 34)).monospacedDigit()
                .contentTransition(.numericText())  // digits roll when the value changes inside withAnimation
            Text(unit).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The title at the top of every screen: small, regular weight and left-aligned, in a strip the height of
/// a navigation bar.
struct ScreenTitle: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).font(.headline.weight(.regular))
            .padding(.leading, 8)  // sits in from the edge so it lines up with the map's rounded corner
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
    }
}

/// Shared by plan and live screens so stat columns sit in the same place on both.
struct StatsRow: View {
    let stats: [Stat]
    var showsDividers = true
    var fillsWidth = false  // true: columns split the width evenly instead of a fixed first column

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(stats.indices, id: \.self) { i in
                if i > 0 {
                    Divider().opacity(showsDividers ? 1 : 0).padding(.horizontal, 12)
                }
                // First column is fixed so the others start at the same x on every screen.
                stats[i].frame(width: i == 0 && !fillsWidth ? 96 : nil)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

#Preview {
    NavigationStack { PlanRouteView() }
}

/// Which point is being dragged and where the finger is. A class (not @State values) so that
/// only views that read `point` redraw while the finger moves.
@Observable
final class DragState {
    var index: Int?
    var lastIndex: Int?  // keeps the ring's label right while it animates away after a drop
    var point: CGPoint?  // finger position, screen coordinates
    var overTrash = false  // finger is over the trash can, so letting go deletes the point
    @ObservationIgnored var trashFrame = CGRect.null  // trash can's position on screen

    /// The pin floats this far above the finger; its tip is where the point lands.
    static let lift: CGFloat = 60
    static func tip(of finger: CGPoint) -> CGPoint { CGPoint(x: finger.x, y: finger.y - lift) }
    @ObservationIgnored let pickupHaptic = UIImpactFeedbackGenerator(style: .medium)
    @ObservationIgnored let dropHaptic = UIImpactFeedbackGenerator(style: .light)
}

/// While dragging, the point lifts above the finger as a pin (like Apple Maps). Its tip, marked
/// by a small shadow on the map, is exactly where the point will land, so nothing is under your finger.
private struct DragPin: View {
    let drag: DragState
    let letter: String

    // Always on screen, just invisible when idle, so the first drag doesn't pay to build it.
    var body: some View {
        let active = drag.index != nil
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let tip = DragState.tip(of: drag.point ?? CGPoint(x: -200, y: -200))
            let x = tip.x - origin.x, y = tip.y - origin.y
            ZStack {
                // The pin: one teardrop shape with the point's letter in its round head.
                ZStack(alignment: .top) {
                    PinShape().fill(Color.ink)
                    Text(letter).font(.caption.bold()).foregroundStyle(Color.paper)
                        .frame(width: 30, height: 30)
                }
                .frame(width: 30, height: 38)
                // Springs up out of the tip on pick-up, collapses back into it on drop.
                .scaleEffect(active ? (drag.overTrash ? 0.6 : 1) : 0.2, anchor: .bottom)
                .opacity(drag.overTrash ? 0 : 1)  // fades away over the trash, back if you move off it
                .animation(.spring(duration: 0.2), value: drag.overTrash)
                .position(x: x, y: y - 18)  // half the pin's 36pt height, so the tip sits on (x, y)
            }
            .opacity(active ? 1 : 0)
        }
        .allowsHitTesting(false)
    }
}

/// Classic map pin: a round head whose sides curve inward into a short neck and a rounded point
/// at the bottom center of the rect.
private struct PinShape: Shape {
    var bend = 0.2  // 0 = straight sides, higher = sides pinch in more

    func path(in r: CGRect) -> Path {
        let radius = r.width / 2
        let center = CGPoint(x: r.midX, y: r.minY + radius)
        let tip = CGPoint(x: r.midX, y: r.maxY)
        // Rounded point: the sides stop just above the tip and a small curve joins them,
        // with its lowest point exactly at the tip (where the point lands).
        let round: CGFloat = 1
        let tl = CGPoint(x: tip.x - round, y: tip.y - round), tr = CGPoint(x: tip.x + round, y: tip.y - round)
        // The sides leave the head where a straight line from the tip would just touch it.
        let side = acos(radius / (tip.y - center.y))
        let left = Double.pi / 2 + side, right = Double.pi / 2 - side
        func onHead(_ a: Double) -> CGPoint { CGPoint(x: center.x + radius * cos(a), y: center.y + radius * sin(a)) }
        let pl = onHead(left), pr = onHead(right)
        // Control points scale with the gap between head and tip, so the curve stays smooth
        // however short the point is.
        let pull = hypot(pl.x - tl.x, pl.y - tl.y) * (0.33 + bend)  // along the head's edge
        let lift = (tl.y - pl.y) * (0.33 + bend)  // straight up from the tip
        return Path { p in
            p.move(to: tl)
            p.addCurve(to: pl, control1: CGPoint(x: tl.x, y: tl.y - lift),
                       control2: CGPoint(x: pl.x + pull * sin(left), y: pl.y - pull * cos(left)))
            p.addArc(center: center, radius: radius, startAngle: .radians(left),
                     endAngle: .radians(right + 2 * .pi), clockwise: false)
            p.addCurve(to: tr, control1: CGPoint(x: pr.x - pull * sin(right), y: pr.y + pull * cos(right)),
                       control2: CGPoint(x: tr.x, y: tr.y - lift))
            p.addQuadCurve(to: tl, control: CGPoint(x: tip.x, y: tip.y + round))
            p.closeSubpath()
        }
    }
}
