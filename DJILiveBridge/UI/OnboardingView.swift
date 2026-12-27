import AVFoundation
import CoreBluetooth
import SwiftUI

/// Онбординг (F-11): что умеет приложение + запрос разрешений.
struct OnboardingView: View {
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @StateObject private var bluetoothHelper = BluetoothPermissionHelper()
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var micStatus = AVCaptureDevice.authorizationStatus(for: .audio)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    header

                    VStack(alignment: .leading, spacing: 12) {
                        featureRow(icon: "video.fill", text: "Стрим с камеры DJI (Osmo Pocket 3, Action) или камеры iPhone на Twitch, YouTube, VK Видео и любой RTMP-сервер.")
                        featureRow(icon: "rectangle.stack.fill", text: "Мультистрим: одно кодирование — до трёх платформ одновременно, с автопереподключением упавшего потока.")
                        featureRow(icon: "lock.fill", text: "Stream key хранятся только в Keychain и никогда не пишутся в логи.")
                        featureRow(icon: "exclamationmark.triangle.fill", text: "iOS не разрешает камере работать в фоне: держите приложение открытым во время эфира.")
                    }

                    permissionSection

                    Button {
                        hasCompletedOnboarding = true
                    } label: {
                        Text("Начать")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding()
            }
            .navigationTitle("DJI Live Bridge")
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Прямые эфиры с DJI по всему интернету")
                .font(.title2.bold())
            Text("Подключите камеру, выберите платформы и нажмите «В эфир» — меньше минуты до первого стрима.")
                .foregroundColor(.secondary)
        }
    }

    private var permissionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Разрешения").font(.headline)
            permissionRow(title: "Камера", status: statusText(cameraStatus), granted: cameraStatus == .authorized) {
                AVCaptureDevice.requestAccess(for: .video) { _ in
                    DispatchQueue.main.async {
                        cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
                    }
                }
            }
            permissionRow(title: "Микрофон", status: statusText(micStatus), granted: micStatus == .authorized) {
                AVCaptureDevice.requestAccess(for: .audio) { _ in
                    DispatchQueue.main.async {
                        micStatus = AVCaptureDevice.authorizationStatus(for: .audio)
                    }
                }
            }
            permissionRow(title: "Bluetooth (камера DJI)", status: bluetoothHelper.statusText,
                          granted: bluetoothHelper.isAuthorized) {
                bluetoothHelper.request()
            }
            HStack {
                Image(systemName: "network")
                Text("Локальная сеть").font(.body)
                Spacer()
                Text("Запросится при подключении камеры по Wi-Fi")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.trailing)
            }
        }
    }

    private func featureRow(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .foregroundColor(.accentColor)
                .frame(width: 24)
            Text(text).font(.subheadline)
        }
    }

    private func permissionRow(title: String, status: String, granted: Bool, action: @escaping () -> Void) -> some View {
        HStack {
            Text(title)
            Spacer()
            if granted {
                Label(status, systemImage: "checkmark.circle.fill")
                    .foregroundColor(.green)
                    .font(.footnote)
            } else {
                Button(status) { action() }
                    .font(.footnote)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
    }

    private func statusText(_ status: AVAuthorizationStatus) -> String {
        switch status {
        case .authorized: return "Разрешено"
        case .denied, .restricted: return "Запрещено"
        case .notDetermined: return "Разрешить"
        @unknown default: return "Неизвестно"
        }
    }
}

/// Запрос Bluetooth через создание CBCentralManager (F-01: BLE — канал сопряжения DJI).
final class BluetoothPermissionHelper: NSObject, ObservableObject, CBCentralManagerDelegate {
    @Published var statusText = "Разрешить"
    @Published var isAuthorized = false

    private var manager: CBCentralManager?

    override init() {
        super.init()
        refresh()
    }

    func request() {
        // Создание менеджера показывает системный диалог разрешения.
        manager = CBCentralManager(delegate: self, queue: nil)
    }

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        refresh()
    }

    private func refresh() {
        if CBCentralManager.authorization == .allowedAlways {
            isAuthorized = true
            statusText = "Разрешено"
        } else {
            isAuthorized = false
            statusText = "Разрешить"
        }
    }
}
