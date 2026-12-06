import SwiftUI
import CoreGraphics

struct ContentView: View {
    @ObservedObject var cameraManager: CameraManager
    @ObservedObject var arbiter: NavigationArbiter
    @ObservedObject var routeManager: RouteManager
    @StateObject private var simEngine = ProceduralWorldEngine()
    @State private var liveModeActive: Bool = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 8) {
                headerStatusBar
                topControlsRow
                    .zIndex(10)
                if liveModeActive {
                    routeStatusBar
                        .zIndex(10)
                }

                // Split-Screen: Top = Live/Rewind POV HUD, Bottom = 2D Metric Vector Map (with Ground-Truth Audit)
                GeometryReader { geo in
                    VStack(spacing: 8) {
                        povCameraFeedCard
                            .frame(height: geo.size.height * 0.44)
                            .clipped()
                        vectorFieldMapCard
                            .frame(height: geo.size.height * 0.56 - 8)
                            .clipped()
                    }
                }
                .zIndex(1)
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 6)
        }
        .onAppear {
            arbiter.bind(to: cameraManager)
            // Social blocked-path inference -> route manager (reroutes around the blocked spot if navigating)
            arbiter.onBlockedPath = { xMeters, yMeters, reason in
                routeManager.handleBlockedPath(xMeters: xMeters, yMeters: yMeters, reason: reason)
            }
        }
        .onChange(of: arbiter.isPaused) { _, paused in
            simEngine.syncPausedState(paused)
        }
        .onChange(of: arbiter.currentDirective) { _, directive in
            if simEngine.isRunning {
                simEngine.applyNavigationDirective(directive)
            }
        }
        .onChange(of: routeManager.userSpeed) { _, gpsSpeed in
            arbiter.updateLiveGroundSpeed(gpsSpeed)
        }
    }

    // MARK: - Top Status & Control Bars

    private var headerStatusBar: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(arbiter.isIndoor && !arbiter.activeSimulationMode ? Color.orange : Color.green)
                .frame(width: 9, height: 9)

            Text(cameraManager.connectionStatus)
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .lineLimit(1)

            Spacer()

            Text(arbiter.modelStatus)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundColor(
                    (arbiter.isIndoor && !arbiter.activeSimulationMode)
                    ? .orange : .green
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (arbiter.isIndoor && !arbiter.activeSimulationMode)
                    ? Color.orange.opacity(0.18) : Color.green.opacity(0.18)
                )
                .cornerRadius(6)
        }
        .padding(.horizontal, 6)
    }

    private var topControlsRow: some View {
        HStack(spacing: 8) {
            if liveModeActive {
                // Live mode: Stop Live Cam + Set Destination (replaces Gen World)
                Button {
                    stopLiveMode()
                } label: {
                    Label("Stop Live Cam", systemImage: "stop.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.red.opacity(0.85))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }
                .accessibilityLabel("Stop live camera")

                Button {
                    routeManager.beginDestinationQuery()
                } label: {
                    Label(
                        routeManager.isListening ? "Listening..." : (routeManager.isNavigating ? "New Destination" : "Set Destination"),
                        systemImage: routeManager.isListening ? "mic.fill" : "mappin.and.ellipse"
                    )
                    .font(.system(size: 12, weight: .semibold))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Color.green.opacity(0.85))
                    .foregroundColor(.white)
                    .cornerRadius(8)
                }
                .disabled(routeManager.isListening)
                .accessibilityLabel(routeManager.isNavigating ? "Set a new destination" : "Set destination")
            } else {
                Button {
                    startLiveMode()
                } label: {
                    Label("Live Cam", systemImage: "camera.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.blue.opacity(0.85))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }

                Button {
                    simEngine.startNewWorld(cameraManager: cameraManager, arbiter: arbiter)
                } label: {
                    Label(simEngine.isRunning ? "New Seed" : "Gen World", systemImage: "sparkles")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .background(Color.purple.opacity(0.85))
                        .foregroundColor(.white)
                        .cornerRadius(8)
                }

                if simEngine.isRunning {
                    Button {
                        simEngine.stop(cameraManager: cameraManager, arbiter: arbiter, keepMode: false)
                    } label: {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 12, weight: .bold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.red.opacity(0.85))
                            .foregroundColor(.white)
                            .cornerRadius(8)
                    }
                    .accessibilityLabel("Stop simulation")
                }
            }

            Button {
                arbiter.voiceGuidanceEnabled.toggle()
            } label: {
                Image(systemName: arbiter.voiceGuidanceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                    .font(.system(size: 12, weight: .bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(Color.gray.opacity(0.55))
                    .foregroundColor(.white)
                    .cornerRadius(8)
            }
            .accessibilityLabel(arbiter.voiceGuidanceEnabled ? "Mute hazard voice alerts" : "Unmute hazard voice alerts")
        }
    }

    /// Current route instruction, or what the microphone is hearing while a destination is being spoken.
    private var routeStatusBar: some View {
        HStack(spacing: 6) {
            Image(systemName: routeManager.isListening ? "mic.fill" : (routeManager.isNavigating ? "location.north.fill" : "mappin.circle"))
                .font(.system(size: 12))
                .foregroundColor(routeManager.isListening ? .red : .green)

            Text(routeManager.isListening && !routeManager.spokenText.isEmpty ? routeManager.spokenText : routeManager.currentInstruction)
                .font(.system(size: 12, weight: .medium))
                .foregroundColor(.white)
                .lineLimit(2)

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(Color.white.opacity(0.08))
        .cornerRadius(8)
        .accessibilityElement(children: .combine)
    }

    @MainActor
    private func startLiveMode() {
        simEngine.stop(cameraManager: cameraManager, arbiter: arbiter, keepMode: false)
        arbiter.activeSimulationMode = false
        cameraManager.isIndoorGated = arbiter.isIndoor
        liveModeActive = true
        if cameraManager.isUsingGlasses {
            cameraManager.connectionStatus = "Streaming from Ray-Ban Meta"
        } else {
            // Starts Meta registration / camera permission (opens Meta AI app if needed) and streaming.
            cameraManager.start()
        }
    }

    @MainActor
    private func stopLiveMode() {
        liveModeActive = false
        routeManager.cancelNavigation()
        GuidanceSpeaker.shared.stopAll()
        cameraManager.stop(reason: "Live camera stopped")
        arbiter.resetToIndoorDefault()
    }

    // MARK: - Top Pane: POV Feed + Live Bounding Boxes

    private var povCameraFeedCard: some View {
        GeometryReader { geo in
            ZStack(alignment: .topLeading) {
                Color(white: 0.10)

                let displayImage = (arbiter.rewindOffsetSeconds < -0.05)
                    ? (arbiter.displayedSnapshot.frameImage)
                    : (cameraManager.currentFrame ?? arbiter.displayedSnapshot.frameImage)

                if let cgImage = displayImage {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else {
                    VStack(spacing: 6) {
                        Image(systemName: "eye.trianglebadge.exclamationmark")
                            .font(.system(size: 26))
                            .foregroundColor(.gray)
                        Text("Waiting for Camera / Sim Feed")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.gray)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }

                // Bounding box overlays from displayedSnapshot (skipping blind-spot memory items)
                if displayImage != nil {
                    ForEach(arbiter.displayedSnapshot.entities.filter { $0.normalizedRect.width > 0.001 }) { entity in
                        let rect = CGRect(
                            x: entity.normalizedRect.minX * geo.size.width,
                            y: entity.normalizedRect.minY * geo.size.height,
                            width: entity.normalizedRect.width * geo.size.width,
                            height: entity.normalizedRect.height * geo.size.height
                        )
                        let boxColor: Color = entity.isCollisionRisk
                            ? .red
                            : (entity.isWorker ? .yellow : (entity.entityType == "person" ? .cyan : .orange))

                        ZStack(alignment: .topLeading) {
                            Rectangle()
                                .stroke(boxColor, lineWidth: entity.isCollisionRisk ? 2.5 : 1.8)
                                .frame(width: rect.width, height: rect.height)

                            Text("\(entity.label) \(String(format: "%.1fm", entity.yMeters))")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 2)
                                .background(boxColor.opacity(0.85))
                                .cornerRadius(4)
                                .offset(y: -16)
                        }
                        .position(x: rect.midX, y: rect.midY)
                    }
                }

                // Active Warning / Guidance Banner
                VStack {
                    Spacer()
                    if let warning = arbiter.displayedSnapshot.activeWarning {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.yellow)
                            Text(warning)
                                .font(.system(size: 12, weight: .bold))
                                .foregroundColor(.white)
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.88))
                        .cornerRadius(8)
                        .padding(.bottom, 8)
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.15), lineWidth: 1)
            )
        }
    }

    // MARK: - Bottom Pane: 2D Ground-Plane Vector Map + Ground-Truth Audit + Rewind Scrubber

    private var vectorFieldMapCard: some View {
        VStack(spacing: 6) {
            // Map Header & Ground-Truth Legend
            HStack(spacing: 6) {
                Text("GROUND-PLANE VECTOR MAP")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.8))

                Spacer()

                Text(String(format: "SPD %.1fm/s | DST %.0fm", arbiter.displayedSnapshot.userSpeed, arbiter.displayedSnapshot.userDistance))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundColor(.green)
            }

            // Ground-Truth Audit Legend (Simulation Mode)
            if arbiter.activeSimulationMode {
                HStack(spacing: 10) {
                    legendDot(color: .green, text: "Detected")
                    legendDot(color: .yellow, text: "Misclassified")
                    legendDot(color: .pink, text: "Missed (GT)")
                    Spacer()
                }
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
            }

            // Metric Radar Canvas
            GeometryReader { geo in
                Canvas { context, size in
                    drawVectorMap(context: context, size: size)
                }
                .background(Color(white: 0.08))
                .cornerRadius(10)
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.15), lineWidth: 1)
                )
                .frame(width: geo.size.width, height: geo.size.height)
            }

            // Rewind & Pause Transport Bar
            rewindControlBar
        }
        .padding(8)
        .background(Color(white: 0.12))
        .cornerRadius(12)
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(text).foregroundColor(.white.opacity(0.85))
        }
    }

    private func drawVectorMap(context: GraphicsContext, size: CGSize) {
        let minX: Double = -3.8
        let maxX: Double = 3.8
        let minY: Double = -2.0
        let maxY: Double = 13.0

        func mapPoint(xMeters: Double, yMeters: Double) -> CGPoint {
            let nx = (xMeters - minX) / (maxX - minX)
            let ny = 1.0 - ((yMeters - minY) / (maxY - minY))
            return CGPoint(x: nx * size.width, y: ny * size.height)
        }

        // Grid lines (every 2m forward, every 1m lateral)
        let gridColor = Color.white.opacity(0.08)
        for gx in stride(from: -3.0, through: 3.0, by: 1.0) {
            let p1 = mapPoint(xMeters: gx, yMeters: minY)
            let p2 = mapPoint(xMeters: gx, yMeters: maxY)
            var path = Path()
            path.move(to: p1)
            path.addLine(to: p2)
            context.stroke(path, with: .color(gx == 0 ? Color.white.opacity(0.18) : gridColor), lineWidth: 1)
        }
        for gy in stride(from: -2.0, through: 12.0, by: 2.0) {
            let p1 = mapPoint(xMeters: minX, yMeters: gy)
            let p2 = mapPoint(xMeters: maxX, yMeters: gy)
            var path = Path()
            path.move(to: p1)
            path.addLine(to: p2)
            context.stroke(path, with: .color(gridColor), lineWidth: 1)
        }

        // 1. Draw Ground-Truth Simulation Audit Footprints (Underlay)
        for gt in arbiter.displayedSnapshot.groundTruthEntities {
            let center = mapPoint(xMeters: gt.xMeters, yMeters: gt.yMeters)
            let wPx = max(14.0, (gt.widthMeters / (maxX - minX)) * size.width)
            let hPx = max(10.0, (0.45 / (maxY - minY)) * size.height)
            let box = CGRect(x: center.x - wPx * 0.5, y: center.y - hPx * 0.5, width: wPx, height: hPx)

            let auditColor: Color
            let auditTag: String
            switch gt.matchState {
            case .detected:
                auditColor = .green
                auditTag = "✓ \(gt.trueLabel)"
            case .misclassified:
                auditColor = .yellow
                auditTag = "≠ \(gt.trueLabel)→\(gt.detectedAsLabel ?? "?")"
            case .undetected:
                auditColor = .pink
                auditTag = "Missed: \(gt.trueLabel)"
            }

            context.stroke(
                Path(box),
                with: .color(auditColor.opacity(0.9)),
                style: StrokeStyle(lineWidth: 1.5, dash: gt.matchState == .undetected ? [4, 3] : [])
            )

            context.draw(
                Text(auditTag)
                    .font(.system(size: 8, weight: .bold, design: .monospaced))
                    .foregroundColor(auditColor),
                at: CGPoint(x: center.x, y: box.minY - 7)
            )
        }

        // 2. Draw Model-Detected Entities, Trails & Velocity Vectors
        for entity in arbiter.displayedSnapshot.entities {
            let pt = mapPoint(xMeters: entity.xMeters, yMeters: entity.yMeters)

            // Trajectory trail
            if entity.trail.count > 1 {
                var trailPath = Path()
                for (i, tPt) in entity.trail.enumerated() {
                    let mapped = mapPoint(xMeters: Double(tPt.x), yMeters: Double(tPt.y))
                    if i == 0 {
                        trailPath.move(to: mapped)
                    } else {
                        trailPath.addLine(to: mapped)
                    }
                }
                let trailColor: Color = entity.isWorker
                    ? .yellow.opacity(0.35)
                    : (entity.entityType == "person" ? .cyan.opacity(0.35) : .orange.opacity(0.35))
                context.stroke(trailPath, with: .color(trailColor), lineWidth: 1.5)
            }

            if entity.entityType == "person" {
                let personColor: Color = entity.isWorker ? .yellow : .cyan
                let r: CGFloat = 6
                let circle = Path(ellipseIn: CGRect(x: pt.x - r, y: pt.y - r, width: r * 2, height: r * 2))
                context.fill(circle, with: .color(personColor))

                // Velocity vector arrow
                let tip = mapPoint(
                    xMeters: entity.xMeters + entity.vx * 0.9,
                    yMeters: entity.yMeters + entity.vy * 0.9
                )
                var vLine = Path()
                vLine.move(to: pt)
                vLine.addLine(to: tip)
                context.stroke(vLine, with: .color(personColor), lineWidth: 2.0)

                context.draw(
                    Text(entity.label)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .foregroundColor(personColor),
                    at: CGPoint(x: pt.x, y: pt.y + 11)
                )
            } else {
                let obsColor: Color = entity.isCollisionRisk ? .red : .orange
                let wPx = max(14.0, (entity.widthMeters / (maxX - minX)) * size.width)
                let rect = CGRect(x: pt.x - wPx * 0.5, y: pt.y - 5, width: wPx, height: 10)
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(obsColor.opacity(0.65)))
                context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(obsColor), lineWidth: 1.5)
            }
        }

        // 3. Draw Wearer Origin Marker ("YOU")
        let egoPt = mapPoint(xMeters: 0, yMeters: 0)
        var triangle = Path()
        triangle.move(to: CGPoint(x: egoPt.x, y: egoPt.y - 9))
        triangle.addLine(to: CGPoint(x: egoPt.x - 7, y: egoPt.y + 6))
        triangle.addLine(to: CGPoint(x: egoPt.x + 7, y: egoPt.y + 6))
        triangle.closeSubpath()
        context.fill(triangle, with: .color(.white))
        context.draw(
            Text("YOU")
                .font(.system(size: 9, weight: .bold, design: .monospaced))
                .foregroundColor(.white),
            at: CGPoint(x: egoPt.x, y: egoPt.y + 14)
        )
    }

    private var rewindControlBar: some View {
        HStack(spacing: 8) {
            Button {
                arbiter.togglePause()
            } label: {
                Image(systemName: arbiter.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 12, weight: .bold))
                    .frame(width: 28, height: 26)
                    .background(Color.white.opacity(0.15))
                    .foregroundColor(.white)
                    .cornerRadius(6)
            }
            .accessibilityLabel(arbiter.isPaused ? "Resume" : "Pause")

            Button {
                arbiter.stepBackward(seconds: 5.0)
            } label: {
                Text("-5s")
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .frame(height: 26)
                    .background(Color.white.opacity(0.15))
                    .foregroundColor(.white)
                    .cornerRadius(6)
            }

            Slider(
                value: Binding(
                    get: { arbiter.rewindOffsetSeconds },
                    set: { arbiter.scrubTo(offsetSeconds: $0) }
                ),
                in: (-max(1.0, arbiter.maxAvailableRewind))...0.0
            )
            .accentColor(arbiter.rewindOffsetSeconds < -0.05 ? .orange : .green)

            Text(
                arbiter.rewindOffsetSeconds < -0.05
                    ? String(format: "%.1fs", arbiter.rewindOffsetSeconds)
                    : "LIVE"
            )
            .font(.system(size: 10, weight: .bold, design: .monospaced))
            .foregroundColor(arbiter.rewindOffsetSeconds < -0.05 ? .orange : .green)
            .frame(width: 42, alignment: .trailing)

            if arbiter.rewindOffsetSeconds < -0.05 {
                Button {
                    arbiter.jumpToLive()
                } label: {
                    Text("Live")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 7)
                        .frame(height: 24)
                        .background(Color.orange)
                        .foregroundColor(.black)
                        .cornerRadius(5)
                }
            }
        }
    }
}
