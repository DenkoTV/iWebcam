import AVFoundation
import SwiftUI

struct ContentView: View {
    @StateObject private var controller = StreamController()
    @State private var showPreview = true

    var body: some View {
        HStack(spacing: 0) {
            ZStack {
                Color.black
                if showPreview {
                    CameraPreview(session: controller.camera.session)
                } else {
                    Text("Vorschau aus (spart Akku)")
                        .foregroundColor(.gray)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("iPhone Webcam")
                        .font(.title2.bold())

                    VStack(alignment: .leading, spacing: 4) {
                        Text(controller.status).font(.headline)
                        Text(controller.connectionText)
                        if !controller.statsText.isEmpty {
                            Text(controller.statsText).monospacedDigit()
                        }
                        Text(controller.thermalText).foregroundColor(.secondary)
                    }
                    .font(.subheadline)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("In OBS als Medienquelle eintragen:")
                            .font(.caption)
                            .foregroundColor(.secondary)
                        Text(controller.streamURL)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }

                    Group {
                        Picker("Auflösung", selection: $controller.resolution) {
                            ForEach(StreamController.Resolution.allCases) { Text($0.rawValue).tag($0) }
                        }
                        Picker("Bildrate", selection: $controller.fps) {
                            Text("30 fps").tag(30)
                            Text("60 fps").tag(60)
                        }
                        Picker("Codec", selection: $controller.codec) {
                            ForEach(TSMuxer.Codec.allCases) { Text($0.rawValue).tag($0) }
                        }
                        VStack(alignment: .leading) {
                            Text("Bitrate: \(Int(controller.bitrateMbps)) Mbit/s")
                            Slider(value: $controller.bitrateMbps, in: 5...80, step: 5)
                        }
                    }
                    .pickerStyle(.segmented)
                    .disabled(controller.isRunning)

                    Toggle("Vorschau", isOn: $showPreview)

                    Button {
                        if controller.isRunning { controller.stop() } else { controller.start() }
                    } label: {
                        Text(controller.isRunning ? "Stoppen" : "Starten")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(controller.isRunning ? .red : .accentColor)
                }
                .padding()
            }
            .frame(width: 340)
        }
        .onAppear { controller.refreshURL() }
    }
}

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspect
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}
}

final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

    var previewLayer: AVCaptureVideoPreviewLayer {
        // swiftlint:disable:next force_cast
        layer as! AVCaptureVideoPreviewLayer
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Die App läuft nur im Querformat (Anschluss rechts), wie der Kamerasensor.
        if let connection = previewLayer.connection, connection.isVideoOrientationSupported {
            connection.videoOrientation = .landscapeRight
        }
    }
}
