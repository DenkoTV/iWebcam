import AVFoundation
import Combine
import UIKit

/// Verbindet Kamera -> Encoder -> MPEG-TS -> SRT und liefert den Zustand für die Oberfläche.
final class StreamController: ObservableObject {
    enum Resolution: String, CaseIterable, Identifiable {
        case uhd = "4K"
        case fhd = "1080p"

        var id: String { rawValue }
        var width: Int32 { self == .uhd ? 3840 : 1920 }
        var height: Int32 { self == .uhd ? 2160 : 1080 }
    }

    @Published var resolution: Resolution = .uhd
    @Published var fps: Int = 30
    @Published var codec: TSMuxer.Codec = .hevc
    @Published var bitrateMbps: Double = 30

    @Published private(set) var isRunning = false
    @Published private(set) var status = "Bereit"
    @Published private(set) var connectionText = "Kein Empfänger verbunden"
    @Published private(set) var streamURL = ""
    @Published private(set) var thermalText = ""
    @Published private(set) var statsText = ""

    let camera = CameraCapture()
    let port = 9000
    /// SRT-Puffer in ms. Klein halten; bei Aussetzern im WLAN erhöhen.
    let latencyMs = 40

    private let sessionQueue = DispatchQueue(label: "stream.session")
    private let sendQueue = DispatchQueue(label: "stream.send", qos: .userInteractive)
    private var encoder: VideoEncoder?
    private var server: SRTServer?
    private var statsTimer: Timer?

    private let statsLock = NSLock()
    private var bytesSent = 0
    private var framesSent = 0

    init() {
        updateThermal()
        refreshURL()
        NotificationCenter.default.addObserver(
            forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            self?.updateThermal()
        }
    }

    func refreshURL() {
        let ip = NetworkInfo.wifiIPv4() ?? "<iPhone-IP>"
        // ffmpeg (OBS-Medienquelle) erwartet die SRT-Latenz in Mikrosekunden.
        streamURL = "srt://\(ip):\(port)?mode=caller&latency=\(latencyMs * 1000)"
    }

    func start() {
        guard !isRunning else { return }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            break
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { self.start() } else { self.status = "Kein Kamerazugriff" }
                }
            }
            return
        default:
            status = "Bitte Kamerazugriff in den iOS-Einstellungen erlauben"
            return
        }

        let resolution = self.resolution
        let fps = self.fps
        let codec = self.codec
        let bitrate = Int(bitrateMbps * 1_000_000)
        let port = self.port
        let latencyMs = self.latencyMs

        isRunning = true
        status = "Starte …"
        refreshURL()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            do {
                try self.camera.configure(width: resolution.width, height: resolution.height, fps: fps)

                let encoder = try VideoEncoder(config: .init(
                    width: resolution.width, height: resolution.height,
                    fps: fps, bitrate: bitrate, codec: codec))
                let muxer = TSMuxer(codec: codec)
                let server = SRTServer(port: port, latencyMs: latencyMs)

                server.onClientChanged = { [weak self, weak encoder] peer in
                    if peer != nil { encoder?.requestKeyframe() }
                    DispatchQueue.main.async {
                        self?.connectionText = peer.map { "Verbunden mit \($0)" } ?? "Kein Empfänger verbunden"
                    }
                }

                encoder.onEncoded = { [weak self, weak server] accessUnit, pts, isKeyframe in
                    guard let self, let server else { return }
                    self.sendQueue.async {
                        let packets = muxer.mux(accessUnit: accessUnit, pts: pts, isKeyframe: isKeyframe)
                        if server.send(packets) { self.countSent(bytes: packets.count) }
                    }
                }

                // Nur kodieren, wenn OBS verbunden ist: spart Akku und Wärme.
                self.camera.onFrame = { [weak encoder, weak server] pixelBuffer, pts in
                    guard let server, server.hasClient else { return }
                    encoder?.encode(pixelBuffer, pts: pts)
                }

                try server.start()
                self.encoder = encoder
                self.server = server
                self.camera.start()

                let lowLatency = encoder.lowLatency
                DispatchQueue.main.async {
                    self.status = lowLatency ? "Läuft (Low-Latency-Encoder)" : "Läuft"
                    UIApplication.shared.isIdleTimerDisabled = true
                    self.startStatsTimer()
                }
            } catch {
                self.camera.onFrame = nil
                self.camera.stop()
                self.encoder?.invalidate()
                self.encoder = nil
                self.server?.stop()
                self.server = nil
                DispatchQueue.main.async {
                    self.isRunning = false
                    self.status = "Fehler: \(error.localizedDescription)"
                }
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        statsTimer?.invalidate()
        statsTimer = nil

        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.camera.onFrame = nil
            self.camera.stop()
            self.encoder?.invalidate()
            self.encoder = nil
            self.server?.stop()
            self.server = nil
            DispatchQueue.main.async {
                self.isRunning = false
                self.status = "Gestoppt"
                self.connectionText = "Kein Empfänger verbunden"
                self.statsText = ""
                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }

    // MARK: - Anzeige

    private func countSent(bytes: Int) {
        statsLock.lock()
        bytesSent += bytes
        framesSent += 1
        statsLock.unlock()
    }

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.statsLock.lock()
            let bytes = self.bytesSent
            let frames = self.framesSent
            self.bytesSent = 0
            self.framesSent = 0
            self.statsLock.unlock()
            self.statsText = String(format: "%.1f Mbit/s · %d fps gesendet", Double(bytes) * 8 / 1_000_000, frames)
        }
    }

    private func updateThermal() {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermalText = "Temperatur: normal"
        case .fair: thermalText = "Temperatur: warm"
        case .serious: thermalText = "Temperatur: heiß, Bitrate oder fps senken"
        case .critical: thermalText = "Temperatur: kritisch"
        @unknown default: thermalText = ""
        }
    }
}
