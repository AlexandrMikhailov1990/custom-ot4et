import AVFoundation
import SwiftUI

/// Цветная точка статуса назначения (F-12): зелёный — в эфире,
/// жёлтый — подключение/переподключение, красный — ошибка, серый — прочее.
struct StatusDot: View {
    let state: DestinationRuntimeState

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 10, height: 10)
            .overlay(Circle().stroke(Color.primary.opacity(0.15), lineWidth: 1))
    }

    private var color: Color {
        switch state {
        case .publishing: return .green
        case .connecting, .reconnecting: return .yellow
        case .failed: return .red
        case .idle, .paused, .stopped: return .gray
        }
    }
}

/// Превью захвата iPhone: слой с той же AVCaptureSession.
struct CapturePreviewView: UIViewRepresentable {
    let captureLayer: AVCaptureVideoPreviewLayer

    func makeUIView(context: Context) -> PreviewUIView {
        let view = PreviewUIView()
        view.previewLayer.session = captureLayer.session
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewUIView, context: Context) {}

    final class PreviewUIView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer {
            // swiftlint:disable:next force_cast
            layer as! AVCaptureVideoPreviewLayer
        }
    }
}

enum FormatHelper {
    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    static func bitrate(_ bps: Int) -> String {
        if bps >= 1_000_000 {
            return String(format: "%.1f Мбит/с", Double(bps) / 1_000_000)
        }
        return "\(bps / 1000) кбит/с"
    }
}

/// Баннер-предупреждение о фоновом режиме (ТЗ 6.4): виден всегда на главном экране.
struct ForegroundWarningBanner: View {
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
            Text("Во время эфира держите приложение открытым — iOS останавливает камеру и кодер в фоне.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(10)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(10)
    }
}
