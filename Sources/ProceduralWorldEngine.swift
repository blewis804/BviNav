import Foundation
import CoreGraphics
import CoreVideo
import Vision
import SwiftUI
import UIKit

@MainActor
final class ProceduralWorldEngine: ObservableObject {
    @Published var isRunning: Bool = false
    @Published var currentSeed: Int = 0
    @Published var scenarioSummary: String = ""

    private var simTimer: DispatchSourceTimer?
    private let renderQueue = DispatchQueue(label: "com.bvinav.simRenderQueue", qos: .userInteractive)
    private let visionQueue = DispatchQueue(label: "com.bvinav.simVisionQueue", qos: .userInitiated)
    private var core: SimulationCore?

    func startNewWorld(cameraManager: CameraManager, arbiter: NavigationArbiter) {
        stop(cameraManager: cameraManager, arbiter: arbiter, keepMode: true)

        let seed = Int.random(in: 10000...99999)
        self.currentSeed = seed
        self.isRunning = true

        arbiter.activeSimulationMode = true
        arbiter.jumpToLive()
        arbiter.clearCurrentDetections()

        let newCore = SimulationCore(seed: seed, visionQueue: visionQueue)
        self.core = newCore
        self.scenarioSummary = newCore.summary
        cameraManager.connectionStatus = "Sim #\(seed): \(newCore.summary)"

        // Restore physics state on renderQueue when Play is pressed from a rewound timestamp
        arbiter.onRestoreEngineState = { [weak self, weak newCore] state in
            guard let self = self, let sim = newCore else { return }
            self.renderQueue.async {
                sim.restoreState(from: state)
            }
        }

        let timer = DispatchSource.makeTimerSource(queue: renderQueue)
        timer.schedule(deadline: .now(), repeating: .milliseconds(33)) // 30 FPS
        timer.setEventHandler { [weak newCore, weak cameraManager, weak arbiter] in
            guard let sim = newCore, let cam = cameraManager else { return }
            sim.tickFrame(cameraManager: cam, arbiter: arbiter)
        }
        self.simTimer = timer
        timer.resume()
    }

    func stop(cameraManager: CameraManager, arbiter: NavigationArbiter, keepMode: Bool = false) {
        simTimer?.cancel()
        simTimer = nil
        core?.isActive = false
        core = nil
        isRunning = false
        arbiter.onRestoreEngineState = nil

        if !keepMode {
            arbiter.activeSimulationMode = false
            arbiter.resetToIndoorDefault()
            cameraManager.currentFrame = nil
            cameraManager.connectionStatus = "Simulation ended"
        }
    }

    func syncPausedState(_ paused: Bool) {
        core?.isPausedByRewind = paused
    }

    func applyNavigationDirective(_ directive: NavigationDirective) {
        core?.applyDirective(directive)
    }
}

// MARK: - Off-Main-Actor Physics, Smooth Strafing & Stateful Rewind Restoration

private final class SimulationCore: @unchecked Sendable {
    enum SegmentKind: String {
        case openSidewalk = "Open"
        case partialLeft = "Partial-L"
        case partialRight = "Partial-R"
        case fullClosure = "Closed"
    }

    struct RouteSegment {
        let kind: SegmentKind
        let startY: Double
        let endY: Double
        let paletteIndex: Int
    }

    struct SimObstacle {
        let id: Int
        let label: String
        let x: Double
        let y: Double
        let zBottom: Double
        let w: Double
        let h: Double
        let color: CGColor
        let sprite: CGImage?
        let isFullClosureBarrier: Bool
        let flipHorizontal: Bool
    }

    struct SimPedestrian {
        let id: String
        var x: Double
        var y: Double
        let homeX: Double
        var vx: Double
        var vy: Double
        var vxGoal: Double
        var vyGoal: Double
        let height: Double
        let width: Double
        let shirtColor: CGColor
        let pantsColor: CGColor
        let skinColor: CGColor
        let phase: Double
        let sprite: CGImage?
        var isSameDirection: Bool
        let isDog: Bool
        var turnedAroundAtClosure: Bool
    }

    struct WorldCollisionRecord {
        let obstacleId: Int
        let label: String
        let simTimeSeconds: Double
        let worldX: Double
        let worldY: Double
    }

    struct ThemePalette {
        let name: String
        let sky: CGColor
        let ground: CGColor
        let grass: CGColor
        let shadowAlpha: CGFloat
    }

    var isActive: Bool = true
    var isPausedByRewind: Bool = false
    let summary: String

    private let visionQueue: DispatchQueue
    private var pedestrians: [SimPedestrian] = []
    private var obstacles: [SimObstacle] = []
    private var segments: [RouteSegment] = []
    private let palettes: [ThemePalette]
    private let sidewalkHalfW: Double
    private let maxEgoSpeed: Double
    private var currentEgoSpeed: Double

    // Ego pose & smooth lateral strafing state
    private var egoX: Double = 0.0
    private var targetEgoX: Double = 0.0
    private var dodgeAnchorX: Double? = nil
    private var lastDodgeDirection: String? = nil
    private var egoY: Double = 0.0
    private var egoYaw: Double = 0.0
    private var targetEgoYaw: Double = 0.0
    private var hasTurnedAround: Bool = false
    private var didClearBoxesOnTurn: Bool = false
    private var hasCompletedOpenRun: Bool = false
    private let hasFullClosure: Bool
    private let fullClosureY: Double
    private let routeEndY: Double

    private var collidedObstacleIds = Set<Int>()
    private var collisionHistory: [WorldCollisionRecord] = []
    private var activeImpactFlashUntil: Double = -1.0
    private var activeImpactLabel: String = ""

    private var simTime: Double = 0.0
    private var lastVisionTimestamp: TimeInterval = 0
    private var isProcessingVision = false

    private let width = 960
    private let height = 960
    private let eyeHeight = 1.62
    private let focalPx = 760.0
    private let paceWidthMeters = 0.55

    init(seed: Int, visionQueue: DispatchQueue) {
        self.visionQueue = visionQueue
        var rng = SeededGenerator(seed: UInt64(seed))

        var personSprites: [CGImage] = []
        for idx in 1...8 {
            if let img = Self.loadBundledSprite(named: "sim_person_\(idx)") {
                personSprites.append(img)
            }
        }
        let dogSprite = Self.loadBundledSprite(named: "sim_dog")

        let obstacleSprites: [String: CGImage] = [
            "barrier": Self.loadBundledSprite(named: "sim_barrier"),
            "barrel": Self.loadBundledSprite(named: "sim_barrel"),
            "trash_can": Self.loadBundledSprite(named: "sim_trash_can"),
            "bench": Self.loadBundledSprite(named: "sim_bench"),
            "hydrant": Self.loadBundledSprite(named: "sim_hydrant"),
            "bollard": Self.loadBundledSprite(named: "sim_bollard"),
            "planter": Self.loadBundledSprite(named: "sim_planter"),
            "a_frame_sign": Self.loadBundledSprite(named: "sim_a_frame_sign"),
            "bicycle": Self.loadBundledSprite(named: "sim_bicycle"),
            "scooter": Self.loadBundledSprite(named: "sim_scooter"),
            "tree_branch": Self.loadBundledSprite(named: "sim_low_branch"),
            "construction_fence": Self.loadBundledSprite(named: "sim_construction_fence"),
            "cone": Self.loadBundledSprite(named: "sim_cone")
        ].compactMapValues { $0 }

        self.palettes = [
            ThemePalette(
                name: "Midday",
                sky: CGColor(red: 0.53, green: 0.77, blue: 0.94, alpha: 1),
                ground: CGColor(red: 0.48, green: 0.49, blue: 0.51, alpha: 1),
                grass: CGColor(red: 0.27, green: 0.52, blue: 0.29, alpha: 1),
                shadowAlpha: 0.42
            ),
            ThemePalette(
                name: "Overcast",
                sky: CGColor(red: 0.76, green: 0.78, blue: 0.80, alpha: 1),
                ground: CGColor(red: 0.42, green: 0.42, blue: 0.44, alpha: 1),
                grass: CGColor(red: 0.24, green: 0.43, blue: 0.26, alpha: 1),
                shadowAlpha: 0.24
            ),
            ThemePalette(
                name: "Golden Hour",
                sky: CGColor(red: 0.94, green: 0.68, blue: 0.52, alpha: 1),
                ground: CGColor(red: 0.49, green: 0.43, blue: 0.40, alpha: 1),
                grass: CGColor(red: 0.33, green: 0.45, blue: 0.22, alpha: 1),
                shadowAlpha: 0.48
            ),
            ThemePalette(
                name: "Morning",
                sky: CGColor(red: 0.68, green: 0.82, blue: 0.92, alpha: 1),
                ground: CGColor(red: 0.45, green: 0.46, blue: 0.48, alpha: 1),
                grass: CGColor(red: 0.29, green: 0.50, blue: 0.31, alpha: 1),
                shadowAlpha: 0.35
            )
        ]

        let halfW = 2.25
        let speed = Double.random(in: 1.15...1.32, using: &rng)
        self.sidewalkHalfW = halfW
        self.maxEgoSpeed = speed
        self.currentEgoSpeed = speed

        let spawnFullClosure = Double.random(in: 0.0...1.0, using: &rng) < 0.20
        self.hasFullClosure = spawnFullClosure

        var selectedStages: [SegmentKind]
        if spawnFullClosure {
            selectedStages = [.openSidewalk, .partialRight, .openSidewalk]
            if Bool.random(using: &rng) {
                selectedStages[1] = .partialLeft
            }
            selectedStages.shuffle(using: &rng)
        } else {
            selectedStages = [.openSidewalk, .openSidewalk, .openSidewalk, .partialRight, .partialLeft]
            selectedStages.shuffle(using: &rng)
        }

        var cursorY = 0.0
        var builtSegments: [RouteSegment] = []
        for (idx, kind) in selectedStages.enumerated() {
            let segLen = Double.random(in: 18.0...26.0, using: &rng)
            let pIdx = (seed + idx) % palettes.count
            builtSegments.append(RouteSegment(kind: kind, startY: cursorY, endY: cursorY + segLen, paletteIndex: pIdx))
            cursorY += segLen
        }

        if spawnFullClosure {
            let closureDistance = cursorY + 4.0
            self.fullClosureY = closureDistance
            self.routeEndY = closureDistance
            builtSegments.append(RouteSegment(
                kind: .fullClosure,
                startY: cursorY,
                endY: closureDistance + 25.0,
                paletteIndex: (seed + selectedStages.count) % palettes.count
            ))
        } else {
            self.fullClosureY = 9999.0
            self.routeEndY = cursorY
        }
        self.segments = builtSegments

        let streetSpecs: [(String, Double, Double, CGColor)] = [
            ("bench", 1.55, 0.90, CGColor(red: 0.52, green: 0.34, blue: 0.22, alpha: 1)),
            ("trash_can", 0.70, 1.00, CGColor(red: 0.22, green: 0.50, blue: 0.25, alpha: 1)),
            ("hydrant", 0.50, 0.82, CGColor(red: 0.84, green: 0.16, blue: 0.16, alpha: 1)),
            ("bollard", 0.38, 0.92, CGColor(red: 0.92, green: 0.76, blue: 0.12, alpha: 1)),
            ("planter", 1.60, 1.02, CGColor(red: 0.38, green: 0.52, blue: 0.32, alpha: 1)),
            ("a_frame_sign", 0.65, 0.92, CGColor(red: 0.95, green: 0.80, blue: 0.14, alpha: 1)),
            ("bicycle", 1.45, 1.05, CGColor(red: 0.25, green: 0.45, blue: 0.75, alpha: 1)),
            ("scooter", 0.55, 1.10, CGColor(red: 0.20, green: 0.22, blue: 0.25, alpha: 1))
        ]

        var nextObsId = 1
        var placedLowBranch = false

        for seg in builtSegments {
            switch seg.kind {
            case .openSidewalk:
                var shuffledSpecs = streetSpecs
                shuffledSpecs.shuffle(using: &rng)
                let count = Int.random(in: 2...3, using: &rng)
                let stepY = (seg.endY - seg.startY) / Double(count + 1)

                for i in 0..<count {
                    let oy = max(5.0, seg.startY + stepY * Double(i + 1))

                    if !placedLowBranch && i == 0 {
                        placedLowBranch = true
                        let rightSide = Bool.random(using: &rng)
                        let bx = rightSide ? 0.90 : -0.90
                        self.obstacles.append(SimObstacle(
                            id: nextObsId,
                            label: "tree_branch",
                            x: bx,
                            y: oy,
                            zBottom: 1.18,
                            w: 1.70,
                            h: 0.85,
                            color: CGColor(red: 0.20, green: 0.55, blue: 0.22, alpha: 1),
                            sprite: obstacleSprites["tree_branch"],
                            isFullClosureBarrier: false,
                            flipHorizontal: !rightSide
                        ))
                        nextObsId += 1
                        continue
                    }

                    let spec = shuffledSpecs[i % shuffledSpecs.count]
                    let side = (i % 2 == 0) ? 1.0 : -1.0
                    let encroaching = Bool.random(using: &rng)
                    let ox = side * (encroaching ? Double.random(in: 0.35...0.75, using: &rng) : Double.random(in: 1.05...1.50, using: &rng))

                    self.obstacles.append(SimObstacle(
                        id: nextObsId,
                        label: spec.0,
                        x: ox,
                        y: oy,
                        zBottom: 0.0,
                        w: spec.1,
                        h: spec.2,
                        color: spec.3,
                        sprite: obstacleSprites[spec.0],
                        isFullClosureBarrier: false,
                        flipHorizontal: false
                    ))
                    nextObsId += 1
                }

            case .partialRight, .partialLeft:
                let sideSign = (seg.kind == .partialRight) ? 1.0 : -1.0
                var yPos = max(6.5, seg.startY + 2.0)
                var stepIdx = 0
                while yPos < seg.endY - 2.0 {
                    self.obstacles.append(SimObstacle(
                        id: nextObsId,
                        label: "construction_fence",
                        x: sideSign * 1.10,
                        y: yPos,
                        zBottom: 0.0,
                        w: 1.55,
                        h: 1.55,
                        color: CGColor(red: 0.95, green: 0.45, blue: 0.10, alpha: 1),
                        sprite: obstacleSprites["construction_fence"],
                        isFullClosureBarrier: false,
                        flipHorizontal: false
                    ))
                    nextObsId += 1

                    let useBarrel = (stepIdx % 2 == 1) && (obstacleSprites["barrel"] != nil)
                    self.obstacles.append(SimObstacle(
                        id: nextObsId,
                        label: useBarrel ? "barrel" : "cone",
                        x: sideSign * 0.32,
                        y: yPos + 1.6,
                        zBottom: 0.0,
                        w: useBarrel ? 0.62 : 0.45,
                        h: useBarrel ? 0.92 : 0.78,
                        color: CGColor(red: 0.95, green: 0.30, blue: 0.0, alpha: 1),
                        sprite: obstacleSprites[useBarrel ? "barrel" : "cone"],
                        isFullClosureBarrier: false,
                        flipHorizontal: false
                    ))
                    nextObsId += 1

                    yPos += Double.random(in: 6.5...8.5, using: &rng)
                    stepIdx += 1
                }

            case .fullClosure:
                for offset in [-1.50, 0.0, 1.50] {
                    self.obstacles.append(SimObstacle(
                        id: nextObsId,
                        label: "construction_fence",
                        x: offset,
                        y: fullClosureY,
                        zBottom: 0.0,
                        w: 1.65,
                        h: 1.60,
                        color: CGColor(red: 0.95, green: 0.45, blue: 0.10, alpha: 1),
                        sprite: obstacleSprites["construction_fence"],
                        isFullClosureBarrier: true,
                        flipHorizontal: false
                    ))
                    nextObsId += 1
                }
                for (idx, markerX) in [-1.35, -0.45, 0.45, 1.35].enumerated() {
                    let useBarrel = (idx == 0 || idx == 3) && (obstacleSprites["barrel"] != nil)
                    self.obstacles.append(SimObstacle(
                        id: nextObsId,
                        label: useBarrel ? "barrel" : "cone",
                        x: markerX,
                        y: fullClosureY - 1.1,
                        zBottom: 0.0,
                        w: useBarrel ? 0.62 : 0.45,
                        h: useBarrel ? 0.92 : 0.78,
                        color: CGColor(red: 0.95, green: 0.30, blue: 0.0, alpha: 1),
                        sprite: obstacleSprites[useBarrel ? "barrel" : "cone"],
                        isFullClosureBarrier: true,
                        flipHorizontal: false
                    ))
                    nextObsId += 1
                }
            }
        }

        let shirts: [CGColor] = [
            CGColor(red: 0.18, green: 0.34, blue: 0.72, alpha: 1),
            CGColor(red: 0.76, green: 0.24, blue: 0.20, alpha: 1),
            CGColor(red: 0.20, green: 0.58, blue: 0.32, alpha: 1),
            CGColor(red: 0.52, green: 0.32, blue: 0.68, alpha: 1)
        ]
        let pants: [CGColor] = [
            CGColor(red: 0.20, green: 0.22, blue: 0.28, alpha: 1),
            CGColor(red: 0.38, green: 0.29, blue: 0.22, alpha: 1)
        ]
        let skins = [CGColor(red: 0.86, green: 0.70, blue: 0.58, alpha: 1)]

        let pedCount = Int.random(in: 10...14, using: &rng)
        for i in 0..<pedCount {
            let isSameDir = (i % 2 == 0)
            var px: Double
            let py: Double
            let vyg: Double

            if isSameDir {
                let onRight = Double.random(in: 0.0...1.0, using: &rng) < 0.88
                px = onRight ? Double.random(in: 0.45...1.60, using: &rng) : Double.random(in: -1.60 ... -0.50, using: &rng)
                py = Double.random(in: 4.0...max(20.0, routeEndY - 8.0), using: &rng)
                let isFaster = Double.random(in: 0.0...1.0, using: &rng) < 0.80
                vyg = isFaster ? Double.random(in: 1.48...1.85, using: &rng) : Double.random(in: 0.80...0.98, using: &rng)
            } else {
                let onLeft = Double.random(in: 0.0...1.0, using: &rng) < 0.88
                px = onLeft ? Double.random(in: -1.60 ... -0.45, using: &rng) : Double.random(in: 0.50...1.60, using: &rng)
                py = Double.random(in: 8.0...max(22.0, routeEndY - 3.0), using: &rng)
                vyg = -Double.random(in: 0.95...1.35, using: &rng)
            }

            for obs in obstacles where obs.zBottom < 1.0 {
                if abs(py - obs.y) < 1.5 && abs(px - obs.x) < (obs.w * 0.5 + 0.45) {
                    px = obs.x >= 0 ? max(-1.65, obs.x - obs.w * 0.5 - 0.55) : min(1.65, obs.x + obs.w * 0.5 + 0.55)
                }
            }

            let isDogAgent = (i == 1 && dogSprite != nil)
            let sprite = isDogAgent ? dogSprite : (personSprites.isEmpty ? nil : personSprites[i % personSprites.count])
            self.pedestrians.append(SimPedestrian(
                id: isDogAgent ? "dog_\(i)" : "ped_\(i)",
                x: px,
                y: py,
                homeX: px,
                vx: 0.0,
                vy: vyg,
                vxGoal: 0.0,
                vyGoal: vyg,
                height: isDogAgent ? 0.62 : Double.random(in: 1.55...1.82, using: &rng),
                width: isDogAgent ? 0.42 : 0.55,
                shirtColor: shirts[i % shirts.count],
                pantsColor: pants[i % pants.count],
                skinColor: skins[0],
                phase: Double.random(in: 0...(2 * .pi), using: &rng),
                sprite: sprite,
                isSameDirection: isSameDir,
                isDog: isDogAgent,
                turnedAroundAtClosure: false
            ))
        }

        let orderText = selectedStages.map { $0.rawValue }.joined(separator: "→")
        if spawnFullClosure {
            self.summary = "\(orderText)→Closed (\(Int(fullClosureY))m)"
        } else {
            self.summary = "\(orderText) (\(Int(routeEndY))m)"
        }
    }

    /// Restores full physics state when resuming playback from a rewound snapshot
    func restoreState(from state: SimEnginePoseState) {
        self.egoX = state.egoX
        self.egoY = state.egoY
        self.egoYaw = state.egoYaw
        self.simTime = state.simTime
        self.hasTurnedAround = state.hasTurnedAround
        self.hasCompletedOpenRun = (!hasFullClosure && state.egoY >= routeEndY)
        self.didClearBoxesOnTurn = state.hasTurnedAround || self.hasCompletedOpenRun
        self.targetEgoX = state.egoX
        self.dodgeAnchorX = nil
        self.lastDodgeDirection = nil
        self.targetEgoYaw = state.hasTurnedAround ? .pi : 0.0
        self.currentEgoSpeed = (self.hasTurnedAround || self.hasCompletedOpenRun) ? 0.0 : self.maxEgoSpeed

        // Roll back collision log to match the rewound timestamp
        self.collisionHistory.removeAll { $0.simTimeSeconds > state.simTime }
        self.collidedObstacleIds = Set(self.collisionHistory.map { $0.obstacleId })
        self.activeImpactFlashUntil = -1.0

        for pSnap in state.pedestrians {
            if let idx = pedestrians.firstIndex(where: { $0.id == pSnap.id }) {
                pedestrians[idx].x = pSnap.x
                pedestrians[idx].y = pSnap.y
                pedestrians[idx].vx = pSnap.vx
                pedestrians[idx].vy = pSnap.vy
                pedestrians[idx].turnedAroundAtClosure = pSnap.turnedAroundAtClosure
            }
        }
    }

    func applyDirective(_ directive: NavigationDirective) {
        guard !hasTurnedAround, !hasCompletedOpenRun else { return }

        switch directive {
        case .clear:
            dodgeAnchorX = nil
            lastDodgeDirection = nil

        case .moveLateral(let direction, let paces):
            if lastDodgeDirection != direction {
                dodgeAnchorX = egoX
                lastDodgeDirection = direction
            }
            let anchor = dodgeAnchorX ?? egoX
            let sign = (direction == "right") ? 1.0 : -1.0
            let stepMeters = Double(paces) * paceWidthMeters
            let desiredX = anchor + sign * stepMeters
            targetEgoX = min(sidewalkHalfW - 0.30, max(-sidewalkHalfW + 0.30, desiredX))

        case .turnAroundRoadClosed:
            triggerTurnAroundAndStop()
        }
    }

    private func triggerTurnAroundAndStop() {
        guard !hasTurnedAround else { return }
        hasTurnedAround = true
        targetEgoYaw = .pi
        currentEgoSpeed = 0.0
    }

    func tickFrame(cameraManager: CameraManager, arbiter: NavigationArbiter?) {
        guard isActive, !isPausedByRewind else { return }

        let dt = 1.0 / 30.0
        simTime += dt

        if hasFullClosure {
            if !hasTurnedAround && egoY >= (fullClosureY - 3.2) {
                triggerTurnAroundAndStop()
            }
        } else if !hasCompletedOpenRun && egoY >= routeEndY {
            hasCompletedOpenRun = true
            currentEgoSpeed = 0.0
        }

        // Gradual human walking lateral pace (~0.65 m/s max lateral velocity while walking forward)
        let maxLateralStep = 0.65 * dt
        let diffX = targetEgoX - egoX
        if abs(diffX) <= maxLateralStep {
            egoX = targetEgoX
        } else {
            egoX += (diffX > 0 ? maxLateralStep : -maxLateralStep)
        }

        egoYaw += (targetEgoYaw - egoYaw) * min(1.0, dt * 3.2)

        if !hasTurnedAround && !hasCompletedOpenRun {
            currentEgoSpeed = maxEgoSpeed
            egoY += currentEgoSpeed * dt
            checkUserObstacleCollisions()
        } else {
            currentEgoSpeed = 0.0
        }

        stepSocialForce(dt: dt)

        guard let (cleanPixelBuffer, displayCGImage) = renderPixelBufferAndImage() else { return }

        let latestCollisionBanner = buildCollisionAuditBanner()
        let shouldClearTurnBoxes = (hasTurnedAround || hasCompletedOpenRun) && !didClearBoxesOnTurn
        if shouldClearTurnBoxes {
            didClearBoxesOnTurn = true
        }

        let cosYaw = cos(egoYaw)
        let sinYaw = sin(egoYaw)
        var gtList: [SimGroundTruthEntity] = []
        for obs in obstacles {
            let dx = obs.x - egoX
            let dy = obs.y - egoY
            let rx = dx * cosYaw - dy * sinYaw
            let ry = dx * sinYaw + dy * cosYaw
            if ry > -2.0 && ry < 13.5 && abs(rx) < 4.0 {
                let cleanLabel = obs.label.replacingOccurrences(of: "_", with: " ")
                gtList.append(SimGroundTruthEntity(
                    id: "gt_\(obs.id)",
                    trueLabel: cleanLabel,
                    xMeters: rx,
                    yMeters: ry,
                    widthMeters: obs.w,
                    heightMeters: obs.h,
                    matchState: .undetected,
                    detectedAsLabel: nil
                ))
            }
        }

        let poseState = SimEnginePoseState(
            egoX: egoX,
            egoY: egoY,
            egoYaw: egoYaw,
            simTime: simTime,
            speed: currentEgoSpeed,
            hasTurnedAround: hasTurnedAround,
            pedestrians: pedestrians.map {
                PedestrianSnapshot(id: $0.id, x: $0.x, y: $0.y, vx: $0.vx, vy: $0.vy, turnedAroundAtClosure: $0.turnedAroundAtClosure)
            },
            collidedObstacleIds: collidedObstacleIds
        )

        DispatchQueue.main.async { [weak self, weak cameraManager, weak arbiter] in
            guard let self = self, self.isActive, !self.isPausedByRewind else { return }
            cameraManager?.currentFrame = displayCGImage
            cameraManager?.activePixelBuffer = cleanPixelBuffer
            arbiter?.currentEgoOffsetX = poseState.egoX
            arbiter?.latestSimPoseState = poseState
            arbiter?.passiveWorldCollisionBanner = latestCollisionBanner
            arbiter?.passiveSimGroundTruth = gtList

            if shouldClearTurnBoxes {
                arbiter?.clearLiveBoxesAfterTurnAround()
            }
        }

        guard !hasTurnedAround, !hasCompletedOpenRun else { return }

        let now = Date().timeIntervalSince1970
        if now - lastVisionTimestamp >= 0.13 && !isProcessingVision, let yoloReq = cameraManager.yoloRequest {
            isProcessingVision = true
            lastVisionTimestamp = now

            visionQueue.async { [weak self] in
                defer { self?.isProcessingVision = false }
                let handler = VNImageRequestHandler(cvPixelBuffer: cleanPixelBuffer, orientation: .up, options: [:])
                try? handler.perform([yoloReq])
            }
        }
    }

    private func checkUserObstacleCollisions() {
        let userBodyRadius = 0.28
        for obs in obstacles where !obs.isFullClosureBarrier {
            guard !collidedObstacleIds.contains(obs.id) else { continue }
            let dy = abs(egoY - obs.y)
            let dx = abs(egoX - obs.x)
            let halfW = (obs.w * 0.5) + userBodyRadius
            if dy < 0.48 && dx < halfW {
                collidedObstacleIds.insert(obs.id)
                let cleanName = obs.label.replacingOccurrences(of: "_", with: " ")
                let record = WorldCollisionRecord(
                    obstacleId: obs.id,
                    label: cleanName,
                    simTimeSeconds: simTime,
                    worldX: obs.x,
                    worldY: obs.y
                )
                collisionHistory.append(record)
                activeImpactFlashUntil = simTime + 1.8
                activeImpactLabel = cleanName.uppercased()
            }
        }
    }

    private func buildCollisionAuditBanner() -> String? {
        guard let latest = collisionHistory.last else { return nil }
        let ago = max(0.0, simTime - latest.simTimeSeconds)
        return String(format: "💥 Hit %@ (-%.1fs ago, total: %d)", latest.label, ago, collisionHistory.count)
    }

    private func stepSocialForce(dt: Double) {
        for i in pedestrians.indices {
            var p = pedestrians[i]

            // Critically damped lateral lane keeping so pedestrians walk straight without oscillation
            var fx = (p.homeX - p.x) * 1.4 - p.vx * 2.8
            var fy = (p.vyGoal - p.vy) / 0.45

            for j in pedestrians.indices where i != j {
                let other = pedestrians[j]
                let dx = p.x - other.x
                let dy = p.y - other.y
                let dist = hypot(dx, dy)
                if dist > 0.05 && dist < 2.0 {
                    let mag = 1.2 * exp((0.50 - dist) / 0.35)
                    fx += (dx / dist) * mag * 0.40
                    fy += (dy / dist) * mag * 0.30
                }
            }

            let walkDir: Double = p.vy >= 0 ? 1.0 : -1.0
            for obs in obstacles where obs.zBottom < 1.0 && !obs.isFullClosureBarrier {
                let forwardDist = (obs.y - p.y) * walkDir
                let lateralOffset = p.x - obs.x
                let safeHalfW = (obs.w * 0.5) + (p.width * 0.5) + 0.24

                if forwardDist > -0.2 && forwardDist < 3.2 && abs(lateralOffset) < safeHalfW {
                    let passLeftX = obs.x - safeHalfW
                    let passRightX = obs.x + safeHalfW
                    let goRight: Bool
                    if passLeftX < (-sidewalkHalfW + 0.25) {
                        goRight = true
                    } else if passRightX > (sidewalkHalfW - 0.25) {
                        goRight = false
                    } else {
                        goRight = lateralOffset >= 0
                    }
                    let steerDir = goRight ? 1.0 : -1.0
                    let urgency = (3.2 - max(0.0, forwardDist)) / 3.2
                    fx += steerDir * (3.2 + 2.5 * urgency)
                }
            }

            p.vx = min(0.55, max(-0.55, p.vx + fx * dt))
            p.vy = min(2.0, max(-1.8, p.vy + fy * dt))
            p.x += p.vx * dt
            p.y += p.vy * dt

            for obs in obstacles where obs.zBottom < 1.0 && !obs.isFullClosureBarrier {
                let minXDist = (obs.w * 0.5) + (p.width * 0.5) + 0.08
                let minYDist = 0.50
                let dx = p.x - obs.x
                let dy = p.y - obs.y
                if abs(dx) < minXDist && abs(dy) < minYDist {
                    let pushRight = (obs.x < 0) || (dx >= 0 && (obs.x + minXDist) < (sidewalkHalfW - 0.2))
                    p.x = pushRight ? (obs.x + minXDist) : (obs.x - minXDist)
                    p.vx = 0.0
                }
            }

            if hasFullClosure && p.isSameDirection && !p.turnedAroundAtClosure && p.y >= (fullClosureY - 2.4) {
                p.turnedAroundAtClosure = true
                p.isSameDirection = false
                p.vyGoal = -Double.random(in: 1.05...1.40)
                p.vy = p.vyGoal
                p.x = max(-sidewalkHalfW + 0.35, min(-0.35, p.x - 0.85))
            }

            p.x = min(sidewalkHalfW - 0.3, max(-sidewalkHalfW + 0.3, p.x))

            if !hasTurnedAround && !hasCompletedOpenRun {
                if !p.isSameDirection && p.y < egoY - 3.5 {
                    let respawnY = egoY + Double.random(in: 18.0...34.0)
                    if respawnY < fullClosureY - 4.0 {
                        p.y = respawnY
                        p.x = p.homeX
                        p.vx = 0.0
                        p.turnedAroundAtClosure = false
                    }
                } else if p.isSameDirection && p.y > egoY + 34.0 && !hasFullClosure {
                    p.y = egoY - Double.random(in: 2.0...5.0)
                    p.x = p.homeX
                    p.vx = 0.0
                }
            }
            pedestrians[i] = p
        }
    }

    private func activeSegmentPalette() -> ThemePalette {
        if let seg = segments.first(where: { egoY >= $0.startY && egoY < $0.endY }) {
            return palettes[seg.paletteIndex % palettes.count]
        }
        return palettes[0]
    }

    private func renderPixelBufferAndImage() -> (CVPixelBuffer, CGImage)? {
        let palette = activeSegmentPalette()

        var pbOut: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pbOut
        )
        guard let pixelBuffer = pbOut else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let baseAddr = CVPixelBufferGetBaseAddress(pixelBuffer),
              let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: baseAddr,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: CVPixelBufferGetBytesPerRow(pixelBuffer),
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }

        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1.0, y: -1.0)

        let w = CGFloat(width)
        let h = CGFloat(height)
        let cx = Double(width) / 2.0
        let bob = currentEgoSpeed > 0.01 ? sin(2.0 * .pi * 2.0 * simTime) : 0.0
        let camH = eyeHeight + 0.028 * bob
        let horizonY = Double(height) * 0.45 + 6.0 * bob

        let cosYaw = cos(egoYaw)
        let sinYaw = sin(egoYaw)

        func worldToCamera(wx: Double, wy: Double) -> (rx: Double, ry: Double) {
            let dx = wx - egoX
            let dy = wy - egoY
            let rx = dx * cosYaw - dy * sinYaw
            let ry = dx * sinYaw + dy * cosYaw
            return (rx, ry)
        }

        func projectWorld(wx: Double, wy: Double, z: Double) -> CGPoint? {
            let (rx, ry) = worldToCamera(wx: wx, wy: wy)
            guard ry > 0.4 else { return nil }
            let u = cx + (rx / ry) * focalPx
            let v = horizonY + ((camH - z) / ry) * focalPx
            return CGPoint(x: u, y: v)
        }

        ctx.setFillColor(palette.sky)
        ctx.fill(CGRect(x: 0, y: 0, width: w, height: CGFloat(horizonY)))
        ctx.setFillColor(palette.grass)
        ctx.fill(CGRect(x: 0, y: CGFloat(horizonY), width: w, height: h - CGFloat(horizonY)))

        ctx.setFillColor(CGColor(red: 0.16, green: 0.34, blue: 0.18, alpha: 0.85))
        let yawPan = egoYaw * 380.0
        for tx in stride(from: -400.0, through: Double(width) + 400.0, by: 68.0) {
            let screenX = tx - yawPan
            let treeW: CGFloat = 84
            let treeH: CGFloat = 46 + CGFloat(sin(tx * 0.07) * 14)
            ctx.fillEllipse(in: CGRect(x: CGFloat(screenX) - treeW / 2, y: CGFloat(horizonY) - treeH * 0.72, width: treeW, height: treeH))
        }

        let forwardSign = cosYaw >= 0 ? 1.0 : -1.0
        let nearWY = egoY + forwardSign * 0.6
        let farWY = egoY + forwardSign * 65.0
        if let pNL = projectWorld(wx: -sidewalkHalfW, wy: nearWY, z: 0),
           let pNR = projectWorld(wx: sidewalkHalfW, wy: nearWY, z: 0),
           let pFR = projectWorld(wx: sidewalkHalfW, wy: farWY, z: 0),
           let pFL = projectWorld(wx: -sidewalkHalfW, wy: farWY, z: 0) {
            ctx.setFillColor(palette.ground)
            ctx.beginPath()
            ctx.move(to: pNL)
            ctx.addLine(to: pNR)
            ctx.addLine(to: pFR)
            ctx.addLine(to: pFL)
            ctx.closePath()
            ctx.fillPath()

            ctx.setStrokeColor(CGColor(gray: 0.78, alpha: 1))
            ctx.setLineWidth(3.0)
            ctx.move(to: pNL); ctx.addLine(to: pFL); ctx.strokePath()
            ctx.move(to: pNR); ctx.addLine(to: pFR); ctx.strokePath()
        }

        ctx.setStrokeColor(CGColor(gray: 0.32, alpha: 0.75))
        ctx.setLineWidth(1.5)
        let startJ = floor((egoY - 36.0) / 2.0) * 2.0
        var jy = startJ
        while jy < egoY + 36.0 {
            if let jl = projectWorld(wx: -sidewalkHalfW, wy: jy, z: 0),
               let jr = projectWorld(wx: sidewalkHalfW, wy: jy, z: 0),
               jl.y >= 0 && jl.y < h {
                ctx.move(to: jl)
                ctx.addLine(to: jr)
                ctx.strokePath()
            }
            jy += 2.0
        }

        enum RenderItem {
            case person(Double, Double, SimPedestrian)
            case obstacle(Double, Double, SimObstacle)

            var depth: Double {
                switch self {
                case .person(_, let ry, _): return ry
                case .obstacle(_, let ry, _): return ry
                }
            }
        }

        var items: [RenderItem] = []
        for obs in obstacles {
            let (rx, ry) = worldToCamera(wx: obs.x, wy: obs.y)
            if ry > 0.4 && ry < 45.0 { items.append(.obstacle(rx, ry, obs)) }
        }
        for ped in pedestrians {
            let (rx, ry) = worldToCamera(wx: ped.x, wy: ped.y)
            if ry > 0.4 && ry < 45.0 { items.append(.person(rx, ry, ped)) }
        }
        items.sort { $0.depth > $1.depth }

        for item in items {
            switch item {
            case .obstacle(let rx, let ry, let obs):
                let u = cx + (rx / ry) * focalPx
                let vGround = horizonY + (camH / ry) * focalPx
                let vBottom = horizonY + ((camH - obs.zBottom) / ry) * focalPx
                let vTop = horizonY + ((camH - (obs.zBottom + obs.h)) / ry) * focalPx
                let pxH = max(8.0, CGFloat(vBottom - vTop))
                let pxW = max(6.0, CGFloat((obs.w / ry) * focalPx))
                let base = CGPoint(x: u, y: vBottom)

                ctx.setFillColor(CGColor(gray: 0.05, alpha: palette.shadowAlpha))
                ctx.fillEllipse(in: CGRect(x: u - pxW * 0.55, y: vGround - pxW * 0.1, width: pxW * 1.1, height: pxW * 0.22))

                if obs.label == "tree_branch" {
                    let trunkSide: Double = obs.x >= 0 ? (sidewalkHalfW + 0.35) : -(sidewalkHalfW + 0.35)
                    let trunkU = cx + ((trunkSide - egoX) / ry) * focalPx
                    let trunkTopV = horizonY + ((camH - 2.6) / ry) * focalPx
                    let trunkW = max(8.0, CGFloat((0.34 / ry) * focalPx))
                    ctx.setFillColor(CGColor(red: 0.34, green: 0.22, blue: 0.12, alpha: 1))
                    ctx.fill(CGRect(x: trunkU - trunkW * 0.5, y: trunkTopV, width: trunkW, height: vGround - trunkTopV))

                    ctx.setStrokeColor(CGColor(red: 0.32, green: 0.20, blue: 0.10, alpha: 0.96))
                    ctx.setLineWidth(max(3.5, trunkW * 0.38))
                    ctx.beginPath()
                    ctx.move(to: CGPoint(x: trunkU, y: vTop + Double(pxH) * 0.35))
                    ctx.addLine(to: CGPoint(x: u, y: vTop + Double(pxH) * 0.50))
                    ctx.strokePath()
                }

                if let sprite = obs.sprite {
                    let aspect = CGFloat(sprite.width) / max(1.0, CGFloat(sprite.height))
                    let drawW = pxH * aspect
                    let dstRect = CGRect(x: base.x - drawW * 0.5, y: base.y - pxH, width: drawW, height: pxH)

                    if obs.label == "construction_fence" {
                        let frameRect = dstRect.insetBy(dx: drawW * 0.12, dy: pxH * 0.08)
                        ctx.setFillColor(CGColor(red: 0.12, green: 0.14, blue: 0.18, alpha: 0.20))
                        ctx.fill(frameRect)
                        ctx.setStrokeColor(CGColor(red: 0.18, green: 0.20, blue: 0.24, alpha: 0.92))
                        ctx.setLineWidth(max(2.0, pxH * 0.025))
                        ctx.stroke(frameRect)
                    }

                    drawUprightSprite(sprite, in: dstRect, ctx: ctx, flipHorizontal: obs.flipHorizontal)
                } else {
                    let rect = CGRect(x: base.x - pxW / 2, y: base.y - pxH, width: pxW, height: pxH)
                    if obs.label == "tree_branch" {
                        ctx.setFillColor(CGColor(red: 0.18, green: 0.48, blue: 0.20, alpha: 0.95))
                        ctx.fillEllipse(in: rect)
                        ctx.fillEllipse(in: rect.insetBy(dx: -pxW * 0.12, dy: pxH * 0.15))
                    } else if obs.label == "planter" {
                        ctx.setFillColor(CGColor(red: 0.62, green: 0.63, blue: 0.60, alpha: 1))
                        ctx.fill(CGRect(x: rect.minX, y: rect.minY + pxH * 0.42, width: rect.width, height: pxH * 0.58))
                        ctx.setFillColor(CGColor(red: 0.22, green: 0.52, blue: 0.25, alpha: 1))
                        ctx.fillEllipse(in: CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: pxH * 0.55))
                    } else {
                        ctx.setFillColor(obs.color)
                        ctx.fill(rect)
                    }
                }

            case .person(let rx, let ry, let ped):
                let u = cx + (rx / ry) * focalPx
                let vBase = horizonY + (camH / ry) * focalPx
                let vTop = horizonY + ((camH - ped.height) / ry) * focalPx
                let pxH = max(12.0, CGFloat(vBase - vTop))
                let pxW = max(8.0, CGFloat((ped.width / ry) * focalPx))
                let base = CGPoint(x: u, y: vBase)
                let stride = (currentEgoSpeed > 0.01 || abs(ped.vy) > 0.1) ? CGFloat(sin(simTime * 7.5 + ped.phase)) * (pxW * 0.16) : 0.0

                ctx.setFillColor(CGColor(gray: 0.05, alpha: palette.shadowAlpha))
                ctx.fillEllipse(in: CGRect(x: base.x - pxW * 0.55, y: base.y - pxW * 0.1, width: pxW * 1.1, height: pxW * 0.22))

                if let sprite = ped.sprite {
                    let gaitBob = (currentEgoSpeed > 0.01 || abs(ped.vy) > 0.1) ? abs(CGFloat(sin(simTime * 7.5 + ped.phase))) * (pxH * 0.025) : 0.0
                    let aspect = CGFloat(sprite.width) / max(1.0, CGFloat(sprite.height))
                    let drawW = pxH * aspect
                    let dstRect = CGRect(
                        x: base.x - drawW * 0.5 + stride * 0.2,
                        y: base.y - pxH - gaitBob,
                        width: drawW,
                        height: pxH
                    )
                    drawUprightSprite(sprite, in: dstRect, ctx: ctx, flipHorizontal: false)

                    if ped.isSameDirection && !ped.isDog && !hasTurnedAround {
                        let packW = drawW * 0.36
                        let packH = pxH * 0.26
                        let packRect = CGRect(
                            x: base.x - packW * 0.5 + stride * 0.2,
                            y: base.y - pxH * 0.76 - gaitBob,
                            width: packW,
                            height: packH
                        )
                        ctx.setFillColor(CGColor(red: 0.16, green: 0.20, blue: 0.28, alpha: 0.88))
                        ctx.fill(packRect)
                    }
                } else {
                    let headR = max(3.5, pxH * 0.082)
                    let headCenterY = CGFloat(vTop) + headR
                    let shoulderY = CGFloat(vTop) + pxH * 0.20
                    let hipY = CGFloat(vTop) + pxH * 0.54

                    ctx.setFillColor(ped.shirtColor)
                    ctx.fill(CGRect(x: base.x - pxW * 0.31, y: shoulderY, width: pxW * 0.62, height: hipY - shoulderY))

                    ctx.setFillColor(ped.skinColor)
                    ctx.fillEllipse(in: CGRect(x: base.x - headR, y: headCenterY - headR, width: headR * 2, height: headR * 2))
                }
            }
        }

        guard let cleanCGImage = ctx.makeImage(),
              let displayCtx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
              ) else { return nil }

        displayCtx.draw(cleanCGImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        displayCtx.translateBy(x: 0, y: h)
        displayCtx.scaleBy(x: 1.0, y: -1.0)

        if simTime <= activeImpactFlashUntil {
            displayCtx.setStrokeColor(CGColor(red: 0.96, green: 0.12, blue: 0.55, alpha: 0.95))
            displayCtx.setLineWidth(14.0)
            displayCtx.stroke(CGRect(x: 7, y: 7, width: w - 14, height: h - 14))

            let impactText = "💥 WORLD COLLISION: \(activeImpactLabel) (MARKED IN REPLAY)"
            drawBanner(text: impactText, yFromTop: 74, bgColor: CGColor(red: 0.85, green: 0.08, blue: 0.45, alpha: 0.95), in: displayCtx)
        }

        if let lastHit = collisionHistory.last {
            let ago = max(0.0, simTime - lastHit.simTimeSeconds)
            let logText = String(format: "💥 Replay Collision Log: %@ (scrub to -%.1fs)", lastHit.label.capitalized, ago)
            drawBanner(text: logText, yFromTop: 22, bgColor: CGColor(red: 0.22, green: 0.10, blue: 0.36, alpha: 0.88), in: displayCtx)
        }

        if hasTurnedAround || hasCompletedOpenRun {
            let bannerText = hasTurnedAround
                ? "TURNED AROUND — ROUTE HALTED (REWIND READY)"
                : "ROUTE COMPLETE — REWIND OR TAP NEW SEED"
            let bgColor = hasTurnedAround
                ? CGColor(red: 0.78, green: 0.14, blue: 0.14, alpha: 0.94)
                : CGColor(red: 0.12, green: 0.55, blue: 0.35, alpha: 0.94)
            drawBanner(text: bannerText, yFromTop: h - 72, bgColor: bgColor, in: displayCtx)
        }

        guard let annotatedCGImage = displayCtx.makeImage() else { return nil }
        return (pixelBuffer, annotatedCGImage)
    }

    private func drawBanner(text: String, yFromTop: CGFloat, bgColor: CGColor, in ctx: CGContext) {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: UIFont.systemFont(ofSize: 20, weight: .bold),
            .foregroundColor: UIColor.white
        ]
        let size = (text as NSString).size(withAttributes: attrs)
        let boxW = size.width + 32
        let boxH = size.height + 14
        let boxX = (CGFloat(width) - boxW) * 0.5

        ctx.setFillColor(bgColor)
        ctx.fill(CGRect(x: boxX, y: yFromTop, width: boxW, height: boxH))

        ctx.saveGState()
        ctx.translateBy(x: boxX + 16, y: yFromTop + 7)
        UIGraphicsPushContext(ctx)
        (text as NSString).draw(at: .zero, withAttributes: attrs)
        UIGraphicsPopContext()
        ctx.restoreGState()
    }

    private func drawUprightSprite(_ image: CGImage, in rect: CGRect, ctx: CGContext, flipHorizontal: Bool) {
        ctx.saveGState()
        if flipHorizontal {
            ctx.translateBy(x: rect.maxX, y: rect.maxY)
            ctx.scaleBy(x: -1.0, y: -1.0)
        } else {
            ctx.translateBy(x: rect.minX, y: rect.maxY)
            ctx.scaleBy(x: 1.0, y: -1.0)
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: rect.width, height: rect.height))
        ctx.restoreGState()
    }

    private static func loadBundledSprite(named name: String) -> CGImage? {
        var loadedCG: CGImage?
        if let uiImg = UIImage(named: name)?.cgImage {
            loadedCG = uiImg
        } else {
            for ext in ["png", "jpg", "jpeg"] {
                if let url = Bundle.main.url(forResource: name, withExtension: ext),
                   let data = try? Data(contentsOf: url),
                   let uiImg = UIImage(data: data)?.cgImage {
                    loadedCG = uiImg
                    break
                }
            }
        }
        guard let src = loadedCG else { return nil }
        return stripExteriorWhiteBackground(from: src)
    }

    private static func stripExteriorWhiteBackground(from image: CGImage) -> CGImage {
        let w = image.width
        let h = image.height
        let pixelCount = w * h
        let bytesPerPixel = 4
        let bytesPerRow = bytesPerPixel * w
        var rawData = [UInt8](repeating: 0, count: h * bytesPerRow)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: &rawData,
                width: w,
                height: h,
                bitsPerComponent: 8,
                bytesPerRow: bytesPerRow,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else { return image }

        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))

        var visited = [Bool](repeating: false, count: pixelCount)
        var queue = [Int]()
        queue.reserveCapacity(w * 2 + h * 2)

        func isNearWhite(_ idx: Int) -> Bool {
            let offset = idx * 4
            return rawData[offset] >= 238 && rawData[offset + 1] >= 238 && rawData[offset + 2] >= 238
        }

        func enqueueIfWhite(_ x: Int, _ y: Int) {
            let idx = y * w + x
            if !visited[idx] && isNearWhite(idx) {
                visited[idx] = true
                queue.append(idx)
            }
        }

        for x in 0..<w {
            enqueueIfWhite(x, 0)
            enqueueIfWhite(x, h - 1)
        }
        for y in 0..<h {
            enqueueIfWhite(0, y)
            enqueueIfWhite(w - 1, y)
        }

        var head = 0
        while head < queue.count {
            let idx = queue[head]
            head += 1

            let off = idx * 4
            rawData[off] = 0
            rawData[off + 1] = 0
            rawData[off + 2] = 0
            rawData[off + 3] = 0

            let x = idx % w
            let y = idx / w
            if x > 0 { enqueueIfWhite(x - 1, y) }
            if x + 1 < w { enqueueIfWhite(x + 1, y) }
            if y > 0 { enqueueIfWhite(x, y - 1) }
            if y + 1 < h { enqueueIfWhite(x, y + 1) }
        }

        return ctx.makeImage() ?? image
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { self.state = seed == 0 ? 0x123456789ABCDEF : seed }
    mutating func next() -> UInt64 {
        state = 6364136223846793005 &* state &+ 1442695040888963407
        return state
    }
}
