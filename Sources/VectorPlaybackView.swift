import SwiftUI

struct LoggedVectorRecord: Identifiable {
    let id = UUID()
    let timestamp: Double
    let entityType: String
    let idOrLabel: String
    let x: Double
    let y: Double
    let vx: Double
    let vy: Double
    let width: Double
    let height: Double
    let userSpeed: Double
    let userDistance: Double
}

struct SessionFileInfo: Identifiable, Hashable {
    let id: String
    let url: URL
    let displayName: String
}

class PlaybackViewModel: ObservableObject {
    @Published var availableSessions: [SessionFileInfo] = []
    @Published var selectedSession: SessionFileInfo?
    @Published var records: [LoggedVectorRecord] = []
    
    // Automatically updates telemetry whenever currentTime changes (slider, timer, or scrub)
    @Published var currentTime: Double = 0.0 {
        didSet {
            updateTelemetryForCurrentTime()
        }
    }
    
    @Published var maxTime: Double = 0.0
    @Published var isPlaying: Bool = false
    
    // Telemetry at current scrubber time
    @Published var currentSpeed: Double = 0.0
    @Published var currentOdometer: Double = 0.0
    
    private var minTimestamp: Double = 0.0
    private var playbackTimer: Timer?
    
    init() {
        loadSessionFiles()
    }
    
    deinit {
        playbackTimer?.invalidate()
    }
    
    func loadSessionFiles() {
        let fileManager = FileManager.default
        guard let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let vectorDir = docsDir.appendingPathComponent("VectorFields", isDirectory: true)
        
        guard let files = try? fileManager.contentsOfDirectory(at: vectorDir, includingPropertiesForKeys: [.creationDateKey], options: .skipsHiddenFiles) else {
            return
        }
        
        let csvFiles = files
            .filter { $0.pathExtension.lowercased() == "csv" }
            .sorted { (u1, u2) -> Bool in
                let d1 = (try? u1.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date.distantPast
                let d2 = (try? u2.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date.distantPast
                return d1 > d2
            }
        
        self.availableSessions = csvFiles.map { url in
            let name = url.deletingPathExtension().lastPathComponent
                .replacingOccurrences(of: "VectorField_", with: "")
                .replacingOccurrences(of: "_", with: " ")
            return SessionFileInfo(id: url.path, url: url, displayName: name)
        }
        
        if selectedSession == nil, let first = availableSessions.first {
            loadSessionData(file: first)
        }
    }
    
    func loadSessionData(file: SessionFileInfo) {
        pause()
        self.selectedSession = file
        
        guard let content = try? String(contentsOf: file.url, encoding: .utf8) else { return }
        
        var parsed: [LoggedVectorRecord] = []
        let lines = content.components(separatedBy: .newlines)
        
        var minTs = Double.infinity
        
        for line in lines.dropFirst() {
            let parts = line.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 9,
                  let ts = Double(parts[0]),
                  let x = Double(parts[3]),
                  let y = Double(parts[4]),
                  let vx = Double(parts[5]),
                  let vy = Double(parts[6]),
                  let w = Double(parts[7]),
                  let h = Double(parts[8]) else { continue }
            
            if ts < minTs { minTs = ts }
            
            // Support 11-column CSVs with GPS telemetry, or extrapolate 1.25 m/s fallback
            let speed = (parts.count >= 11) ? (Double(parts[9]) ?? 0.0) : 0.0
            let dist = (parts.count >= 11) ? (Double(parts[10]) ?? 0.0) : ((ts - minTs) * 1.25)
            
            parsed.append(LoggedVectorRecord(
                timestamp: ts,
                entityType: parts[1],
                idOrLabel: parts[2],
                x: x,
                y: y,
                vx: vx,
                vy: vy,
                width: w,
                height: h,
                userSpeed: speed,
                userDistance: dist
            ))
        }
        
        guard !parsed.isEmpty else {
            self.records = []
            self.currentTime = 0
            self.maxTime = 0
            return
        }
        
        let calculatedMinTs = parsed.map { $0.timestamp }.min() ?? 0.0
        let maxTs = parsed.map { $0.timestamp }.max() ?? 0.0
        
        self.minTimestamp = calculatedMinTs
        self.maxTime = max(0.1, maxTs - calculatedMinTs)
        self.records = parsed
        self.currentTime = 0.0
        updateTelemetryForCurrentTime()
    }
    
    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }
    
    func play() {
        guard maxTime > 0 else { return }
        isPlaying = true
        if currentTime >= maxTime {
            currentTime = 0.0
        }
        
        playbackTimer?.invalidate()
        playbackTimer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { [weak self] _ in
            guard let self = self else { return }
            if self.currentTime + 0.05 <= self.maxTime {
                self.currentTime += 0.05
            } else {
                self.currentTime = self.maxTime
                self.pause()
            }
        }
    }
    
    func pause() {
        isPlaying = false
        playbackTimer?.invalidate()
        playbackTimer = nil
    }
    
    func skip(seconds: Double) {
        let target = currentTime + seconds
        currentTime = max(0.0, min(maxTime, target))
    }
    
    // Instantaneous O(log N) telemetry lookup across chronological logs
    func lookupTelemetry(for targetTimestamp: Double) -> (speed: Double, distance: Double) {
        guard !records.isEmpty else { return (0.0, 0.0) }
        var low = 0
        var high = records.count - 1
        while low <= high {
            let mid = (low + high) / 2
            if records[mid].timestamp < targetTimestamp {
                low = mid + 1
            } else if records[mid].timestamp > targetTimestamp {
                high = mid - 1
            } else {
                return (records[mid].userSpeed, records[mid].userDistance)
            }
        }
        let idx1 = max(0, min(records.count - 1, low))
        let idx2 = max(0, min(records.count - 1, high))
        let bestIdx = (abs(records[idx1].timestamp - targetTimestamp) < abs(records[idx2].timestamp - targetTimestamp)) ? idx1 : idx2
        return (records[bestIdx].userSpeed, records[bestIdx].userDistance)
    }
    
    private func updateTelemetryForCurrentTime() {
        let absCurrent = minTimestamp + currentTime
        let tel = lookupTelemetry(for: absCurrent)
        self.currentSpeed = tel.speed
        self.currentOdometer = tel.distance
    }
    
    // SPATIALLY ANCHORED GROUND FRAME PROJECTION:
    // Computes ground metric coordinates relative to wearer's scrubber position in real time
    func computeGroundEntities() -> (obstacles: [(label: String, xMeters: Double, yMeters: Double, widthMeters: Double, depthMeters: Double)],
                                     trails: [(id: String, points: [CGPoint], head: CGPoint, vx: Double, vy: Double)]) {
        let absCurrent = minTimestamp + currentTime
        // Direct telemetry lookup guarantees 100% synchronization even during rapid slider scrubbing
        let currentDist = lookupTelemetry(for: absCurrent).distance
        
        // 1. Obstacles within active temporal window (1.5s tolerance for manual scrubbing)
        let activeObs = records.filter { $0.entityType == "obstacle" && abs($0.timestamp - absCurrent) <= 1.5 }
        var uniqueObs: [String: LoggedVectorRecord] = [:]
        for o in activeObs {
            uniqueObs[o.idOrLabel] = o
        }
        
        var renderedObstacles: [(label: String, xMeters: Double, yMeters: Double, widthMeters: Double, depthMeters: Double)] = []
        for (_, obs) in uniqueObs {
            let distanceAhead = max(0.8, min(14.0, 1.6 / max(0.08, obs.height)))
            let lateralOffset = (obs.x - 0.5) * distanceAhead * 1.05
            
            let worldY = obs.userDistance + distanceAhead
            let relY = worldY - currentDist
            
            // Culled only once past 2.5m behind or beyond 14m ahead
            if relY >= -2.5 && relY <= 14.0 {
                let wM = max(0.6, obs.width * distanceAhead * 0.9)
                renderedObstacles.append((label: obs.idOrLabel, xMeters: lateralOffset, yMeters: relY, widthMeters: wM, depthMeters: 0.8))
            }
        }
        
        // 2. Pedestrian Trajectories (Keeps active tracks up to current scrub time)
        let pastPeople = records.filter { $0.entityType == "person" && $0.timestamp <= absCurrent && (absCurrent - $0.timestamp) <= 18.0 }
        var peopleGroups: [String: [LoggedVectorRecord]] = [:]
        for p in pastPeople {
            peopleGroups[p.idOrLabel, default: []].append(p)
        }
        
        var renderedTrails: [(id: String, points: [CGPoint], head: CGPoint, vx: Double, vy: Double)] = []
        
        for (trackId, samples) in peopleGroups {
            // Ensure the track was seen recently relative to the current scrubber head
            guard let latest = samples.last, (absCurrent - latest.timestamp) <= 1.5 else { continue }
            
            var metricPoints: [CGPoint] = []
            
            for pt in samples {
                let distAhead = max(0.8, min(14.0, 1.65 / max(0.08, pt.height)))
                let lateral = (pt.x - 0.5) * distAhead * 1.05
                
                let worldY = pt.userDistance + distAhead
                let relY = worldY - currentDist
                
                if relY >= -2.5 && relY <= 14.0 {
                    metricPoints.append(CGPoint(x: lateral, y: relY))
                }
            }
            
            if let lastPt = metricPoints.last {
                renderedTrails.append((id: trackId, points: metricPoints, head: lastPt, vx: latest.vx, vy: latest.vy))
            }
        }
        
        return (renderedObstacles, renderedTrails)
    }
}

struct VectorPlaybackView: View {
    @Environment(\.presentationMode) var presentationMode
    @StateObject private var viewModel = PlaybackViewModel()
    
    private let trackColors: [Color] = [.cyan, .yellow, .green, .purple, .pink, .teal, .indigo, .mint]

    var body: some View {
        NavigationView {
            ZStack {
                Color(red: 0.07, green: 0.07, blue: 0.09).edgesIgnoringSafeArea(.all)
                
                VStack(spacing: 0) {
                    // Session File Selector & Ground Telemetry Banner
                    HStack {
                        if !viewModel.availableSessions.isEmpty {
                            Picker("Select Session", selection: Binding(
                                get: { viewModel.selectedSession ?? viewModel.availableSessions[0] },
                                set: { viewModel.loadSessionData(file: $0) }
                            )) {
                                ForEach(viewModel.availableSessions) { session in
                                    Text(session.displayName).tag(session)
                                }
                            }
                            .pickerStyle(MenuPickerStyle())
                            .accentColor(.cyan)
                        }
                        
                        Spacer()
                        
                        HStack(spacing: 8) {
                            Text(String(format: "%.1f m/s", viewModel.currentSpeed))
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .foregroundColor(.green)
                            Text(String(format: "%.1f m walked", viewModel.currentOdometer))
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.8))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.white.opacity(0.10))
                        .cornerRadius(6)
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 8)

                    // Top-Down Metric Ground Map Canvas
                    GeometryReader { geo in
                        let size = geo.size
                        let entities = viewModel.computeGroundEntities()
                        
                        let lateralRange: Double = 8.0 // -4m to +4m span
                        let forwardRange: Double = 16.0 // -2.5m behind to +13.5m ahead
                        
                        let toScreenX = { (xM: Double) -> CGFloat in
                            return CGFloat((xM + (lateralRange / 2.0)) / lateralRange) * size.width
                        }
                        
                        let toScreenY = { (yM: Double) -> CGFloat in
                            let norm = (13.5 - yM) / forwardRange
                            return CGFloat(norm) * size.height
                        }
                        
                        ZStack {
                            // 1. Metric Distance Radar Grid
                            Canvas { context, canvasSize in
                                for xM in [-2.0, 0.0, 2.0] {
                                    let sx = toScreenX(xM)
                                    var p = Path()
                                    p.move(to: CGPoint(x: sx, y: 0))
                                    p.addLine(to: CGPoint(x: sx, y: canvasSize.height))
                                    context.stroke(p, with: .color(.white.opacity(xM == 0 ? 0.25 : 0.08)), lineWidth: 1)
                                }
                                
                                for yM in stride(from: 2.0, through: 12.0, by: 2.0) {
                                    let sy = toScreenY(yM)
                                    var p = Path()
                                    p.move(to: CGPoint(x: 0, y: sy))
                                    p.addLine(to: CGPoint(x: canvasSize.width, y: sy))
                                    context.stroke(p, with: .color(.white.opacity(0.12)), lineWidth: 1)
                                }
                            }

                            // 2. Range Markers
                            VStack(spacing: 0) {
                                ForEach([12, 10, 8, 6, 4, 2], id: \.self) { meter in
                                    Text("\(meter)m")
                                        .font(.system(size: 9, weight: .bold, design: .monospaced))
                                        .foregroundColor(.white.opacity(0.35))
                                        .position(x: 20, y: toScreenY(Double(meter)))
                                }
                            }

                            // 3. Ground Obstacles
                            ForEach(0..<entities.obstacles.count, id: \.self) { idx in
                                let obs = entities.obstacles[idx]
                                let sx = toScreenX(obs.xMeters)
                                let sy = toScreenY(obs.yMeters)
                                let sw = max(24, CGFloat(obs.widthMeters / lateralRange) * size.width)
                                let sh = max(16, CGFloat(obs.depthMeters / forwardRange) * size.height)
                                
                                ZStack {
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(Color.red, lineWidth: 2)
                                        .background(Color.red.opacity(0.35))
                                    Text(obs.label)
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 4)
                                        .padding(.vertical, 1)
                                        .background(Color.red.opacity(0.85))
                                        .cornerRadius(3)
                                }
                                .frame(width: sw, height: sh)
                                .position(x: sx, y: sy)
                            }

                            // 4. Ground-Anchored Trajectories & Vector Arrows
                            Canvas { context, _ in
                                for trail in entities.trails {
                                    guard let intId = Int(trail.id), trail.points.count > 0 else { continue }
                                    let color = trackColors[intId % trackColors.count]
                                    
                                    // Avoidance curve line
                                    if trail.points.count > 1 {
                                        var path = Path()
                                        let first = trail.points[0]
                                        path.move(to: CGPoint(x: toScreenX(Double(first.x)), y: toScreenY(Double(first.y))))
                                        
                                        for pt in trail.points.dropFirst() {
                                            path.addLine(to: CGPoint(x: toScreenX(Double(pt.x)), y: toScreenY(Double(pt.y))))
                                        }
                                        context.stroke(path, with: .color(color.opacity(0.75)), lineWidth: 3)
                                    }
                                    
                                    // Centroid & Velocity Vector
                                    let headX = toScreenX(Double(trail.head.x))
                                    let headY = toScreenY(Double(trail.head.y))
                                    
                                    let dot = CGRect(x: headX - 5, y: headY - 5, width: 10, height: 10)
                                    context.fill(Path(ellipseIn: dot), with: .color(color))
                                    
                                    let arrowEndX = headX + CGFloat(trail.vx * 18.0)
                                    let arrowEndY = headY - CGFloat(trail.vy * 18.0)
                                    
                                    var vectorPath = Path()
                                    vectorPath.move(to: CGPoint(x: headX, y: headY))
                                    vectorPath.addLine(to: CGPoint(x: arrowEndX, y: arrowEndY))
                                    context.stroke(vectorPath, with: .color(color), lineWidth: 3)
                                }
                            }

                            // 5. Wearer Origin
                            VStack(spacing: 2) {
                                Image(systemName: "triangle.fill")
                                    .font(.system(size: 15))
                                    .foregroundColor(.white)
                                Text("You")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundColor(.white.opacity(0.85))
                            }
                            .position(x: toScreenX(0.0), y: toScreenY(0.0))
                            
                            Text("--- Passed Objects Culled Behind You ---")
                                .font(.system(size: 8, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white.opacity(0.25))
                                .position(x: size.width * 0.5, y: toScreenY(-2.0))
                        }
                    }
                    .background(Color.black)
                    .cornerRadius(14)
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.white.opacity(0.18), lineWidth: 1))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)

                    // Playback Controls with Continuous Scrub Binding
                    VStack(spacing: 8) {
                        HStack {
                            Text(String(format: "Time: %.1fs (%02d:%02d)", viewModel.currentTime, Int(viewModel.currentTime) / 60, Int(viewModel.currentTime) % 60))
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white)
                            Spacer()
                            Text(String(format: "Total: %.1fs (%02d:%02d)", viewModel.maxTime, Int(viewModel.maxTime) / 60, Int(viewModel.maxTime) % 60))
                                .font(.system(size: 13, weight: .semibold, design: .monospaced))
                                .foregroundColor(.gray)
                        }
                        
                        Slider(
                            value: Binding(
                                get: { viewModel.currentTime },
                                set: { newValue in
                                    viewModel.currentTime = newValue
                                }
                            ),
                            in: 0...max(0.1, viewModel.maxTime),
                            onEditingChanged: { isEditing in
                                if isEditing { viewModel.pause() }
                            }
                        )
                        .accentColor(.cyan)
                        
                        HStack(spacing: 24) {
                            Button(action: { viewModel.skip(seconds: -30.0) }) {
                                Image(systemName: "gobackward.30")
                                    .font(.system(size: 20))
                                    .foregroundColor(.white)
                            }
                            
                            Button(action: {
                                viewModel.pause()
                                viewModel.currentTime = 0.0
                            }) {
                                Image(systemName: "backward.end.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(.white)
                            }
                            
                            Button(action: { viewModel.togglePlayback() }) {
                                Image(systemName: viewModel.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 42))
                                    .foregroundColor(.cyan)
                            }
                            
                            Button(action: {
                                viewModel.pause()
                                viewModel.currentTime = viewModel.maxTime
                            }) {
                                Image(systemName: "forward.end.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(.white)
                            }
                            
                            Button(action: { viewModel.skip(seconds: 30.0) }) {
                                Image(systemName: "goforward.30")
                                    .font(.system(size: 20))
                                    .foregroundColor(.white)
                            }
                        }
                        .padding(.top, 4)
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 12)
                    .background(Color(red: 0.12, green: 0.12, blue: 0.15))
                    .cornerRadius(14)
                    .padding(.horizontal, 16)
                    .padding(.bottom, 16)
                }
            }
            .navigationTitle("Social Vector Radar")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        presentationMode.wrappedValue.dismiss()
                    }
                    .font(.system(size: 16, weight: .bold))
                    .foregroundColor(.cyan)
                }
            }
        }
    }
}
