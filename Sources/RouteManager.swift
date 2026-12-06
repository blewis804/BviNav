import Foundation
import CoreLocation
import MapKit
import Speech
import AVFoundation

/// Voice destination entry, Apple-Maps-style walking guidance, off-route rerouting and
/// social "blocked path" rerouting.
///
/// Spoken output goes through `GuidanceSpeaker.shared` so it never overlaps hazard cues.
final class RouteManager: NSObject, ObservableObject, CLLocationManagerDelegate {

    // MARK: Published state (UI)
    @Published var currentInstruction: String = "Navigation ready. Tap Set Destination."
    @Published var isListening: Bool = false
    @Published var spokenText: String = ""
    @Published var userSpeed: Double = 0.0
    @Published var totalDistanceTraveled: Double = 0.0
    @Published var isNavigating: Bool = false
    @Published var destinationName: String = ""

    // MARK: Tunables
    /// false = phone microphone (default, does not touch Bluetooth HFP); true = route input through the
    /// glasses' microphone. Test with the glasses before enabling.
    private let useGlassesMicrophone = false
    private let farAnnouncementMeters: Double = 120.0      // ~400 ft: "In 300 feet, turn left..."
    private let nearAnnouncementMeters: Double = 25.0      // ~80 ft: "Turn left onto ..."
    private let stepPassedMeters: Double = 8.0
    private let arrivalMeters: Double = 20.0
    private let offRouteMinMeters: Double = 35.0           // never reroute for less than this
    private let offRouteFixesRequired: Int = 3
    private let offRouteSecondsRequired: TimeInterval = 6.0
    private let rerouteCooldownSeconds: TimeInterval = 15.0
    private let blockedZoneLifetimeSeconds: TimeInterval = 30 * 60
    private let blockedZoneAvoidMeters: Double = 25.0
    private let silenceCommitSeconds: TimeInterval = 1.6
    private let maxListenSeconds: TimeInterval = 12.0

    // MARK: Location
    private let locationManager = CLLocationManager()
    private var lastLocation: CLLocation?
    private var lastCourse: (degrees: Double, at: Date)?

    // MARK: Speech recognition
    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()
    private var silenceWork: DispatchWorkItem?
    private var maxListenWork: DispatchWorkItem?

    // MARK: Active route
    private struct NavStep {
        let instruction: String
        let startIndex: Int          // index into navPoints where this maneuver happens
    }
    private var navPoints: [CLLocationCoordinate2D] = []
    private var navCum: [Double] = []            // cumulative meters at each point
    private var navSteps: [NavStep] = []
    private var nextStepIdx: Int = 0
    private var announcedFar = false
    private var announcedNear = false
    private var destinationItem: MKMapItem?

    // MARK: Rerouting state
    private var offRouteCount = 0
    private var offRouteSince: Date?
    private var lastRerouteAt: Date = .distantPast
    private var isRerouting = false
    private var blockedZones: [(coordinate: CLLocationCoordinate2D, expires: Date)] = []

    // MARK: - Init

    override init() {
        super.init()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        locationManager.distanceFilter = 1.0
        locationManager.activityType = .fitness
        locationManager.allowsBackgroundLocationUpdates = true
        locationManager.pausesLocationUpdatesAutomatically = false
        locationManager.requestAlwaysAuthorization()
        locationManager.startUpdatingLocation()
    }

    // MARK: - Location updates

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let latest = locations.last, latest.horizontalAccuracy >= 0, latest.horizontalAccuracy < 20.0 else { return }

        var calculatedSpeed = max(0.0, latest.speed)

        if let previous = lastLocation {
            let deltaDistance = latest.distance(from: previous)
            let deltaTime = latest.timestamp.timeIntervalSince(previous.timestamp)

            // Filter realistic pedestrian steps (reject GPS teleports > 8 m/s)
            if deltaDistance > 0.4 && deltaDistance < 15.0 && deltaTime > 0.2 {
                totalDistanceTraveled += deltaDistance
                if latest.speed < 0 {
                    calculatedSpeed = deltaDistance / deltaTime
                }
            }
        }

        self.lastLocation = latest
        self.userSpeed = calculatedSpeed
        if latest.course >= 0 && calculatedSpeed > 0.6 {
            lastCourse = (latest.course, Date())
        }

        // Push actual ground speed and distance to the logger
        VectorFieldLogger.shared.updateUserMovement(speed: calculatedSpeed, distance: totalDistanceTraveled)

        if isNavigating {
            evaluateNavigation(latest)
        }
    }

    // MARK: - Destination entry (button -> prompt -> beep -> listen)

    /// Kept for compatibility with the original API.
    func manualStartDestinationQuery() {
        beginDestinationQuery()
    }

    func beginDestinationQuery() {
        guard !isListening else { return }
        currentInstruction = "Checking microphone permissions..."
        requestVoicePermissions { [weak self] granted in
            guard let self = self else { return }
            guard granted else {
                self.currentInstruction = "Mic/Speech permission denied in Settings."
                GuidanceSpeaker.shared.say("Microphone and speech recognition permission are needed to set a destination.", priority: .status)
                return
            }

            self.currentInstruction = "Where would you like to go?"
            var didStartListening = false
            let startOnce = { [weak self] in
                guard let self = self, !didStartListening else { return }
                didStartListening = true
                self.beginListeningAfterBeep()
            }

            GuidanceSpeaker.shared.say("Where would you like to go?", priority: .status) {
                startOnce()
            }

            // Fallback: if Bluetooth/glasses audio delays AVSpeechSynthesizer didFinish, start listening anyway
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                startOnce()
            }
        }
    }

    private func requestVoicePermissions(_ done: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            guard status == .authorized else {
                DispatchQueue.main.async { done(false) }
                return
            }
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                DispatchQueue.main.async { done(granted) }
            }
        }
    }

    private func beginListeningAfterBeep() {
        let speaker = GuidanceSpeaker.shared
        speaker.suspendSessionChanges = true

        let session = AVAudioSession.sharedInstance()
        var options: AVAudioSession.CategoryOptions = [.duckOthers, .defaultToSpeaker, .allowBluetoothA2DP]
        if useGlassesMicrophone { options.insert(.allowBluetooth) }
        do {
            try session.setCategory(.playAndRecord, mode: .measurement, options: options)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            print("Audio session error: \(error)")
            speaker.suspendSessionChanges = false
            speaker.say("I couldn't start the microphone.", priority: .status)
            return
        }

        speaker.playBeep { [weak self] in
            self?.startVoiceRecognition()
        }
    }

    private func startVoiceRecognition() {
        recognitionTask?.cancel()
        recognitionTask = nil

        recognitionRequest = SFSpeechAudioBufferRecognitionRequest()
        guard let request = recognitionRequest else {
            GuidanceSpeaker.shared.suspendSessionChanges = false
            return
        }
        request.shouldReportPartialResults = true

        let inputNode = audioEngine.inputNode
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        inputNode.removeTap(onBus: 0)
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            print("Audio engine error: \(error)")
            GuidanceSpeaker.shared.suspendSessionChanges = false
            GuidanceSpeaker.shared.restorePlaybackSession()
            return
        }

        isListening = true
        spokenText = ""
        currentInstruction = "Listening for destination..."

        // Hard stop so the microphone never stays open.
        let maxWork = DispatchWorkItem { [weak self] in self?.finishListening() }
        maxListenWork = maxWork
        DispatchQueue.main.asyncAfter(deadline: .now() + maxListenSeconds, execute: maxWork)

        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self = self, self.isListening else { return }
                if let result = result {
                    self.spokenText = result.bestTranscription.formattedString
                    self.scheduleSilenceCommit()
                    if result.isFinal { self.finishListening() }
                }
                if error != nil { self.finishListening() }
            }
        }
    }

    /// Finish when the person stops talking (no new words for `silenceCommitSeconds`).
    private func scheduleSilenceCommit() {
        silenceWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.finishListening() }
        silenceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + silenceCommitSeconds, execute: work)
    }

    private func finishListening() {
        guard isListening else { return }
        isListening = false
        silenceWork?.cancel()
        maxListenWork?.cancel()

        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        let speaker = GuidanceSpeaker.shared
        speaker.suspendSessionChanges = false
        speaker.restorePlaybackSession()

        let query = spokenText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            currentInstruction = "Didn't catch that. Tap Set Destination to try again."
            speaker.say("I didn't catch that. Tap Set Destination to try again.", priority: .status)
            return
        }

        currentInstruction = "Searching for \(query)..."
        speaker.say("Searching for \(query).", priority: .status)
        searchAndStartRoute(query: query)
    }

    // MARK: - Search + initial route

    private func searchAndStartRoute(query: String) {
        guard let current = lastLocation else {
            GuidanceSpeaker.shared.say("Unable to get your location yet. Please try again in a moment.", priority: .status)
            return
        }

        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        request.region = MKCoordinateRegion(center: current.coordinate, latitudinalMeters: 8000, longitudinalMeters: 8000)

        MKLocalSearch(request: request).start { [weak self] response, _ in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard let item = response?.mapItems.first else {
                    self.currentInstruction = "Could not find \(query)."
                    GuidanceSpeaker.shared.say("I could not find \(query). Tap Set Destination to try again.", priority: .status)
                    return
                }
                self.destinationItem = item
                self.destinationName = item.name ?? query
                self.blockedZones.removeAll()
                self.findRoutes(from: current.coordinate, to: item, avoiding: []) { routes, _ in
                    guard let routes = routes, !routes.isEmpty else {
                        self.currentInstruction = "No walking route found."
                        GuidanceSpeaker.shared.say("I could not find a walking route to \(self.destinationName).", priority: .status)
                        return
                    }
                    self.applyRoutes(routes, isNewRoute: false)
                }
            }
        }
    }

    // MARK: - Route computation

    private func directions(from: CLLocationCoordinate2D, to destination: MKMapItem, alternates: Bool, _ done: @escaping ([MKRoute]) -> Void) {
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: from))
        request.destination = destination
        request.transportType = .walking
        request.requestsAlternateRoutes = alternates
        MKDirections(request: request).calculate { response, _ in
            DispatchQueue.main.async { done(response?.routes ?? []) }
        }
    }

    /// Finds a walking route. With blocked `zones`, prefers an Apple Maps alternate that stays clear of
    /// them, then falls back to detouring through a waypoint offset from the blockage.
    /// Completion gives (routes, avoidedAllZones).
    private func findRoutes(from: CLLocationCoordinate2D, to destination: MKMapItem, avoiding zones: [CLLocationCoordinate2D],
                            completion: @escaping ([MKRoute]?, Bool) -> Void) {
        directions(from: from, to: destination, alternates: true) { [weak self] direct in
            guard let self = self else { return }
            if zones.isEmpty {
                completion(direct.first.map { [$0] }, true)
                return
            }
            if let clear = direct.first(where: { self.routeAvoids($0, zones: zones) }) {
                completion([clear], true)
                return
            }

            // No alternate avoids the blockage: try waypoints beside it (perpendicular to the approach).
            let zone = zones[0]
            let approachBearing = Self.bearing(from: from, to: zone)
            let offsets: [(Double, Double)] = [(90, 70), (-90, 70), (90, 130), (-90, 130)]
            let waypoints = offsets.map { Self.offset(zone, bearingDegrees: approachBearing + $0.0, meters: $0.1) }

            var results: [(routes: [MKRoute], length: Double)] = []
            let group = DispatchGroup()
            for waypoint in waypoints {
                group.enter()
                let waypointItem = MKMapItem(placemark: MKPlacemark(coordinate: waypoint))
                self.directions(from: from, to: waypointItem, alternates: false) { leg1 in
                    guard let r1 = leg1.first, self.routeAvoids(r1, zones: zones) else {
                        group.leave()
                        return
                    }
                    self.directions(from: waypoint, to: destination, alternates: false) { leg2 in
                        if let r2 = leg2.first, self.routeAvoids(r2, zones: zones) {
                            results.append(([r1, r2], r1.distance + r2.distance))
                        }
                        group.leave()
                    }
                }
            }
            group.notify(queue: .main) {
                if let best = results.min(by: { $0.length < $1.length }) {
                    completion(best.routes, true)
                } else {
                    completion(direct.first.map { [$0] }, false)
                }
            }
        }
    }

    private func routeAvoids(_ route: MKRoute, zones: [CLLocationCoordinate2D]) -> Bool {
        let path = Self.coordinates(of: route.polyline)
        for zone in zones where Self.distance(from: zone, toPath: path) < blockedZoneAvoidMeters {
            return false
        }
        return true
    }

    private func activeBlockedZones() -> [CLLocationCoordinate2D] {
        let now = Date()
        blockedZones.removeAll { $0.expires <= now }
        return blockedZones.map { $0.coordinate }
    }

    // MARK: - Applying a route

    /// Concatenates one or more MKRoutes into a single plan and starts guidance.
    private func applyRoutes(_ routes: [MKRoute], isNewRoute: Bool) {
        var points: [CLLocationCoordinate2D] = []
        var steps: [NavStep] = []
        var totalSeconds: TimeInterval = 0

        for (routeIndex, route) in routes.enumerated() {
            totalSeconds += route.expectedTravelTime
            for (stepIndex, step) in route.steps.enumerated() {
                var coords = Self.coordinates(of: step.polyline)
                guard !coords.isEmpty else { continue }

                var startIndex = points.count
                if let last = points.last, Self.distance(from: last, to: coords[0]) < 2.0 {
                    coords.removeFirst()
                    startIndex = max(0, points.count - 1)
                }
                points.append(contentsOf: coords)

                var text = step.instructions.trimmingCharacters(in: .whitespacesAndNewlines)
                // A detour is two legs joined at a waypoint: drop leg 2's "start" and leg 1's "arrive".
                if routeIndex > 0 && stepIndex == 0 { text = "" }
                if routeIndex < routes.count - 1 && stepIndex == route.steps.count - 1 {
                    let lower = text.lowercased()
                    if lower.contains("destination") || lower.contains("arrive") { text = "" }
                }
                if !text.isEmpty {
                    steps.append(NavStep(instruction: text, startIndex: startIndex))
                }
            }
        }

        guard points.count >= 2 else {
            GuidanceSpeaker.shared.say("I couldn't build a route.", priority: .status)
            return
        }

        var cumulative: [Double] = [0.0]
        for i in 1..<points.count {
            let a = CLLocation(latitude: points[i - 1].latitude, longitude: points[i - 1].longitude)
            let b = CLLocation(latitude: points[i].latitude, longitude: points[i].longitude)
            cumulative.append(cumulative[i - 1] + a.distance(from: b))
        }

        navPoints = points
        navCum = cumulative
        navSteps = steps
        nextStepIdx = 0
        announcedFar = false
        announcedNear = false
        offRouteCount = 0
        offRouteSince = nil
        isNavigating = true

        let total = cumulative.last ?? 0
        let minutes = max(1, Int((totalSeconds / 60.0).rounded()))
        let speaker = GuidanceSpeaker.shared
        let header = isNewRoute
            ? "New route. \(formatDistance(total)) to go."
            : "Starting route to \(destinationName). \(formatDistance(total)), about \(minutes) minute\(minutes == 1 ? "" : "s")."
        speaker.say(header, priority: .navigation)

        if let first = steps.first {
            let distanceToFirst = cumulative[min(first.startIndex, cumulative.count - 1)]
            if distanceToFirst <= 15.0 {
                // Departure instruction ("Head north on ...") is spoken right away.
                currentInstruction = first.instruction
                speaker.say(first.instruction, priority: .navigation)
                nextStepIdx = 1
                if steps.count > 1 {
                    let second = steps[1]
                    let d = cumulative[min(second.startIndex, cumulative.count - 1)]
                    if d > farAnnouncementMeters {
                        speaker.say("Then in \(formatDistance(d)), \(Self.lowercasedFirst(second.instruction)).", priority: .navigation)
                        announcedFar = true
                    }
                }
            } else {
                currentInstruction = first.instruction
                if distanceToFirst > farAnnouncementMeters {
                    speaker.say("Continue for \(formatDistance(distanceToFirst)), then \(Self.lowercasedFirst(first.instruction)).", priority: .navigation)
                    announcedFar = true
                }
            }
        } else {
            currentInstruction = "Follow the route to \(destinationName)."
        }
    }

    // MARK: - Guidance loop (progress, step announcements, arrival, off-route)

    private func evaluateNavigation(_ location: CLLocation) {
        guard isNavigating, navPoints.count >= 2, let projection = project(location) else { return }
        let alongRoute = projection.along
        let totalLength = navCum.last ?? 0

        // Arrival
        if let destination = destinationItem?.placemark.coordinate,
           (Self.distance(from: location.coordinate, to: destination) < arrivalMeters || alongRoute >= totalLength - arrivalMeters) {
            let name = destinationName
            clearNavigation()
            currentInstruction = "You have arrived at \(name)."
            GuidanceSpeaker.shared.say("You have arrived at \(name).", priority: .navigation)
            return
        }

        // Off-route: debounced (several fixes over several seconds, while actually moving),
        // then reroute from the current position instead of telling the person to turn around.
        let threshold = max(offRouteMinMeters, max(location.horizontalAccuracy, 5.0) * 2.5)
        if projection.distanceOff > threshold {
            if offRouteSince == nil {
                offRouteSince = Date()
                offRouteCount = 0
            }
            offRouteCount += 1
            let offFor = Date().timeIntervalSince(offRouteSince ?? Date())
            if offRouteCount >= offRouteFixesRequired,
               offFor >= offRouteSecondsRequired,
               userSpeed > 0.4,
               !isRerouting,
               Date().timeIntervalSince(lastRerouteAt) > rerouteCooldownSeconds {
                reroute(blockedReason: nil)
            }
            return   // no step announcements while off the route
        } else {
            offRouteSince = nil
            offRouteCount = 0
        }

        // Advance past maneuvers we have reached.
        while nextStepIdx < navSteps.count,
              alongRoute >= navCum[min(navSteps[nextStepIdx].startIndex, navCum.count - 1)] - stepPassedMeters {
            nextStepIdx += 1
            announcedFar = false
            announcedNear = false
        }

        guard nextStepIdx < navSteps.count else { return }
        let step = navSteps[nextStepIdx]
        let distanceToManeuver = navCum[min(step.startIndex, navCum.count - 1)] - alongRoute

        if !announcedNear && distanceToManeuver <= nearAnnouncementMeters {
            announcedNear = true
            announcedFar = true
            currentInstruction = step.instruction
            GuidanceSpeaker.shared.say(step.instruction, priority: .navigation)
        } else if !announcedFar && distanceToManeuver <= farAnnouncementMeters {
            announcedFar = true
            currentInstruction = "In \(formatDistance(distanceToManeuver)), \(Self.lowercasedFirst(step.instruction))"
            GuidanceSpeaker.shared.say("In \(formatDistance(distanceToManeuver)), \(Self.lowercasedFirst(step.instruction)).", priority: .navigation)
        }
    }

    /// Recompute from the current position. `blockedReason` is non-nil for social blocked-path reroutes.
    private func reroute(blockedReason: String?) {
        guard let destination = destinationItem, let location = lastLocation, !isRerouting else { return }
        isRerouting = true
        lastRerouteAt = Date()
        offRouteSince = nil
        offRouteCount = 0

        let speaker = GuidanceSpeaker.shared
        if blockedReason != nil {
            currentInstruction = "Path blocked ahead. Finding another route..."
            speaker.say("Finding another route.", priority: .navigation)
        } else {
            currentInstruction = "Rerouting..."
            speaker.say("Rerouting.", priority: .navigation)
        }

        let zones = activeBlockedZones()
        findRoutes(from: location.coordinate, to: destination, avoiding: zones) { [weak self] routes, avoided in
            guard let self = self else { return }
            self.isRerouting = false
            guard let routes = routes, !routes.isEmpty else {
                GuidanceSpeaker.shared.say("I couldn't find another route. Continuing on the current route.", priority: .navigation)
                return
            }
            if !zones.isEmpty && !avoided {
                GuidanceSpeaker.shared.say("I couldn't find a route that avoids the blocked area.", priority: .navigation)
            }
            self.applyRoutes(routes, isNewRoute: true)
        }
    }

    // MARK: - Social blocked-path hook (called by NavigationArbiter via ContentView)

    /// `xMeters` is to the wearer's right, `yMeters` ahead of the wearer (the blocked spot).
    func handleBlockedPath(xMeters: Double, yMeters: Double, reason: String) {
        guard isNavigating, let location = lastLocation else { return }

        let heading: Double
        if let course = lastCourse, Date().timeIntervalSince(course.at) < 10.0 {
            heading = course.degrees
        } else if let projection = project(location) {
            heading = projection.bearing
        } else {
            return
        }

        let ahead = Self.offset(location.coordinate, bearingDegrees: heading, meters: yMeters)
        let point = Self.offset(ahead, bearingDegrees: heading + 90.0, meters: xMeters)

        // Only matters if the blockage is actually on (or very near) the route we are following.
        guard Self.distance(from: point, toPath: navPoints) < 40.0 else { return }

        let now = Date()
        if blockedZones.contains(where: { $0.expires > now && Self.distance(from: $0.coordinate, to: point) < 20.0 }) { return }
        blockedZones.append((coordinate: point, expires: now.addingTimeInterval(blockedZoneLifetimeSeconds)))
        reroute(blockedReason: reason)
    }

    // MARK: - Cancel / cleanup

    /// Stops guidance and any open microphone (used by "Stop Live Cam").
    func cancelNavigation() {
        if isListening {
            isListening = false
            silenceWork?.cancel()
            maxListenWork?.cancel()
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
            recognitionRequest?.endAudio()
            recognitionRequest = nil
            recognitionTask?.cancel()
            recognitionTask = nil
            GuidanceSpeaker.shared.suspendSessionChanges = false
            GuidanceSpeaker.shared.restorePlaybackSession()
        }
        clearNavigation()
        blockedZones.removeAll()
        destinationItem = nil
        destinationName = ""
        currentInstruction = "Navigation ready. Tap Set Destination."
    }

    private func clearNavigation() {
        isNavigating = false
        navPoints = []
        navCum = []
        navSteps = []
        nextStepIdx = 0
        announcedFar = false
        announcedNear = false
        offRouteCount = 0
        offRouteSince = nil
        isRerouting = false
    }

    // MARK: - Geometry helpers

    /// Nearest point on the route to `location`: distance off the route, distance along it, and local bearing.
    private func project(_ location: CLLocation) -> (distanceOff: Double, along: Double, bearing: Double)? {
        guard navPoints.count >= 2, navCum.count == navPoints.count else { return nil }
        let lat0 = location.coordinate.latitude
        let lon0 = location.coordinate.longitude
        let metersPerLon = 111_320.0 * cos(lat0 * Double.pi / 180.0)
        let metersPerLat = 110_540.0

        func local(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
            return ((c.longitude - lon0) * metersPerLon, (c.latitude - lat0) * metersPerLat)
        }

        var bestDistance = Double.greatestFiniteMagnitude
        var bestAlong = 0.0
        var bestBearing = 0.0
        var previous = local(navPoints[0])

        for i in 1..<navPoints.count {
            let current = local(navPoints[i])
            let dx = current.x - previous.x
            let dy = current.y - previous.y
            let lengthSquared = dx * dx + dy * dy
            var t = 0.0
            if lengthSquared > 1e-6 {
                t = max(0.0, min(1.0, ((0.0 - previous.x) * dx + (0.0 - previous.y) * dy) / lengthSquared))
            }
            let px = previous.x + t * dx
            let py = previous.y + t * dy
            let d = hypot(px, py)
            if d < bestDistance {
                bestDistance = d
                bestAlong = navCum[i - 1] + t * (navCum[i] - navCum[i - 1])
                bestBearing = atan2(dx, dy) * 180.0 / Double.pi
            }
            previous = current
        }

        let normalizedBearing = (bestBearing + 360.0).truncatingRemainder(dividingBy: 360.0)
        return (bestDistance, bestAlong, normalizedBearing)
    }

    private static func coordinates(of polyline: MKPolyline) -> [CLLocationCoordinate2D] {
        let count = polyline.pointCount
        guard count > 0 else { return [] }
        var coords = [CLLocationCoordinate2D](repeating: CLLocationCoordinate2D(latitude: 0, longitude: 0), count: count)
        polyline.getCoordinates(&coords, range: NSRange(location: 0, length: count))
        return coords
    }

    private static func distance(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        return CLLocation(latitude: a.latitude, longitude: a.longitude)
            .distance(from: CLLocation(latitude: b.latitude, longitude: b.longitude))
    }

    /// Shortest distance from a point to a polyline (segment-based, so long straight legs are handled).
    private static func distance(from point: CLLocationCoordinate2D, toPath path: [CLLocationCoordinate2D]) -> Double {
        guard path.count >= 2 else {
            return path.first.map { distance(from: point, to: $0) } ?? Double.greatestFiniteMagnitude
        }
        let metersPerLon = 111_320.0 * cos(point.latitude * Double.pi / 180.0)
        let metersPerLat = 110_540.0
        func local(_ c: CLLocationCoordinate2D) -> (x: Double, y: Double) {
            return ((c.longitude - point.longitude) * metersPerLon, (c.latitude - point.latitude) * metersPerLat)
        }
        var best = Double.greatestFiniteMagnitude
        var previous = local(path[0])
        for i in 1..<path.count {
            let current = local(path[i])
            let dx = current.x - previous.x
            let dy = current.y - previous.y
            let lengthSquared = dx * dx + dy * dy
            var t = 0.0
            if lengthSquared > 1e-6 {
                t = max(0.0, min(1.0, ((0.0 - previous.x) * dx + (0.0 - previous.y) * dy) / lengthSquared))
            }
            best = min(best, hypot(previous.x + t * dx, previous.y + t * dy))
            previous = current
        }
        return best
    }

    private static func bearing(from a: CLLocationCoordinate2D, to b: CLLocationCoordinate2D) -> Double {
        let metersPerLon = 111_320.0 * cos(a.latitude * Double.pi / 180.0)
        let dx = (b.longitude - a.longitude) * metersPerLon
        let dy = (b.latitude - a.latitude) * 110_540.0
        return (atan2(dx, dy) * 180.0 / Double.pi + 360.0).truncatingRemainder(dividingBy: 360.0)
    }

    private static func offset(_ origin: CLLocationCoordinate2D, bearingDegrees: Double, meters: Double) -> CLLocationCoordinate2D {
        let radians = bearingDegrees * Double.pi / 180.0
        let dLat = (meters * cos(radians)) / 110_540.0
        let dLon = (meters * sin(radians)) / (111_320.0 * cos(origin.latitude * Double.pi / 180.0))
        return CLLocationCoordinate2D(latitude: origin.latitude + dLat, longitude: origin.longitude + dLon)
    }

    // MARK: - Spoken formatting (Apple-Maps style: feet in the US, meters elsewhere)

    private func formatDistance(_ meters: Double) -> String {
        if Locale.current.measurementSystem == .us {
            let feet = meters * 3.28084
            if feet < 1000.0 {
                let rounded = max(50, Int((feet / 50.0).rounded()) * 50)
                return "\(rounded) feet"
            }
            let miles = meters / 1609.344
            return String(format: "%.1f miles", miles)
        } else {
            if meters < 1000.0 {
                let rounded = max(10, Int((meters / 10.0).rounded()) * 10)
                return "\(rounded) meters"
            }
            return String(format: "%.1f kilometers", meters / 1000.0)
        }
    }

    private static func lowercasedFirst(_ text: String) -> String {
        guard let first = text.first else { return text }
        return first.lowercased() + text.dropFirst()
    }
}
