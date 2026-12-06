import Foundation
import CoreML
@preconcurrency import Vision
import CoreVideo
import CoreImage
import CoreGraphics
import Combine

// MARK: - Navigation Guidance Commands (Closed-Loop Sim & Audio Feedback)

enum NavigationDirective: Equatable, Sendable {
    case clear
    case moveLateral(direction: String, paces: Int) // "left" or "right", 1...3 paces
    case turnAroundRoadClosed
}

/// A speakable guidance cue. `key` identifies the *situation* (hazard + maneuver) so the speaker can
/// avoid re-announcing the same thing every frame while the distance value ticks down.
struct GuidanceCue: Equatable, Sendable {
    let key: String
    let spokenText: String
    let isUrgent: Bool
    /// Overrides the speaker's default repeat interval (e.g. informational cues repeat rarely).
    var repeatSeconds: TimeInterval? = nil
}

// MARK: - Passive Simulation Ground-Truth Audit Models (UI & Replay Only — Never Read by Planner)

enum GroundTruthMatchState: String, Sendable {
    case detected = "Detected"               // Position + class both match
    case misclassified = "Misclassified"     // Position matches, class label differs
    case undetected = "Undetected"           // Missed by YOLO-World
}

struct SimGroundTruthEntity: Identifiable, Sendable {
    let id: String
    let trueLabel: String
    let xMeters: Double
    let yMeters: Double
    let widthMeters: Double
    let heightMeters: Double
    var matchState: GroundTruthMatchState
    var detectedAsLabel: String?
}

// MARK: - Metric Ground-Plane Data Models

struct TrackedEntity: Identifiable, Sendable {
    let id: String
    let entityType: String        // "person" or "obstacle"
    let label: String
    let xMeters: Double           // Lateral offset (-4m .. +4m)
    let yMeters: Double           // Forward distance (-2.5m .. +13.5m)
    let vx: Double                // Lateral velocity (m/s)
    let vy: Double                // Forward relative velocity (m/s)
    let widthMeters: Double
    let heightMeters: Double
    let confidence: Float
    let normalizedRect: CGRect    // Top-left origin (0..1) for POV HUD overlay
    let trail: [CGPoint]          // Ground-plane (xMeters, yMeters) trail
    let isCollisionRisk: Bool
    var isWorker: Bool = false    // true for construction workers (excluded from social-flow evidence)
}

struct PedestrianSnapshot: Sendable {
    let id: String
    let x: Double
    let y: Double
    let vx: Double
    let vy: Double
    let turnedAroundAtClosure: Bool
}

struct SimEnginePoseState: Sendable {
    var egoX: Double = 0.0
    var egoY: Double = 0.0
    var egoYaw: Double = 0.0
    var simTime: Double = 0.0
    var speed: Double = 0.0
    var hasTurnedAround: Bool = false
    var pedestrians: [PedestrianSnapshot] = []
    var collidedObstacleIds: Set<Int> = []
}

struct VectorFrameSnapshot: Identifiable, @unchecked Sendable {
    let id = UUID()
    let timestamp: TimeInterval
    let elapsedSeconds: Double
    let userSpeed: Double
    let userDistance: Double
    let simState: SimEnginePoseState
    let entities: [TrackedEntity]
    let groundTruthEntities: [SimGroundTruthEntity]
    let activeWarning: String?
    let frameImage: CGImage?
    let isIndoor: Bool
}

// MARK: - Locked-In Sidewalk Class Registry

private struct SidewalkClassSpec {
    let canonicalLabel: String
    let entityType: String        // "person" or "obstacle"
    let assumedHeightMeters: Double
    let minConfidence: Float
}

private struct FilteredObservation {
    let spec: SidewalkClassSpec
    let confidence: Float
    let visionBox: CGRect
    let normRect: CGRect
}

// MARK: - NavigationArbiter (Blind-Spot Spatial Memory + Smooth Trails + Stateful Rewind Play)

@MainActor
final class NavigationArbiter: ObservableObject {
    @Published var isPaused: Bool = false
    @Published var rewindOffsetSeconds: Double = 0.0
    @Published var maxAvailableRewind: Double = 0.0
    @Published var displayedSnapshot: VectorFrameSnapshot
    @Published var activeSimulationMode: Bool = false {
        didSet {
            boundCameraManager?.isIndoorGated = isIndoor && !activeSimulationMode
        }
    }
    @Published var modelStatus: String = "Paused Indoors (Starting)"
    @Published var isIndoor: Bool = true
    @Published var topSceneLabel: String = "initializing"
    @Published var currentDirective: NavigationDirective = .clear
    /// Master switch for spoken O&M commands (toggle button in the top control row).
    @Published var voiceGuidanceEnabled: Bool = true

    var currentEgoOffsetX: Double = 0.0
    private var previousEgoOffsetX: Double = 0.0
    var latestSimPoseState = SimEnginePoseState()
    var passiveWorldCollisionBanner: String? = nil
    var passiveSimGroundTruth: [SimGroundTruthEntity] = []

    /// Callback invoked when the user hits Play from a rewound point so the sim engine restores that exact state
    var onRestoreEngineState: ((SimEnginePoseState) -> Void)?

    private var consecutiveOppositeCount: Int = 0
    private let requiredChecksToSwitch: Int = 3   // legacy symmetric value (no longer used for switching)
    // Asymmetric scene-gating hysteresis (1 check ~= 1 s): turn detection ON quickly when stepping
    // outside (safety-critical), turn it OFF slowly so covered walkways / awnings don't blind the system.
    private let checksToEnterOutdoor: Int = 2
    private let checksToEnterIndoor: Int = 5
    private var committedAvoidDirection: String?

    private var historyBuffer: [VectorFrameSnapshot] = []
    private let maxBufferCount = 600
    private var sessionStartTime: TimeInterval = Date().timeIntervalSince1970

    private(set) var visionRequest: VNCoreMLRequest?
    private(set) var sceneClassifierRequest: VNClassifyImageRequest?
    private weak var boundCameraManager: CameraManager?

    // Separate position & velocity smoothing factors for smooth, non-choppy pedestrian vector trails
    private let posAlpha: Double = 0.30
    private let velAlpha: Double = 0.18
    private let simNormFocalY: Double = 760.0 / 960.0
    private let simNormFocalX: Double = 760.0 / 960.0
    private let liveCamNormFocalY: Double = 0.810
    private let liveCamNormFocalX: Double = 1.440

    private struct TrackState {
        var entityType: String
        var label: String
        var x: Double
        var y: Double
        var vx: Double
        var vy: Double
        var widthMeters: Double
        var heightMeters: Double
        var confidence: Float
        var normRect: CGRect
        var lastSeen: TimeInterval
        var lastUpdated: TimeInterval
        var trail: [CGPoint]
        var hits: Int = 1
        var workerScore: Double = 0.0     // EMA of PPE / hi-vis evidence (0...1)
        var isWorker: Bool = false
    }
    private var trackStates: [String: TrackState] = [:]

    private var simulatedDistance: Double = 0.0
    private var lastKinematicsTime: TimeInterval = Date().timeIntervalSince1970
    private var csvFileHandle: FileHandle?

    // Spoken O&M guidance (rate-limited / de-duplicated inside GuidanceSpeaker)
    private let guidanceSpeaker = GuidanceSpeaker.shared

    // Sim ground-truth audit: a hazard counts as Detected/Misclassified only if the nearest
    // mapped obstacle is within this radius. One pace is 0.55 m, so 0.75 m is ~1.4 paces.
    private let groundTruthMatchRadiusMeters: Double = 0.75

    // Live ground speed from RouteManager's GPS (m/s). Falls back to a typical walking speed
    // whenever the GPS value is stale, so behaviour never gets worse than the old fixed 1.15 m/s.
    private let defaultWalkingSpeed: Double = 1.15
    private var liveGroundSpeed: Double = 1.15
    private var liveGroundSpeedUpdatedAt: TimeInterval = 0

    func updateLiveGroundSpeed(_ gpsSpeed: Double) {
        guard gpsSpeed.isFinite else { return }
        let clamped = min(2.5, max(0.0, gpsSpeed))
        liveGroundSpeed = 0.5 * clamped + 0.5 * liveGroundSpeed
        liveGroundSpeedUpdatedAt = Date().timeIntervalSince1970
    }

    private func resolvedLiveSpeed(now: TimeInterval) -> Double {
        return (now - liveGroundSpeedUpdatedAt) < 3.0 ? liveGroundSpeed : defaultWalkingSpeed
    }

    // Track confirmation: obstacles must be seen on several frames before they can trigger guidance.
    // Low-confidence classes (fence, tree branch use very low score thresholds) need one extra frame.
    private func requiredHits(forLabel label: String) -> Int {
        switch label {
        case "person", "dog": return 1
        case "fence", "tree branch": return 3
        default: return 2
        }
    }

    private func isConfirmed(_ state: TrackState) -> Bool {
        return state.hits >= requiredHits(forLabel: state.label)
    }

    /// Monocular lateral error grows roughly with |X| (a ~10% height-prior scale error scales X directly),
    /// plus a small fixed term for box jitter and uncalibrated lens distortion.
    private func lateralUncertainty(for obs: TrackedEntity) -> Double {
        return min(0.45, 0.08 + 0.10 * abs(obs.xMeters))
    }

    private let indoorKeywords: [String] = [
        "indoor", "interior", "room", "wall", "ceiling", "floor", "carpet",
        "furniture", "desk", "chair", "table", "couch", "sofa", "bed",
        "door", "hall", "corridor", "lobby", "office", "kitchen", "living",
        "bedroom", "bath", "closet", "shelf", "bookshelf", "counter",
        "cabinet", "stairs", "staircase", "television", "computer",
        "monitor", "lamp", "curtain", "blinds", "sink", "stove",
        "refrigerator", "classroom", "library", "store", "shop", "mall",
        "restaurant", "cafeteria", "hospital", "terminal", "subway"
    ]

    private let outdoorKeywords: [String] = [
        "outdoor", "sky", "street", "sidewalk", "road", "asphalt", "pavement",
        "tree", "grass", "lawn", "park", "cloud", "sunlight", "crosswalk",
        "curb", "intersection", "car", "traffic", "building_exterior", "yard"
    ]

    private let ignoredBackgroundLabels: Set<String> = [
        "floor", "ground", "sidewalk", "pavement", "road", "street", "sky", "grass", "ceiling"
    ]

    private let lockedSidewalkClasses: [String: SidewalkClassSpec] = [
        "person":               SidewalkClassSpec(canonicalLabel: "person",               entityType: "person",   assumedHeightMeters: 1.68, minConfidence: 0.30),
        "pedestrian":           SidewalkClassSpec(canonicalLabel: "person",               entityType: "person",   assumedHeightMeters: 1.68, minConfidence: 0.30),
        "dog":                  SidewalkClassSpec(canonicalLabel: "dog",                  entityType: "person",   assumedHeightMeters: 0.62, minConfidence: 0.26),
        "construction barrel":  SidewalkClassSpec(canonicalLabel: "construction barrel",  entityType: "obstacle", assumedHeightMeters: 0.92, minConfidence: 0.25),
        "barrel":               SidewalkClassSpec(canonicalLabel: "construction barrel",  entityType: "obstacle", assumedHeightMeters: 0.92, minConfidence: 0.25),
        "traffic cone":         SidewalkClassSpec(canonicalLabel: "traffic cone",         entityType: "obstacle", assumedHeightMeters: 0.78, minConfidence: 0.25),
        "cone":                 SidewalkClassSpec(canonicalLabel: "traffic cone",         entityType: "obstacle", assumedHeightMeters: 0.78, minConfidence: 0.25),
        "construction barrier": SidewalkClassSpec(canonicalLabel: "construction barrier", entityType: "obstacle", assumedHeightMeters: 1.05, minConfidence: 0.26),
        "barrier":              SidewalkClassSpec(canonicalLabel: "construction barrier", entityType: "obstacle", assumedHeightMeters: 1.05, minConfidence: 0.26),
        "fence":                SidewalkClassSpec(canonicalLabel: "fence",                entityType: "obstacle", assumedHeightMeters: 1.55, minConfidence: 0.10),
        "metal gate":           SidewalkClassSpec(canonicalLabel: "fence",                entityType: "obstacle", assumedHeightMeters: 1.55, minConfidence: 0.10),
        "chain link fence":     SidewalkClassSpec(canonicalLabel: "fence",                entityType: "obstacle", assumedHeightMeters: 1.55, minConfidence: 0.10),
        "a-frame sign":         SidewalkClassSpec(canonicalLabel: "a-frame sign",         entityType: "obstacle", assumedHeightMeters: 0.92, minConfidence: 0.22),
        "fire hydrant":         SidewalkClassSpec(canonicalLabel: "fire hydrant",         entityType: "obstacle", assumedHeightMeters: 0.82, minConfidence: 0.22),
        "hydrant":              SidewalkClassSpec(canonicalLabel: "fire hydrant",         entityType: "obstacle", assumedHeightMeters: 0.82, minConfidence: 0.22),
        "trash can":            SidewalkClassSpec(canonicalLabel: "trash can",            entityType: "obstacle", assumedHeightMeters: 1.00, minConfidence: 0.24),
        "garbage can":          SidewalkClassSpec(canonicalLabel: "trash can",            entityType: "obstacle", assumedHeightMeters: 1.00, minConfidence: 0.24),
        "bench":                SidewalkClassSpec(canonicalLabel: "bench",                entityType: "obstacle", assumedHeightMeters: 0.90, minConfidence: 0.24),
        "bollard":              SidewalkClassSpec(canonicalLabel: "bollard",              entityType: "obstacle", assumedHeightMeters: 0.92, minConfidence: 0.22),
        "utility pole":         SidewalkClassSpec(canonicalLabel: "utility pole",         entityType: "obstacle", assumedHeightMeters: 2.30, minConfidence: 0.28),
        "planter":              SidewalkClassSpec(canonicalLabel: "planter",              entityType: "obstacle", assumedHeightMeters: 1.02, minConfidence: 0.22),
        "table":                SidewalkClassSpec(canonicalLabel: "table",                entityType: "obstacle", assumedHeightMeters: 0.78, minConfidence: 0.26),
        "outdoor table":        SidewalkClassSpec(canonicalLabel: "table",                entityType: "obstacle", assumedHeightMeters: 0.78, minConfidence: 0.26),
        "chair":                SidewalkClassSpec(canonicalLabel: "chair",                entityType: "obstacle", assumedHeightMeters: 0.82, minConfidence: 0.26),
        "box":                  SidewalkClassSpec(canonicalLabel: "box",                  entityType: "obstacle", assumedHeightMeters: 0.60, minConfidence: 0.26),
        "bicycle":              SidewalkClassSpec(canonicalLabel: "bicycle",              entityType: "obstacle", assumedHeightMeters: 1.05, minConfidence: 0.22),
        "electric scooter":     SidewalkClassSpec(canonicalLabel: "electric scooter",     entityType: "obstacle", assumedHeightMeters: 1.10, minConfidence: 0.22),
        "stroller":             SidewalkClassSpec(canonicalLabel: "stroller",             entityType: "obstacle", assumedHeightMeters: 1.00, minConfidence: 0.26),
        "wheelchair":           SidewalkClassSpec(canonicalLabel: "wheelchair",           entityType: "obstacle", assumedHeightMeters: 1.15, minConfidence: 0.26),
        "stairs":               SidewalkClassSpec(canonicalLabel: "stairs",               entityType: "obstacle", assumedHeightMeters: 1.10, minConfidence: 0.28),
        "pothole":              SidewalkClassSpec(canonicalLabel: "pothole",              entityType: "obstacle", assumedHeightMeters: 0.20, minConfidence: 0.28),
        "brick wall":           SidewalkClassSpec(canonicalLabel: "wall",                 entityType: "obstacle", assumedHeightMeters: 2.00, minConfidence: 0.30),
        "wall":                 SidewalkClassSpec(canonicalLabel: "wall",                 entityType: "obstacle", assumedHeightMeters: 2.00, minConfidence: 0.30),
        "tree branch":          SidewalkClassSpec(canonicalLabel: "tree branch",          entityType: "obstacle", assumedHeightMeters: 0.75, minConfidence: 0.08),
        "low tree branch":      SidewalkClassSpec(canonicalLabel: "tree branch",          entityType: "obstacle", assumedHeightMeters: 0.75, minConfidence: 0.08),
        "branch":               SidewalkClassSpec(canonicalLabel: "tree branch",          entityType: "obstacle", assumedHeightMeters: 0.75, minConfidence: 0.08)
    ]

    init() {
        self.displayedSnapshot = VectorFrameSnapshot(
            timestamp: Date().timeIntervalSince1970,
            elapsedSeconds: 0,
            userSpeed: 0,
            userDistance: 0,
            simState: SimEnginePoseState(),
            entities: [],
            groundTruthEntities: [],
            activeWarning: nil,
            frameImage: nil,
            isIndoor: true
        )
        setupVisionRequests()
        startNewCSVSession()
    }

    deinit {
        try? csvFileHandle?.close()
    }

    func bind(to cameraManager: CameraManager) {
        self.boundCameraManager = cameraManager
        cameraManager.yoloRequest = self.visionRequest
        cameraManager.sceneClassifierRequest = self.sceneClassifierRequest
        cameraManager.isIndoorGated = self.isIndoor && !self.activeSimulationMode
    }

    func resetToIndoorDefault() {
        isIndoor = true
        consecutiveOppositeCount = 0
        topSceneLabel = "initializing"
        currentDirective = .clear
        currentEgoOffsetX = 0.0
        previousEgoOffsetX = 0.0
        passiveWorldCollisionBanner = nil
        passiveSimGroundTruth = []
        committedAvoidDirection = nil
        boundCameraManager?.isIndoorGated = !activeSimulationMode
        modelStatus = activeSimulationMode ? "YOLOv8-World Active" : "Paused Indoors"
        clearCurrentDetections()
    }

    func clearCurrentDetections() {
        guidanceSpeaker.reset()
        clearSocialState()
        trackStates.removeAll()
        historyBuffer.removeAll()
        maxAvailableRewind = 0.0
        rewindOffsetSeconds = 0.0
        currentDirective = .clear
        currentEgoOffsetX = 0.0
        previousEgoOffsetX = 0.0
        passiveWorldCollisionBanner = nil
        passiveSimGroundTruth = []
        committedAvoidDirection = nil
        let emptySnap = VectorFrameSnapshot(
            timestamp: Date().timeIntervalSince1970,
            elapsedSeconds: Date().timeIntervalSince1970 - sessionStartTime,
            userSpeed: 0,
            userDistance: simulatedDistance,
            simState: latestSimPoseState,
            entities: [],
            groundTruthEntities: [],
            activeWarning: nil,
            frameImage: nil,
            isIndoor: isIndoor
        )
        displayedSnapshot = emptySnap
    }

    func clearLiveBoxesAfterTurnAround() {
        trackStates.removeAll()
        committedAvoidDirection = nil
        guard let last = historyBuffer.last else { return }
        let clearedSnap = VectorFrameSnapshot(
            timestamp: Date().timeIntervalSince1970,
            elapsedSeconds: last.elapsedSeconds,
            userSpeed: last.userSpeed,
            userDistance: last.userDistance,
            simState: latestSimPoseState,
            entities: [],
            groundTruthEntities: evaluateSimGroundTruth(against: []),
            activeWarning: last.activeWarning,
            frameImage: downscaleForRewind(boundCameraManager?.currentFrame, targetWidth: 480) ?? last.frameImage,
            isIndoor: isIndoor
        )
        historyBuffer.append(clearedSnap)
        if rewindOffsetSeconds == 0.0 {
            displayedSnapshot = clearedSnap
        }
    }

    private func setupVisionRequests() {
        let sceneReq = VNClassifyImageRequest { [weak self] req, _ in
            guard let self = self,
                  let results = req.results as? [VNClassificationObservation] else { return }

            let topResults = results.prefix(10).filter { $0.confidence > 0.08 }
            var indoorScore: Float = 0.0
            var outdoorScore: Float = 0.0

            for obs in topResults {
                let id = obs.identifier.lowercased()
                if self.indoorKeywords.contains(where: { id.contains($0) }) {
                    indoorScore += obs.confidence
                }
                if self.outdoorKeywords.contains(where: { id.contains($0) }) {
                    outdoorScore += obs.confidence
                }
            }

            let topName = topResults.first?.identifier ?? "scanning"
            let frameVotesOutdoor = outdoorScore > (indoorScore + 0.15)

            Task { @MainActor in
                self.topSceneLabel = topName

                let wantsSwitch = (self.isIndoor && frameVotesOutdoor) || (!self.isIndoor && !frameVotesOutdoor)
                if wantsSwitch {
                    self.consecutiveOppositeCount += 1
                    let checksNeeded = self.isIndoor ? self.checksToEnterOutdoor : self.checksToEnterIndoor
                    if self.consecutiveOppositeCount >= checksNeeded {
                        self.isIndoor.toggle()
                        self.consecutiveOppositeCount = 0
                    }
                } else {
                    self.consecutiveOppositeCount = 0
                }

                let shouldGate = self.isIndoor && !self.activeSimulationMode
                self.boundCameraManager?.isIndoorGated = shouldGate

                if shouldGate {
                    self.modelStatus = "Paused Indoors (\(topName))"
                    self.clearCurrentDetections()
                } else {
                    self.modelStatus = "YOLOv8-World Active"
                }
            }
        }
        self.sceneClassifierRequest = sceneReq

        do {
            let config = MLModelConfiguration()
            config.computeUnits = .all

            let modelURL = Bundle.main.url(forResource: "yolov8s-worldv2", withExtension: "mlmodelc")
                ?? Bundle.main.url(forResource: "yolov8s_worldv2", withExtension: "mlmodelc")

            guard let url = modelURL else {
                modelStatus = "Model missing in bundle"
                return
            }

            let mlModel = try MLModel(contentsOf: url, configuration: config)
            let vnModel = try VNCoreMLModel(for: mlModel)

            let request = VNCoreMLRequest(model: vnModel) { [weak self] req, err in
                guard let self = self, err == nil,
                      let results = req.results as? [VNRecognizedObjectObservation] else { return }
                Task { @MainActor in
                    self.handleDetections(results)
                }
            }
            request.imageCropAndScaleOption = .scaleFill
            self.visionRequest = request
        } catch {
            self.modelStatus = "Model Error: \(error.localizedDescription)"
        }
    }

    private func resolveSidewalkClass(rawIdentifier: String, confidence: Float) -> SidewalkClassSpec? {
        let key = rawIdentifier.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)

        // The exported model pads unused class slots with numeric names ("28", "29", ...). Never treat them as objects.
        if Int(key) != nil { return nil }

        if ignoredBackgroundLabels.contains(where: { key.contains($0) }) {
            return nil
        }

        if let exact = lockedSidewalkClasses[key] {
            return confidence >= exact.minConfidence ? exact : nil
        }

        for (vocabKey, spec) in lockedSidewalkClasses where key.contains(vocabKey) {
            return confidence >= spec.minConfidence ? spec : nil
        }

        guard confidence >= 0.32 else { return nil }
        let isPersonFallback = key.contains("man") || key.contains("woman") || key.contains("pedestrian")
        return SidewalkClassSpec(
            canonicalLabel: key,
            entityType: isPersonFallback ? "person" : "obstacle",
            assumedHeightMeters: isPersonFallback ? 1.68 : 1.00,
            minConfidence: 0.32
        )
    }

    private func applyCrossClassNMS(_ candidates: [FilteredObservation], iouThreshold: CGFloat = 0.40) -> [FilteredObservation] {
        let sorted = candidates.sorted { a, b in
            let scoreA = a.confidence + (a.spec.entityType == "person" ? 0.08 : 0.0)
            let scoreB = b.confidence + (b.spec.entityType == "person" ? 0.08 : 0.0)
            return scoreA > scoreB
        }
        var kept: [FilteredObservation] = []

        for cand in sorted {
            let isDuplicate = kept.contains { existing in
                let iou = computeIoU(existing.normRect, cand.normRect)
                return iou > iouThreshold
            }
            if !isDuplicate {
                kept.append(cand)
            }
        }
        return kept
    }

    private func computeIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let interArea = intersection.width * intersection.height
        let unionArea = (a.width * a.height) + (b.width * b.height) - interArea
        return unionArea > 0 ? (interArea / unionArea) : 0
    }

    // MARK: - Social inference (flow-around, turn-back, worker discrimination)

    /// Ablation switch: false disables every social cue (worker exclusion, flow bias, blocked-path inference),
    /// leaving only the geometric map + blind-spot memory planner.
    var socialCuesEnabled: Bool = true

    /// Fired once per blocked spot when several pedestrians turn around at an obstacle.
    /// Arguments: x meters to the wearer's right, y meters ahead, human-readable reason.
    var onBlockedPath: ((Double, Double, String) -> Void)?

    private enum SocialVerdict {
        case unknown
        case passable(side: String, count: Int)   // pedestrians are walking around it ("left", "right" or "either")
        case blocked(count: Int)                  // pedestrians are turning around at it
    }

    private struct SocialEvidence {
        var leftPassers = Set<String>()
        var rightPassers = Set<String>()
        var turnbackPeds = Set<String>()
        var lastEvidenceAt: TimeInterval = 0
    }
    private struct PedMotionSample {
        let t: TimeInterval
        let vyWorld: Double
        let x: Double
        let y: Double
    }

    private var socialEvidence: [String: SocialEvidence] = [:]                 // key = obstacle track key
    private var pairZones: [String: (zone: Int, at: TimeInterval)] = [:]       // "ped|obstacle" -> lane zone
    private var pedMotion: [String: [PedMotionSample]] = [:]
    private var reversedPeds = Set<String>()
    private var pedFirstSeen: [String: TimeInterval] = [:]
    private var blockedReportedKeys = Set<String>()
    private lazy var workerCIContext = CIContext()

    private let minTurnbacksForBlocked: Int = 2
    // Turn-back detector tuning (validated against simulated noisy tracks: 100% of reversals found,
    // 0% false positives for oncoming / same-direction / wearer-stopping cases):
    //  - ignore a track's first 2 s (velocity filter starts from an "assume static" guess),
    //  - ignore samples closer than 2.5 m (depth is floored at 0.6 m, so passing pedestrians look like they reverse),
    //  - need at least 4 samples in both the early and late window.
    private let pedWarmupSeconds: TimeInterval = 2.0
    private let pedMinRangeMeters: Double = 2.5
    private let minSamplesPerWindow: Int = 4

    private func clearSocialState() {
        socialEvidence.removeAll()
        pairZones.removeAll()
        pedMotion.removeAll()
        reversedPeds.removeAll()
        pedFirstSeen.removeAll()
        blockedReportedKeys.removeAll()
    }

    /// Updates per-obstacle evidence from how *non-worker* pedestrians move around it.
    private func updateSocialEvidence(entities: [TrackedEntity], speed: Double, now: TimeInterval) {
        guard socialCuesEnabled else { return }

        let obstacles = entities.filter { $0.entityType == "obstacle" && $0.yMeters > -1.0 && $0.yMeters < 12.0 }
        // label == "person" excludes dogs and "construction worker": workers never count as flow evidence.
        let pedestrians = entities.filter { $0.entityType == "person" && $0.label == "person" && !$0.isWorker }

        let liveObstacleKeys = Set(entities.filter { $0.entityType == "obstacle" }.map { $0.id })
        let livePedKeys = Set(pedestrians.map { $0.id })
        socialEvidence = socialEvidence.filter { liveObstacleKeys.contains($0.key) }
        blockedReportedKeys = blockedReportedKeys.intersection(liveObstacleKeys)
        pedMotion = pedMotion.filter { livePedKeys.contains($0.key) }
        reversedPeds = reversedPeds.intersection(livePedKeys)
        pedFirstSeen = pedFirstSeen.filter { livePedKeys.contains($0.key) }
        pairZones = pairZones.filter { now - $0.value.at < 8.0 }

        // 1) Walking AROUND an obstacle: a pedestrian who was in the obstacle's lane and then leaves it
        //    sideways while level with the obstacle.
        for ped in pedestrians {
            for obs in obstacles {
                guard abs(ped.yMeters - obs.yMeters) < 3.0 else { continue }
                let leftEdge = obs.xMeters - obs.widthMeters * 0.5
                let rightEdge = obs.xMeters + obs.widthMeters * 0.5
                let laneMargin = 0.40

                let zone: Int
                if ped.xMeters >= leftEdge - laneMargin && ped.xMeters <= rightEdge + laneMargin {
                    zone = 0
                } else if ped.xMeters < leftEdge - laneMargin {
                    zone = -1
                } else {
                    zone = 1
                }

                let pairKey = ped.id + "|" + obs.id
                if let previous = pairZones[pairKey], previous.zone == 0, zone != 0, (now - previous.at) < 2.5 {
                    let edgeGap = zone < 0 ? (leftEdge - ped.xMeters) : (ped.xMeters - rightEdge)
                    if edgeGap < 3.0 {
                        var evidence = socialEvidence[obs.id] ?? SocialEvidence()
                        if zone < 0 { evidence.leftPassers.insert(ped.id) } else { evidence.rightPassers.insert(ped.id) }
                        evidence.lastEvidenceAt = now
                        socialEvidence[obs.id] = evidence
                    }
                }
                pairZones[pairKey] = (zone: zone, at: now)
            }
        }

        // 2) TURNING BACK at an obstacle: world-frame forward velocity flips sign near it.
        //    (relative vy + wearer speed = pedestrian's own forward velocity)
        for ped in pedestrians {
            let firstSeen = pedFirstSeen[ped.id] ?? now
            pedFirstSeen[ped.id] = firstSeen

            var samples = pedMotion[ped.id] ?? []
            if now - firstSeen >= pedWarmupSeconds && ped.yMeters >= pedMinRangeMeters {
                samples.append(PedMotionSample(t: now, vyWorld: ped.vy + speed, x: ped.xMeters, y: ped.yMeters))
            }
            samples.removeAll { now - $0.t > 5.0 }
            pedMotion[ped.id] = samples

            guard !reversedPeds.contains(ped.id), samples.count >= 8 else { continue }
            let early = samples.filter { now - $0.t >= 1.6 }.map { $0.vyWorld }
            let late = samples.filter { now - $0.t <= 1.0 }.map { $0.vyWorld }
            guard early.count >= minSamplesPerWindow, late.count >= minSamplesPerWindow else { continue }

            let earlyMean = early.reduce(0.0, +) / Double(early.count)
            let lateMean = late.reduce(0.0, +) / Double(late.count)
            let reversed = ((earlyMean > 0.35 && lateMean < -0.35) || (earlyMean < -0.35 && lateMean > 0.35))
                && abs(earlyMean - lateMean) > 0.9
            guard reversed else { continue }

            // The smoothed velocity only shows the flip ~1 s after it began, by which time the pedestrian has
            // walked back. Measure from where they were when the reversal started (~1.3 s ago), re-expressed in
            // the current wearer frame (the wearer has advanced `speed * dt` since then).
            let pivot = samples.min(by: { abs($0.t - (now - 1.3)) < abs($1.t - (now - 1.3)) }) ?? samples[0]
            let pivotX = pivot.x
            let pivotY = pivot.y - speed * (now - pivot.t)

            var nearest: TrackedEntity?
            var nearestDistance = Double.greatestFiniteMagnitude
            for obs in obstacles {
                let lateralToEdge = max(0.0, abs(pivotX - obs.xMeters) - obs.widthMeters * 0.5)
                let d = hypot(pivotY - obs.yMeters, lateralToEdge)
                if d < nearestDistance {
                    nearestDistance = d
                    nearest = obs
                }
            }
            if let obs = nearest, nearestDistance < 3.0 {
                var evidence = socialEvidence[obs.id] ?? SocialEvidence()
                evidence.turnbackPeds.insert(ped.id)
                evidence.lastEvidenceAt = now
                socialEvidence[obs.id] = evidence
                reversedPeds.insert(ped.id)
            }
        }
    }

    /// Combines evidence of all obstacles within 3.5 m of `obs` (a closure is often several cones/barriers).
    private func socialVerdict(for obs: TrackedEntity, among obstacles: [TrackedEntity]) -> SocialVerdict {
        guard socialCuesEnabled else { return .unknown }
        var left = Set<String>()
        var right = Set<String>()
        var turnedBack = Set<String>()
        for other in obstacles where hypot(other.xMeters - obs.xMeters, other.yMeters - obs.yMeters) < 3.5 {
            guard let evidence = socialEvidence[other.id] else { continue }
            left.formUnion(evidence.leftPassers)
            right.formUnion(evidence.rightPassers)
            turnedBack.formUnion(evidence.turnbackPeds)
        }
        let passes = left.count + right.count

        if turnedBack.count >= minTurnbacksForBlocked && passes == 0 {
            return .blocked(count: turnedBack.count)
        }
        if passes >= 1 && turnedBack.count < passes {
            let side = left.count > right.count ? "left" : (right.count > left.count ? "right" : "either")
            return .passable(side: side, count: passes)
        }
        return .unknown
    }

    // MARK: Worker vs. pedestrian

    /// 0...1 evidence that a person box is a construction worker: hard-hat / safety-vest detections that
    /// overlap the person, plus a hi-vis colour check on the torso. Ambiguous cases lean toward "worker"
    /// because the safe failure is to ignore someone as flow evidence, not to follow them.
    private func workerEvidence(visionBox vb: CGRect, ppeBoxes: [(label: String, box: CGRect)], pixelBuffer: CVPixelBuffer?) -> Double {
        var evidence = 0.0
        for ppe in ppeBoxes {
            let cx = ppe.box.midX
            let cy = ppe.box.midY
            guard cx >= vb.minX, cx <= vb.maxX, cy >= vb.minY, cy <= vb.maxY else { continue }
            let fromTop = (vb.maxY - cy) / max(0.001, vb.height)   // 0 = head, 1 = feet
            if ppe.label == "hard hat" && fromTop < 0.30 { evidence = 1.0 }
            if ppe.label == "safety vest" && fromTop > 0.12 && fromTop < 0.65 { evidence = 1.0 }
        }
        if evidence < 1.0, let buffer = pixelBuffer, let fraction = hiVisFraction(pixelBuffer: buffer, visionBox: vb) {
            evidence = max(evidence, min(1.0, fraction / 0.22))
        }
        return evidence
    }

    /// Fraction of torso pixels that are bright fluorescent yellow-green or orange (typical hi-vis vest colours).
    private func hiVisFraction(pixelBuffer: CVPixelBuffer, visionBox vb: CGRect) -> Double? {
        let image = CIImage(cvPixelBuffer: pixelBuffer)
        let extent = image.extent
        guard extent.width > 1, extent.height > 1 else { return nil }

        // Vision boxes are normalized with a bottom-left origin, the same as CIImage.
        let region = CGRect(
            x: extent.minX + (vb.minX + vb.width * 0.22) * extent.width,
            y: extent.minY + (vb.minY + vb.height * 0.40) * extent.height,
            width: vb.width * 0.56 * extent.width,
            height: vb.height * 0.36 * extent.height
        ).intersection(extent)
        guard !region.isNull, region.width >= 6, region.height >= 6 else { return nil }

        let size = 12
        let moved = image.cropped(to: region).transformed(by: CGAffineTransform(translationX: -region.minX, y: -region.minY))
        let scaled = moved.transformed(by: CGAffineTransform(scaleX: CGFloat(size) / region.width, y: CGFloat(size) / region.height))

        var bitmap = [UInt8](repeating: 0, count: size * size * 4)
        workerCIContext.render(
            scaled,
            toBitmap: &bitmap,
            rowBytes: size * 4,
            bounds: CGRect(x: 0, y: 0, width: size, height: size),
            format: .RGBA8,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )

        var hits = 0
        for i in 0..<(size * size) {
            let r = Double(bitmap[i * 4]) / 255.0
            let g = Double(bitmap[i * 4 + 1]) / 255.0
            let b = Double(bitmap[i * 4 + 2]) / 255.0
            let maxC = max(r, max(g, b))
            let minC = min(r, min(g, b))
            let delta = maxC - minC
            guard maxC > 0.62, delta > 0.0, delta / maxC > 0.55 else { continue }

            var hue: Double
            if maxC == r {
                hue = 60.0 * (((g - b) / delta).truncatingRemainder(dividingBy: 6.0))
            } else if maxC == g {
                hue = 60.0 * (((b - r) / delta) + 2.0)
            } else {
                hue = 60.0 * (((r - g) / delta) + 4.0)
            }
            if hue < 0 { hue += 360.0 }

            let isLimeYellow = hue >= 52.0 && hue <= 85.0
            let isOrange = hue >= 8.0 && hue <= 28.0
            if isLimeYellow || isOrange { hits += 1 }
        }
        return Double(hits) / Double(size * size)
    }

    // MARK: - Detection Processing, Short-Term Spatial Memory & Corridor Planner

    private func handleDetections(_ observations: [VNRecognizedObjectObservation]) {
        guard !isPaused else { return }
        if isIndoor && !activeSimulationMode {
            clearCurrentDetections()
            return
        }

        let now = Date().timeIntervalSince1970
        let dtKin = max(0.02, min(0.4, now - lastKinematicsTime))
        lastKinematicsTime = now

        let speed = activeSimulationMode ? max(1.15, latestSimPoseState.speed) : resolvedLiveSpeed(now: now)
        if activeSimulationMode {
            simulatedDistance = latestSimPoseState.egoY
        } else {
            simulatedDistance += speed * dtKin
        }

        // Compensate existing tracks for any lateral step the user took since the last frame
        let egoDeltaX = currentEgoOffsetX - previousEgoOffsetX
        previousEgoOffsetX = currentEgoOffsetX
        if abs(egoDeltaX) > 0.0001 {
            for key in trackStates.keys {
                trackStates[key]?.x -= egoDeltaX
                if let count = trackStates[key]?.trail.count, count > 0 {
                    for i in 0..<count {
                        trackStates[key]?.trail[i].x -= CGFloat(egoDeltaX)
                    }
                }
            }
        }

        let activeFocalY = activeSimulationMode ? simNormFocalY : liveCamNormFocalY
        let activeFocalX = activeSimulationMode ? simNormFocalX : liveCamNormFocalX

        var rawCandidates: [FilteredObservation] = []
        var ppeBoxes: [(label: String, box: CGRect)] = []
        for obs in observations {
            guard let topLabel = obs.labels.first else { continue }
            let vb = obs.boundingBox

            // Hard hats / safety vests are attributes of a person, never obstacles: collect them for worker detection.
            let ppeLabel = topLabel.identifier.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            if ppeLabel == "hard hat" || ppeLabel == "safety vest" {
                if obs.confidence >= 0.15 { ppeBoxes.append((label: ppeLabel, box: vb)) }
                continue
            }

            let aspect = vb.width / max(0.01, vb.height)
            if vb.width > 0.68 || (vb.width > 0.45 && aspect > 2.45) || (vb.width > 0.55 && vb.height > 0.55) {
                continue
            }

            guard let classSpec = resolveSidewalkClass(rawIdentifier: topLabel.identifier, confidence: obs.confidence) else {
                continue
            }

            let normRect = CGRect(
                x: vb.minX,
                y: 1.0 - vb.maxY,
                width: vb.width,
                height: vb.height
            )

            let isBranch = classSpec.canonicalLabel.contains("branch")
            if !isBranch && normRect.maxY < 0.46 {
                continue
            }
            if isBranch && (normRect.maxY < 0.28 || vb.height < 0.04) {
                continue
            }

            rawCandidates.append(FilteredObservation(
                spec: classSpec,
                confidence: obs.confidence,
                visionBox: vb,
                normRect: normRect
            ))
        }

        let deduplicatedObservations = applyCrossClassNMS(rawCandidates, iouThreshold: 0.40)

        var activeEntities: [TrackedEntity] = []
        var highestPriorityWarning: String?
        var guidanceCue: GuidanceCue?
        var closestObstacleRisk: TrackedEntity?
        var updatedTrackKeys = Set<String>()

        // Prune tracks:
        // - Pedestrians expire after 0.35s
        // - Static obstacles that entered close range (y < 4.5m) stay in short-term spatial memory
        //   as they pass through the user's side blind spot until y < -0.8m behind the user!
        trackStates = trackStates.filter { (_, state) in
            let age = now - state.lastSeen
            if state.entityType == "obstacle" {
                let estimatedY = state.y - speed * (now - state.lastUpdated)
                if state.y < 4.5 && estimatedY > -0.85 {
                    return age < 3.2
                }
                return age < 0.75
            } else {
                return age < 0.35
            }
        }

        for (idx, item) in deduplicatedObservations.enumerated() {
            let classSpec = item.spec
            let vb = item.visionBox
            let normRect = item.normRect

            let assumedHeight = classSpec.assumedHeightMeters
            let rawY = max(0.6, min(14.0, (assumedHeight * activeFocalY) / max(0.04, Double(vb.height))))
            let rawX = ((Double(vb.midX) - 0.5) * rawY) / activeFocalX
            let realW = min(1.85, max(0.35, (Double(vb.width) * rawY) / activeFocalX))

            if classSpec.canonicalLabel == "wall" && abs(rawX) > 0.75 {
                continue
            }

            let trackKey = matchOrCreateTrackKey(
                entityType: classSpec.entityType,
                label: classSpec.canonicalLabel,
                x: rawX,
                y: rawY,
                now: now,
                alreadyMatched: updatedTrackKeys,
                fallbackIndex: idx
            )
            updatedTrackKeys.insert(trackKey)

            var updatedState: TrackState
            if var prev = trackStates[trackKey] {
                let dt = max(0.04, now - prev.lastSeen)
                let filtX = posAlpha * rawX + (1.0 - posAlpha) * prev.x
                let filtY = posAlpha * rawY + (1.0 - posAlpha) * prev.y

                // Clamp instantaneous velocity spikes so bounding-box jitter never causes choppy arrows
                let rawVx = max(-1.6, min(1.6, (filtX - prev.x) / dt))
                let rawVy = max(-3.2, min(2.2, (filtY - prev.y) / dt))
                let filtVx = (classSpec.entityType == "obstacle") ? 0.0 : (velAlpha * rawVx + (1.0 - velAlpha) * prev.vx)
                let filtVy = (classSpec.entityType == "obstacle") ? -speed : (velAlpha * rawVy + (1.0 - velAlpha) * prev.vy)

                var trail = prev.trail
                if let lastPt = trail.last {
                    if hypot(Double(lastPt.x) - filtX, Double(lastPt.y) - filtY) >= 0.14 {
                        trail.append(CGPoint(x: filtX, y: filtY))
                    }
                } else {
                    trail.append(CGPoint(x: filtX, y: filtY))
                }
                if trail.count > 35 { trail.removeFirst() }

                prev = TrackState(
                    entityType: classSpec.entityType,
                    label: classSpec.canonicalLabel,
                    x: filtX,
                    y: filtY,
                    vx: filtVx,
                    vy: filtVy,
                    widthMeters: realW,
                    heightMeters: assumedHeight,
                    confidence: item.confidence,
                    normRect: normRect,
                    lastSeen: now,
                    lastUpdated: now,
                    trail: trail,
                    hits: prev.hits + 1,
                    workerScore: prev.workerScore,
                    isWorker: prev.isWorker
                )
                updatedState = prev
            } else {
                updatedState = TrackState(
                    entityType: classSpec.entityType,
                    label: classSpec.canonicalLabel,
                    x: rawX,
                    y: rawY,
                    vx: 0.0,
                    vy: -speed,
                    widthMeters: realW,
                    heightMeters: assumedHeight,
                    confidence: item.confidence,
                    normRect: normRect,
                    lastSeen: now,
                    lastUpdated: now,
                    trail: [CGPoint(x: rawX, y: rawY)]
                )
            }
            // Worker vs. pedestrian (sticky, with hysteresis): PPE detections + hi-vis colour on the torso.
            if socialCuesEnabled && classSpec.entityType == "person" && classSpec.canonicalLabel == "person" {
                let pixels: CVPixelBuffer? = activeSimulationMode ? nil : boundCameraManager?.activePixelBuffer
                let evidence = workerEvidence(visionBox: vb, ppeBoxes: ppeBoxes, pixelBuffer: pixels)
                let alpha = 0.35
                updatedState.workerScore = alpha * evidence + (1.0 - alpha) * updatedState.workerScore
                if updatedState.isWorker {
                    if updatedState.workerScore < 0.25 { updatedState.isWorker = false }
                } else if updatedState.workerScore >= 0.55 {
                    updatedState.isWorker = true
                }
            }
            trackStates[trackKey] = updatedState

            // Unconfirmed tracks stay internal until seen on enough frames (suppresses one-frame false positives).
            guard isConfirmed(updatedState) else { continue }

            let entity = buildTrackedEntity(key: trackKey, state: updatedState, isBlindSpotMemory: false)
            activeEntities.append(entity)

            if entity.isCollisionRisk && entity.yMeters > 0.1 {
                if closestObstacleRisk == nil || entity.yMeters < (closestObstacleRisk?.yMeters ?? 99.0) {
                    closestObstacleRisk = entity
                }
            }

            appendCSVRow(
                timestamp: now,
                entity: entity,
                normRect: normRect,
                userSpeed: speed,
                userDistance: simulatedDistance
            )
        }

        // Advance unseen tracks (including Short-Term Blind-Spot Obstacle Memory beside the user!)
        for (key, var state) in trackStates where !updatedTrackKeys.contains(key) {
            let dt = max(0.01, min(0.3, now - state.lastUpdated))
            if state.entityType == "obstacle" {
                state.y -= speed * dt
            } else {
                state.x += state.vx * dt
                state.y += state.vy * dt
            }
            state.lastUpdated = now
            trackStates[key] = state

            guard isConfirmed(state) else { continue }

            // Keep obstacle in activeEntities even while passing beside the user (-0.7m .. +4.5m)
            // so chooseClearestLateralStep NEVER steers back into an object we are currently passing!
            let isBlindSpot = (now - state.lastSeen) > 0.25
            let coasted = buildTrackedEntity(key: key, state: state, isBlindSpotMemory: isBlindSpot)
            activeEntities.append(coasted)
            if coasted.isCollisionRisk && coasted.yMeters > 0.1 {
                if closestObstacleRisk == nil || coasted.yMeters < (closestObstacleRisk?.yMeters ?? 99.0) {
                    closestObstacleRisk = coasted
                }
            }
        }

        updateSocialEvidence(entities: activeEntities, speed: speed, now: now)

        let nearObstacles = activeEntities.filter { $0.entityType == "obstacle" && $0.yMeters > 0.2 && $0.yMeters < 5.2 }
        let leftBlocked = nearObstacles.contains { ($0.xMeters - $0.widthMeters * 0.5) < -0.65 && $0.xMeters < -0.35 }
        let centerBlocked = nearObstacles.contains { abs($0.xMeters) <= 0.45 }
        let rightBlocked = nearObstacles.contains { ($0.xMeters + $0.widthMeters * 0.5) > 0.65 && $0.xMeters > 0.35 }

        let stepPlan = chooseClearestLateralStep(
            entities: activeEntities,
            lockedDirection: committedAvoidDirection
        )

        // Social blocked-path inference: several non-worker pedestrians turned around at an obstacle in our path.
        var socialBlockedObstacle: TrackedEntity?
        if socialCuesEnabled {
            let pathObstacles = activeEntities.filter {
                $0.entityType == "obstacle" && $0.yMeters > 0.5 && $0.yMeters < 9.0 && abs($0.xMeters) < 2.5
            }
            for obs in pathObstacles.sorted(by: { $0.yMeters < $1.yMeters }) {
                if case .blocked = socialVerdict(for: obs, among: pathObstacles) {
                    socialBlockedObstacle = obs
                    break
                }
            }
        }

        if let blocked = socialBlockedObstacle {
            committedAvoidDirection = nil
            currentDirective = .turnAroundRoadClosed
            highestPriorityWarning = "Blocked path — people are turning around"
            guidanceCue = GuidanceCue(
                key: "social-blocked",
                spokenText: "Path blocked ahead. People are turning around here.",
                isUrgent: false,
                repeatSeconds: 20.0
            )
            if !blockedReportedKeys.contains(blocked.id) {
                blockedReportedKeys.insert(blocked.id)
                onBlockedPath?(blocked.xMeters, blocked.yMeters, "people turning around at \(blocked.label)")
            }
        } else if leftBlocked && centerBlocked && rightBlocked && nearObstacles.count >= 3 && !stepPlan.hasClearPath {
            committedAvoidDirection = nil
            currentDirective = .turnAroundRoadClosed
            highestPriorityWarning = "Road closed — Turn around"
            guidanceCue = GuidanceCue(key: "turn-around", spokenText: "Path blocked ahead. Turn around.", isUrgent: true)
        } else if let riskObstacle = closestObstacleRisk {
            let finalPlan: (direction: String, paces: Int, hasClearPath: Bool)
            if committedAvoidDirection != nil && !stepPlan.hasClearPath {
                finalPlan = chooseClearestLateralStep(entities: activeEntities, lockedDirection: nil)
            } else {
                finalPlan = stepPlan
            }
            committedAvoidDirection = finalPlan.direction
            currentDirective = .moveLateral(direction: finalPlan.direction, paces: finalPlan.paces)
            highestPriorityWarning = "\(riskObstacle.label.capitalized) \(String(format: "%.1fm", riskObstacle.yMeters)) — Move \(finalPlan.direction) \(finalPlan.paces) pace\(finalPlan.paces == 1 ? "" : "s")"

            let paceWords = ["one", "two", "three"]
            let paceWord = paceWords[max(0, min(2, finalPlan.paces - 1))]
            let hazardMeters = max(0.0, riskObstacle.yMeters)
            let distanceText = hazardMeters < 1.5 ? "1 meter" : "\(Int(hazardMeters.rounded())) meters"
            // If pedestrians have been walking around this obstacle on the side we are sending the wearer to, say so.
            var socialClause = ""
            let allObstacles = activeEntities.filter { $0.entityType == "obstacle" }
            if case let .passable(side, _) = socialVerdict(for: riskObstacle, among: allObstacles), side == finalPlan.direction {
                socialClause = " People are walking around it on the \(side)."
                highestPriorityWarning = (highestPriorityWarning ?? "") + " (people walking around on the \(side))"
            }
            guidanceCue = GuidanceCue(
                key: "\(riskObstacle.label)|\(finalPlan.direction)|\(finalPlan.paces)|\(socialClause.isEmpty ? "geo" : "flow")",
                spokenText: "\(riskObstacle.label.capitalized), \(distanceText).\(socialClause) Move \(finalPlan.direction) \(paceWord) pace\(finalPlan.paces == 1 ? "" : "s").",
                isUrgent: hazardMeters < 2.5
            )
        } else {
            committedAvoidDirection = nil
            currentDirective = .clear
        }

        if guidanceCue == nil, socialCuesEnabled,
           activeEntities.contains(where: { $0.isWorker && $0.yMeters > 0.0 && $0.yMeters < 12.0 }) {
            guidanceCue = GuidanceCue(
                key: "work-zone",
                spokenText: "Construction workers ahead. Proceed with caution.",
                isUrgent: false,
                repeatSeconds: 45.0
            )
            if highestPriorityWarning == nil { highestPriorityWarning = "Construction workers ahead" }
        }

        guidanceSpeaker.update(cue: guidanceCue, enabled: voiceGuidanceEnabled)

        let evaluatedGroundTruth = evaluateSimGroundTruth(against: activeEntities)

        let displayWarning: String?
        if let auditNote = passiveWorldCollisionBanner {
            if let warn = highestPriorityWarning {
                displayWarning = "\(auditNote) | \(warn)"
            } else {
                displayWarning = auditNote
            }
        } else {
            displayWarning = highestPriorityWarning
        }

        let rewindThumb = downscaleForRewind(boundCameraManager?.currentFrame, targetWidth: 480)

        let snap = VectorFrameSnapshot(
            timestamp: now,
            elapsedSeconds: now - sessionStartTime,
            userSpeed: speed,
            userDistance: simulatedDistance,
            simState: latestSimPoseState,
            entities: activeEntities,
            groundTruthEntities: evaluatedGroundTruth,
            activeWarning: displayWarning,
            frameImage: rewindThumb,
            isIndoor: isIndoor
        )
        historyBuffer.append(snap)
        if historyBuffer.count > maxBufferCount {
            historyBuffer.removeFirst()
        }
        if let first = historyBuffer.first {
            maxAvailableRewind = max(0, snap.elapsedSeconds - first.elapsedSeconds)
        }
        if rewindOffsetSeconds == 0.0 {
            displayedSnapshot = snap
        }
    }

    private func evaluateSimGroundTruth(against modelEntities: [TrackedEntity]) -> [SimGroundTruthEntity] {
        guard activeSimulationMode else { return [] }
        let modelObstacles = modelEntities.filter { $0.entityType == "obstacle" }

        return passiveSimGroundTruth.map { gt in
            var updated = gt
            if let closest = modelObstacles.min(by: {
                hypot($0.xMeters - gt.xMeters, $0.yMeters - gt.yMeters) <
                hypot($1.xMeters - gt.xMeters, $1.yMeters - gt.yMeters)
            }) {
                let dist = hypot(closest.xMeters - gt.xMeters, closest.yMeters - gt.yMeters)
                if dist <= groundTruthMatchRadiusMeters {
                    updated.detectedAsLabel = closest.label
                    if canonicalMatch(gtLabel: gt.trueLabel, modelLabel: closest.label) {
                        updated.matchState = .detected
                    } else {
                        updated.matchState = .misclassified
                    }
                    return updated
                }
            }
            updated.matchState = .undetected
            updated.detectedAsLabel = nil
            return updated
        }
    }

    private func canonicalMatch(gtLabel: String, modelLabel: String) -> Bool {
        let g = gtLabel.lowercased().replacingOccurrences(of: "_", with: " ")
        let m = modelLabel.lowercased().replacingOccurrences(of: "_", with: " ")
        if g == m || g.contains(m) || m.contains(g) { return true }
        if (g.contains("fence") || g.contains("gate")) && (m.contains("fence") || m.contains("gate")) { return true }
        if g.contains("branch") && m.contains("branch") { return true }
        if g.contains("sign") && m.contains("sign") { return true }
        if g.contains("scooter") && m.contains("scooter") { return true }
        if g.contains("barrel") && m.contains("barrel") { return true }
        return false
    }

    private func buildTrackedEntity(key: String, state: TrackState, isBlindSpotMemory: Bool) -> TrackedEntity {
        let closingSpeed = -state.vy
        let tcpa = closingSpeed > 0.2 ? (state.y / closingSpeed) : 99.0
        let inCorridor = abs(state.x) < (0.48 + state.widthMeters * 0.5)
        let isObstacleRisk = (state.entityType == "obstacle") && state.y > -0.4 && inCorridor && (state.y < 6.0 || tcpa < 4.5)

        // Hide the 2D camera HUD bounding box once the obstacle is out of camera view in blind-spot memory,
        // while keeping it visible on the 2D ground-plane vector map!
        let hudRect = isBlindSpotMemory ? .zero : state.normRect

        return TrackedEntity(
            id: key,
            entityType: state.entityType,
            label: state.isWorker ? "construction worker" : state.label,
            xMeters: state.x,
            yMeters: state.y,
            vx: state.vx,
            vy: state.vy,
            widthMeters: state.widthMeters,
            heightMeters: state.heightMeters,
            confidence: state.confidence,
            normalizedRect: hudRect,
            trail: state.trail,
            isCollisionRisk: isObstacleRisk,
            isWorker: state.isWorker
        )
    }

    /// Evaluates candidate lateral steps while respecting obstacles both ahead (`y > 0`) AND
    /// currently beside the user in short-term blind-spot memory (`y in -0.75m .. +6.5m`).
    private func chooseClearestLateralStep(
        entities: [TrackedEntity],
        lockedDirection: String?
    ) -> (direction: String, paces: Int, hasClearPath: Bool) {
        let paceMeters = 0.55
        let sidewalkHalfWidth = 2.15
        let bodyRadius = 0.36

        let candidatePaces: [Int]
        if lockedDirection == "left" {
            candidatePaces = [-1, -2, -3]
        } else if lockedDirection == "right" {
            candidatePaces = [1, 2, 3]
        } else {
            candidatePaces = [1, -1, 2, -2, 3, -3]
        }

        var bestPaces = candidatePaces.first ?? 1
        var bestScore = -Double.greatestFiniteMagnitude
        var foundCollisionFreeCandidate = false

        // Include obstacles from -0.75m (beside/slightly behind user) up to +6.5m ahead!
        let activeObstacles = entities.filter { $0.entityType == "obstacle" && $0.yMeters > -0.75 && $0.yMeters < 6.5 }
        let lookaheadPeds = entities.filter { $0.entityType == "person" && $0.yMeters > -0.3 && $0.yMeters < 4.0 }

        // C_flow: reward the side pedestrians have been observed walking around obstacles on.
        var leftFlowStrength = 0.0
        var rightFlowStrength = 0.0
        if socialCuesEnabled {
            for obs in activeObstacles {
                if case let .passable(side, count) = socialVerdict(for: obs, among: activeObstacles) {
                    let strength = Double(min(count, 3))
                    if side == "left" { leftFlowStrength = max(leftFlowStrength, strength) }
                    if side == "right" { rightFlowStrength = max(rightFlowStrength, strength) }
                }
            }
        }

        for p in candidatePaces {
            let candRelX = Double(p) * paceMeters
            let projectedWorldX = currentEgoOffsetX + candRelX

            let curbMargin = sidewalkHalfWidth - abs(projectedWorldX)
            if curbMargin < 0.20 {
                continue
            }

            var score = curbMargin * 0.30 - Double(abs(p)) * 0.90
            var hitsAnyObstacle = false

            for obs in activeObstacles {
                let unc = lateralUncertainty(for: obs)
                let halfObsW = (obs.widthMeters * 0.5) + bodyRadius + unc
                // Also check if stepping from 0 -> candRelX sweeps directly through an obstacle beside us (y < 2.2m)
                let minSweepX = min(0.0, candRelX) - bodyRadius
                let maxSweepX = max(0.0, candRelX) + bodyRadius
                let sweepsThroughSideObstacle = (obs.yMeters < 2.2) &&
                    ((obs.xMeters + obs.widthMeters * 0.5 + unc) > minSweepX) &&
                    ((obs.xMeters - obs.widthMeters * 0.5 - unc) < maxSweepX)

                let lateralGap = abs(candRelX - obs.xMeters) - halfObsW
                let effectiveDist = max(0.6, abs(obs.yMeters))
                let proximityWeight = 4.2 / effectiveDist

                if lateralGap < 0.0 || sweepsThroughSideObstacle {
                    hitsAnyObstacle = true
                    score -= (18.0 + abs(min(0.0, lateralGap)) * 10.0) * proximityWeight
                } else {
                    score += min(0.55, lateralGap) * 2.5 * proximityWeight
                }
            }

            if !hitsAnyObstacle {
                foundCollisionFreeCandidate = true
            }

            if candRelX < 0 {
                score += 2.0 * leftFlowStrength
            } else if candRelX > 0 {
                score += 2.0 * rightFlowStrength
            }

            for ped in lookaheadPeds {
                let lateralGap = abs(candRelX - ped.xMeters) - 0.45
                if lateralGap < 0.0 {
                    score -= 1.8 / max(1.0, ped.yMeters)
                }
            }

            if score > bestScore {
                bestScore = score
                bestPaces = p
            }
        }

        let dir = bestPaces >= 0 ? "right" : "left"
        return (
            direction: dir,
            paces: max(1, min(3, abs(bestPaces))),
            hasClearPath: foundCollisionFreeCandidate
        )
    }

    private func downscaleForRewind(_ image: CGImage?, targetWidth: Int) -> CGImage? {
        guard let image = image, image.width > 0, image.height > 0 else { return nil }
        let scale = CGFloat(targetWidth) / CGFloat(image.width)
        let w = targetWidth
        let h = max(1, Int(CGFloat(image.height) * scale))

        guard let colorSpace = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }

        ctx.interpolationQuality = .low
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? image
    }

    /// Velocity-predicted nearest-neighbor track association (prevents track-swapping between pedestrians & cones)
    private func matchOrCreateTrackKey(
        entityType: String,
        label: String,
        x: Double,
        y: Double,
        now: TimeInterval,
        alreadyMatched: Set<String>,
        fallbackIndex: Int
    ) -> String {
        var bestKey: String?
        var bestDist = (entityType == "person") ? 0.95 : 1.15

        for (key, state) in trackStates where state.entityType == entityType && !alreadyMatched.contains(key) {
            let dt = max(0.0, min(0.4, now - state.lastUpdated))
            let predX = state.x + state.vx * dt
            let predY = state.y + state.vy * dt
            let d = hypot(predX - x, predY - y)
            if d < bestDist {
                bestDist = d
                bestKey = key
            }
        }
        return bestKey ?? "\(entityType)_\(label)_\(UUID().uuidString.prefix(4))_\(fallbackIndex)"
    }

    // MARK: - Pause & Rewind Controls (Resumes Live Simulation From Exact Rewound Point)

    func togglePause() {
        if isPaused {
            // If we are rewound to an earlier point in time, restore the physics engine to that exact snapshot!
            if rewindOffsetSeconds < -0.05, let latest = historyBuffer.last {
                let targetElapsed = latest.elapsedSeconds + rewindOffsetSeconds
                if let idx = historyBuffer.indices.min(by: {
                    abs(historyBuffer[$0].elapsedSeconds - targetElapsed) < abs(historyBuffer[$1].elapsedSeconds - targetElapsed)
                }) {
                    let targetSnap = historyBuffer[idx]
                    // Keep all history up to and including `idx` (so you can still rewind all the way to 0s!)
                    // and discard only the future frames after `idx` that are now being replaced by the new play-forward run.
                    historyBuffer = Array(historyBuffer[0...idx])
                    displayedSnapshot = targetSnap
                    simulatedDistance = targetSnap.userDistance
                    currentEgoOffsetX = targetSnap.simState.egoX
                    previousEgoOffsetX = targetSnap.simState.egoX
                    latestSimPoseState = targetSnap.simState
                    trackStates.removeAll()
                    committedAvoidDirection = nil
                    if let first = historyBuffer.first {
                        maxAvailableRewind = max(0, targetSnap.elapsedSeconds - first.elapsedSeconds)
                    }
                    onRestoreEngineState?(targetSnap.simState)
                }
            }
            rewindOffsetSeconds = 0.0
            isPaused = false
        } else {
            isPaused = true
        }
    }

    func scrubTo(offsetSeconds: Double) {
        guard let latest = historyBuffer.last else { return }
        let clampedOffset = min(0.0, max(-maxAvailableRewind, offsetSeconds))
        rewindOffsetSeconds = clampedOffset

        if clampedOffset < -0.05 {
            isPaused = true
        }

        let targetElapsed = latest.elapsedSeconds + clampedOffset
        if let closest = historyBuffer.min(by: { abs($0.elapsedSeconds - targetElapsed) < abs($1.elapsedSeconds - targetElapsed) }) {
            displayedSnapshot = closest
        }
    }

    func stepBackward(seconds: Double = 5.0) {
        scrubTo(offsetSeconds: rewindOffsetSeconds - seconds)
    }

    func jumpToLive() {
        rewindOffsetSeconds = 0.0
        isPaused = false
        if let latest = historyBuffer.last {
            displayedSnapshot = latest
            onRestoreEngineState?(latest.simState)
        }
    }

    private func startNewCSVSession() {
        // Logging goes through VectorFieldLogger so the file lands in Documents/VectorFields/,
        // which is the folder the Playback screen reads. Touching .shared starts the session.
        _ = VectorFieldLogger.shared
    }

    /// CSV columns 0-10 keep the original layout (x,y = normalized image-box center) so the existing
    /// Playback screen still parses them. Columns 11-14 add the metric ground-plane position,
    /// class label and confidence needed for offline replay of the arbiter.
    private func appendCSVRow(timestamp: TimeInterval, entity: TrackedEntity, normRect: CGRect, userSpeed: Double, userDistance: Double) {
        let row = String(
            format: "%.3f,%@,%@,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.2f,%.2f,%.3f,%.3f,%@,%.3f\n",
            timestamp,
            entity.entityType,
            entity.id,
            normRect.midX,
            normRect.midY,
            entity.vx,
            entity.vy,
            normRect.width,
            normRect.height,
            userSpeed,
            userDistance,
            entity.xMeters,
            entity.yMeters,
            entity.label,
            Double(entity.confidence)
        )
        VectorFieldLogger.shared.appendRow(row)
    }
}
