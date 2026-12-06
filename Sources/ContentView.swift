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
            Color(red: 0.05, green: 0.07, blue: 0.10).ignoresSafeArea()

            VStack(spacing: 8) {
                headerStatusBar
                topControlsRow
                if liveModeActive {
                    routeStatusBar
                }

                // Split-Screen: Top = Live/Rewind POV HUD, Bottom = 2D Metric Vector Map (with Ground-Truth Audit)
                GeometryReader { geo in
                    VStack(spacing: 8) {
                        povCameraFeedCard
                            .frame(height: geo.size.height * 0.49)

                        vectorFieldMapCard
                            .frame(height: geo.size.height * 0.49)
                    }
                }

                rewindScrubberBar
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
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
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundColor(.white)
                .lineLimit(1)

            Spacer()

            Text(arbiter.modelStatus)
                .font(.system(size: 11, weight: .bold, design: .monospaced))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    (arbiter.isIndoor && !arbiter.activeSimulationMode)
                        ? Color.orange.opacity(0.25)
                        : Color.green.opacity(0.25)
                )
                .foregroundColor(
                    (arbiter.isIndoor && !arbiter.activeSimulationMode)
                        ? Color.orange
                        : Color.green
                )
                .cornerRadius(6)
        }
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
        routeManager.cancelNavigation()
        GuidanceSpeaker.shared.stopAll()
        cameraManager.stop(reason: "Live camera stopped")
        arbiter.resetToIndoorDefault()
        liveModeActive = false
    }

    // MARK: - Top Pane: POV Feed + Live Bounding Boxes

    private var povCameraFeedCard: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color.black)

            GeometryReader { geo in
                // If rewindOffsetSeconds is at live (0.0), show live camera/sim frame. Otherwise show the scrubbed snapshot frame.
                let displayImage = (arbiter.rewindOffsetSeconds < -0.05)
                    ? (arbiter.displayedSnapshot.frameImage)
                    : (cameraManager.currentFrame ?? arbiter.displayedSnapshot.frameImage)

                ZStack(alignment: .topLeading) {
                    if let cgImg = displayImage {
                        Image(decorative: cgImg, scale: 1.0, orientation: .up)
                            .resizable()
                            .scaledToFill()
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else {
                        VStack(spacing: 8) {
                            Image(systemName: "eye.slash.fill")
                                .font(.system(size: 28))
                                .foregroundColor(.gray)
                            Text("Tap 'Live Cam' or 'Gen World'")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundColor(.gray)
                        }
                        .frame(width: geo.size.width, height: geo.size.height)
                    }

                    // Bounding Box Overlay for the active snapshot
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
                                .frame(width: max(8, rect.width), height: max(8, rect.height))

                            Text("\(entity.label) \(String(format: "%.1fm", entity.yMeters))")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(boxColor.opacity(0.88))
                                .foregroundColor(.black)
                                .offset(y: -16)
                        }
                        .position(x: rect.midX, y: rect.midY)
                    }

                    if let warning = arbiter.displayedSnapshot.activeWarning {
                        HStack {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.white)
                            Text(warning)
                                .font(.system(size: 12, weight: .bold, design: .monospaced))
                                .foregroundColor(.white)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.red.opacity(0.88))
                        .cornerRadius(8)
                        .padding(8)
                    }
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }

    // MARK: - Bottom Pane: 2D Metric Ground-Plane Vector Map + Sim Ground-Truth Audit

    private var vectorFieldMapCard: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(red: 0.08, green: 0.11, blue: 0.16))

            Canvas { context, size in
                drawMetricGrid(context: &context, size: size)
                drawSimGroundTruthAudit(context: &context, size: size)
                drawModelEntities(context: &context, size: size)
                drawUserOriginMarker(context: &context, size: size)
            }
            .clipShape(RoundedRectangle(cornerRadius: 12))

            // Legend & Telemetry Header
            HStack(spacing: 10) {
                Text(String(format: "SPD %.1fm/s | DST %.0fm", arbiter.displayedSnapshot.userSpeed, arbiter.displayedSnapshot.userDistance))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.white.opacity(0.85))

                Spacer()

                if arbiter.activeSimulationMode {
                    HStack(spacing: 6) {
                        legendDot(color: .green, text: "Detected")
                        legendDot(color: .yellow, text: "Misclass")
                        legendDot(color: .red, text: "Missed")
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
        }
    }

    private func legendDot(color: Color, text: String) -> some View {
        HStack(spacing: 3) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 9, weight: .semibold, design: .monospaced))
                .foregroundColor(.white.opacity(0.8))
        }
    }

    private func mapPoint(xMeters: Double, yMeters: Double, in size: CGSize) -> CGPoint {
        // Lateral: -4.0m .. +4.0m | Forward: -2.5m .. +13.5m (16m span)
        let normX = (xMeters + 4.0) / 8.0
        let normY = 1.0 - ((yMeters + 2.5) / 16.0)
        return CGPoint(
            x: CGFloat(normX) * size.width,
            y: CGFloat(normY) * size.height
        )
    }

    private func drawMetricGrid(context: inout GraphicsContext, size: CGSize) {
        let gridColor = Color.white.opacity(0.08)

        // Sidewalk curb lines at x = -2.25m and x = +2.25m
        let leftCurbX = mapPoint(xMeters: -2.25, yMeters: 0, in: size).x
        let rightCurbX = mapPoint(xMeters: 2.25, yMeters: 0, in: size).x
        var curbPath = Path()
        curbPath.move(to: CGPoint(x: leftCurbX, y: 0))
        curbPath.addLine(to: CGPoint(x: leftCurbX, y: size.height))
        curbPath.move(to: CGPoint(x: rightCurbX, y: 0))
        curbPath.addLine(to: CGPoint(x: rightCurbX, y: size.height))
        context.stroke(curbPath, with: .color(.white.opacity(0.22)), style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))

        // Horizontal distance rings every 2m
        for ym in stride(from: -2.0, through: 12.0, by: 2.0) {
            let yPx = mapPoint(xMeters: 0, yMeters: ym, in: size).y
            var line = Path()
            line.move(to: CGPoint(x: 0, y: yPx))
            line.addLine(to: CGPoint(x: size.width, y: yPx))
            context.stroke(line, with: .color(gridColor), lineWidth: 1)
        }
    }

    /// Renders true obstacle positions in simulation mode:
    /// - Undetected = dashed red ghost box + "Missed: <trueLabel>"
    /// - Misclassified = solid yellow ring + "<modelLabel> (GT: <trueLabel>)"
    /// - Detected = green verification outline
    private func drawSimGroundTruthAudit(context: inout GraphicsContext, size: CGSize) {
        for gt in arbiter.displayedSnapshot.groundTruthEntities {
            let pt = mapPoint(xMeters: gt.xMeters, yMeters: gt.yMeters, in: size)
            let boxW = max(16, CGFloat(gt.widthMeters / 8.0) * size.width)
            let boxH: CGFloat = 14
            let rect = CGRect(x: pt.x - boxW / 2, y: pt.y - boxH / 2, width: boxW, height: boxH)

            switch gt.matchState {
            case .undetected:
                let dashStyle = StrokeStyle(lineWidth: 1.6, dash: [4, 3])
                context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(.red.opacity(0.85)), style: dashStyle)
                context.draw(
                    Text("Missed: \(gt.trueLabel)")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.red.opacity(0.92)),
                    at: CGPoint(x: pt.x, y: rect.minY - 8)
                )

            case .misclassified:
                let outer = rect.insetBy(dx: -3, dy: -3)
                context.stroke(Path(roundedRect: outer, cornerRadius: 4), with: .color(.yellow), lineWidth: 2.0)
                let detName = gt.detectedAsLabel ?? "?"
                context.draw(
                    Text("\(detName) (GT: \(gt.trueLabel))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.yellow),
                    at: CGPoint(x: pt.x, y: outer.minY - 9)
                )

            case .detected:
                let outer = rect.insetBy(dx: -2, dy: -2)
                context.stroke(Path(roundedRect: outer, cornerRadius: 4), with: .color(.green.opacity(0.75)), lineWidth: 1.5)
            }
        }
    }

    private func drawModelEntities(context: inout GraphicsContext, size: CGSize) {
        for entity in arbiter.displayedSnapshot.entities {
            let pt = mapPoint(xMeters: entity.xMeters, yMeters: entity.yMeters, in: size)

            // Draw motion trail
            if entity.trail.count > 1 {
                var trailPath = Path()
                for (idx, tPt) in entity.trail.enumerated() {
                    let mapped = mapPoint(xMeters: Double(tPt.x), yMeters: Double(tPt.y), in: size)
                    if idx == 0 {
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
                    xMeters: entity.xMeters + entity.vx * 0.8,
                    yMeters: entity.yMeters + entity.vy * 0.8,
                    in: size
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
                let boxW = max(14, CGFloat(entity.widthMeters / 8.0) * size.width)
                let boxH: CGFloat = 12
                let rect = CGRect(x: pt.x - boxW / 2, y: pt.y - boxH / 2, width: boxW, height: boxH)
                let fillColor: Color = entity.isCollisionRisk ? .red : .orange
                context.fill(Path(roundedRect: rect, cornerRadius: 3), with: .color(fillColor.opacity(0.85)))

                context.draw(
                    Text("\(entity.label) \(String(format: "%.1fm", entity.yMeters))")
                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                        .foregroundColor(.white),
                    at: CGPoint(x: pt.x, y: rect.maxY + 8)
                )
            }
        }
    }

    private func drawUserOriginMarker(context: inout GraphicsContext, size: CGSize) {
        let userPt = mapPoint(xMeters: 0, yMeters: 0, in: size)
        let r: CGFloat = 7
        let userCircle = Path(ellipseIn: CGRect(x: userPt.x - r, y: userPt.y - r, width: r * 2, height: r * 2))
        context.fill(userCircle, with: .color(.green))
        context.stroke(userCircle, with: .color(.white), lineWidth: 1.5)
    }

    // MARK: - Bottom Rewind Scrubber Bar

    private var rewindScrubberBar: some View {
        HStack(spacing: 8) {
            Button {
                arbiter.togglePause()
            } label: {
                Image(systemName: arbiter.isPaused ? "play.fill" : "pause.fill")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 32, height: 30)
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
                    .frame(height: 30)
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
            .font(.system(size: 11, weight: .bold, design: .monospaced))
            .foregroundColor(arbiter.rewindOffsetSeconds < -0.05 ? .orange : .green)
            .frame(width: 44)

            if arbiter.rewindOffsetSeconds < -0.05 {
                Button {
                    arbiter.jumpToLive()
                } label: {
                    Text("LIVE")
                        .font(.system(size: 10, weight: .bold))
                        .padding(.horizontal, 6)
                        .frame(height: 28)
                        .background(Color.green)
                        .foregroundColor(.black)
                        .cornerRadius(6)
                }
            }
        }
    }
}
