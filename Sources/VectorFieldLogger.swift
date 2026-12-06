import Foundation
import CoreGraphics

struct VectorSample: Codable {
    let timestamp: TimeInterval
    let x: Double
    let y: Double
    let vx: Double
    let vy: Double
    let width: Double
    let height: Double
    var userSpeed: Double?
    var userDistance: Double?
}

struct StaticObstacleSample: Codable {
    let label: String
    let x: Double
    let y: Double
    let width: Double
    let height: Double
    let firstDetected: TimeInterval
    let lastDetected: TimeInterval
    var userSpeed: Double?
    var userDistance: Double?
}

struct TrajectoryTrack: Codable {
    let trackId: Int
    let label: String
    var samples: [VectorSample]
}

struct VectorFieldSession: Codable {
    let sessionId: String
    let startTime: String
    var obstacles: [StaticObstacleSample]
    var tracks: [TrajectoryTrack]
}

class VectorFieldLogger {
    static let shared = VectorFieldLogger()
    
    private let fileQueue = DispatchQueue(label: "com.bvinav.vectorLogger", qos: .utility)
    private var currentSession: VectorFieldSession?
    private var sessionURL: URL?
    private var csvURL: URL?
    private var activeTracksDict: [Int: TrajectoryTrack] = [:]
    private var recordedObstacles: [String: StaticObstacleSample] = [:]
    
    // Live sensor-driven movement metrics
    private var currentUserSpeed: Double = 0.0
    private var currentUserDistance: Double = 0.0
    
    private init() {
        startNewSession()
    }
    
    func updateUserMovement(speed: Double, distance: Double) {
        fileQueue.async {
            self.currentUserSpeed = max(0.0, speed)
            self.currentUserDistance = max(0.0, distance)
        }
    }
    
    func startNewSession() {
        fileQueue.async {
            let dateFormatter = DateFormatter()
            dateFormatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let dateStr = dateFormatter.string(from: Date())
            
            let fileManager = FileManager.default
            guard let docsDir = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
            let vectorDir = docsDir.appendingPathComponent("VectorFields", isDirectory: true)
            
            try? fileManager.createDirectory(at: vectorDir, withIntermediateDirectories: true)
            
            let sessionFile = vectorDir.appendingPathComponent("VectorField_\(dateStr).json")
            let csvFile = vectorDir.appendingPathComponent("VectorField_\(dateStr).csv")
            
            self.sessionURL = sessionFile
            self.csvURL = csvFile
            
            self.currentSession = VectorFieldSession(
                sessionId: UUID().uuidString,
                startTime: dateStr,
                obstacles: [],
                tracks: []
            )
            self.activeTracksDict.removeAll()
            self.recordedObstacles.removeAll()
            self.currentUserSpeed = 0.0
            self.currentUserDistance = 0.0
            
            // 15-column header: original 11 (x,y = normalized box center) + metric x_m,y_m, label, confidence
            let header = "timestamp,entity_type,id_or_label,x,y,vx,vy,width,height,user_speed,user_distance,x_m,y_m,label,confidence\n"
            try? header.write(to: csvFile, atomically: true, encoding: .utf8)
            
            print("[VectorFieldLogger] Session logging to: \(sessionFile.path)")
        }
    }
    
    func logObstacle(label: String, bbox: CGRect, timestamp: TimeInterval) {
        fileQueue.async {
            let cx = bbox.midX
            let cy = bbox.midY
            let key = "\(label)_\(Int(cx * 10))_\(Int(cy * 10))"
            let speed = self.currentUserSpeed
            let dist = self.currentUserDistance
            
            if var existing = self.recordedObstacles[key] {
                existing = StaticObstacleSample(
                    label: label,
                    x: (existing.x + cx) / 2.0,
                    y: (existing.y + cy) / 2.0,
                    width: bbox.width,
                    height: bbox.height,
                    firstDetected: existing.firstDetected,
                    lastDetected: timestamp,
                    userSpeed: speed,
                    userDistance: dist
                )
                self.recordedObstacles[key] = existing
            } else {
                let newObstacle = StaticObstacleSample(
                    label: label,
                    x: cx,
                    y: cy,
                    width: bbox.width,
                    height: bbox.height,
                    firstDetected: timestamp,
                    lastDetected: timestamp,
                    userSpeed: speed,
                    userDistance: dist
                )
                self.recordedObstacles[key] = newObstacle
            }
            
            let row = String(format: "%.3f,obstacle,%@,%.4f,%.4f,0.0,0.0,%.4f,%.4f,%.2f,%.2f\n",
                             timestamp, label, cx, cy, bbox.width, bbox.height, speed, dist)
            self.appendToCSV(row)
        }
    }
    
    func logTrackPoint(trackId: Int, label: String, bbox: CGRect, vx: Double, vy: Double, timestamp: TimeInterval) {
        fileQueue.async {
            let speed = self.currentUserSpeed
            let dist = self.currentUserDistance
            
            let sample = VectorSample(
                timestamp: timestamp,
                x: bbox.midX,
                y: bbox.midY,
                vx: vx,
                vy: vy,
                width: bbox.width,
                height: bbox.height,
                userSpeed: speed,
                userDistance: dist
            )
            
            if var track = self.activeTracksDict[trackId] {
                track.samples.append(sample)
                self.activeTracksDict[trackId] = track
            } else {
                let newTrack = TrajectoryTrack(trackId: trackId, label: label, samples: [sample])
                self.activeTracksDict[trackId] = newTrack
            }
            
            let row = String(format: "%.3f,person,%d,%.4f,%.4f,%.4f,%.4f,%.4f,%.4f,%.2f,%.2f\n",
                             timestamp, trackId, sample.x, sample.y, vx, vy, bbox.width, bbox.height, speed, dist)
            self.appendToCSV(row)
        }
    }
    
    /// Append one pre-formatted CSV row to the current session file (used by NavigationArbiter).
    func appendRow(_ row: String) {
        fileQueue.async {
            self.appendToCSV(row)
        }
    }

    func flushToDisk() {
        fileQueue.async {
            guard var session = self.currentSession, let url = self.sessionURL else { return }
            session.obstacles = Array(self.recordedObstacles.values)
            session.tracks = Array(self.activeTracksDict.values)
            
            let encoder = JSONEncoder()
            encoder.outputFormatting = .prettyPrinted
            if let data = try? encoder.encode(session) {
                try? data.write(to: url, options: .atomic)
            }
        }
    }
    
    private func appendToCSV(_ text: String) {
        guard let url = csvURL, let data = text.data(using: .utf8) else { return }
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                let handle = try FileHandle(forWritingTo: url)
                try handle.seekToEnd()
                try handle.write(contentsOf: data)
                try handle.close()
            } else {
                try data.write(to: url, options: .atomic)
            }
        } catch {
            print("[VectorFieldLogger] CSV append error: \(error)")
        }
    }
}
