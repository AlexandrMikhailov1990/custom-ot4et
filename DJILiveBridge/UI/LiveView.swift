import SwiftUI

/// Экран эфира (F-08, F-11, F-12): превью, таймер, статусы назначений, управление.
struct LiveView: View {
    @EnvironmentObject private var store: DestinationStore
    @EnvironmentObject private var session: StreamSession
    @EnvironmentObject private var chatCenter: UnifiedChatCenter
    @Environment(\.dismiss) private var dismiss

    @State private var showStopConfirmation = false

    private var anyPublishing: Bool {
        session.destinationStates.values.contains { $0.isPublishing }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                preview
                statsRow
                cameraRow
                if let warning = session.warningText {
                    warningBanner(warning)
                }
                destinationsList
                UnifiedChatPanel()
                controls
                ForegroundWarningBanner()
            }
            .padding()
        }
        .navigationTitle("Эфир")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Страховочный старт единого чата, если эфир уже идёт (например, возврат с главного экрана).
            chatCenter.isStreaming = session.isLive
            if session.isLive, !chatCenter.isRunning {
                chatCenter.start(destinations: session.activeDestinations)
            }
        }
        .confirmationDialog("Остановить эфир?", isPresented: $showStopConfirmation, titleVisibility: .visible) {
            Button("Остановить", role: .destructive) {
                chatCenter.isStreaming = false
                chatCenter.stop()
                session.stop()
                dismiss()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Трансляция прекратится на всех назначениях. Локальная запись не ведётся.")
        }
        .alert("Ошибка", isPresented: Binding(
            get: { session.errorMessage != nil },
            set: { if !$0 { session.errorMessage = nil } }
        )) {
            Button("Понятно", role: .cancel) { session.errorMessage = nil }
        } message: {
            Text(session.errorMessage ?? "")
        }
    }

    // MARK: Превью

    private var preview: some View {
        ZStack {
            Color.black
            if let layer = session.previewLayer {
                CapturePreviewView(captureLayer: layer)
            } else if let image = session.previewImage {
                Image(uiImage: UIImage(cgImage: image))
                    .resizable()
                    .scaledToFill()
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "video.slash")
                        .font(.title2)
                    Text(session.isLive ? "Ожидание кадров…" : "Камера запускается…")
                        .font(.footnote)
                }
                .foregroundColor(.white.opacity(0.8))
            }
            ChatOverlayView()
            if anyPublishing {
                VStack {
                    HStack {
                        HStack(spacing: 6) {
                            Circle().fill(.white).frame(width: 8, height: 8)
                            Text("LIVE").font(.caption.bold()).foregroundColor(.white)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.red)
                        .cornerRadius(6)
                        Spacer()
                    }
                    Spacer()
                }
                .padding(10)
            }
        }
        .frame(height: 260)
        .clipped()
        .cornerRadius(12)
    }

    // MARK: Статистика

    private var statsRow: some View {
        HStack(spacing: 12) {
            statCell(title: "Длительность", value: FormatHelper.duration(session.elapsed))
            statCell(title: "Кодек видео", value: FormatHelper.bitrate(session.currentVideoBitrateBps))
            statCell(title: "Исходящий трафик", value: FormatHelper.bitrate(session.measuredEgressBps))
        }
    }

    private func statCell(title: String, value: String) -> some View {
        VStack(spacing: 2) {
            Text(value).font(.subheadline.bold()).lineLimit(1).minimumScaleFactor(0.7)
            Text(title).font(.caption2).foregroundColor(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
    }

    private var cameraRow: some View {
        HStack {
            Image(systemName: "video.fill")
            Text(session.cameraStateText).font(.subheadline)
            Spacer()
            if let battery = session.cameraBatteryPercent {
                Text("Камера \(battery)%")
                    .font(.caption)
                    .foregroundColor(battery < 20 ? .red : .secondary)
            }
        }
    }

    private func warningBanner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
            Text(text).font(.footnote)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(Color.orange.opacity(0.12))
        .cornerRadius(10)
    }

    // MARK: Назначения и управление

    private var destinationsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Назначения").font(.headline)
            ForEach(store.destinations) { destination in
                let state = session.destinationStates[destination.id] ?? .idle
                HStack(spacing: 10) {
                    StatusDot(state: state)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(destination.name).font(.body)
                        Text(state.humanText)
                            .font(.caption)
                            .foregroundColor(stateColor(state))
                    }
                    Spacer()
                    if session.supportsDestinationPause {
                        let isPaused = state == .paused
                        Button(isPaused ? "Возобновить" : "Пауза") {
                            session.setDestinationPaused(!isPaused, destinationID: destination.id)
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(10)
                .background(Color(.secondarySystemBackground))
                .cornerRadius(10)
            }
        }
    }

    private func stateColor(_ state: DestinationRuntimeState) -> Color {
        switch state {
        case .publishing: return .green
        case .connecting, .reconnecting: return .orange
        case .failed: return .red
        default: return .secondary
        }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button {
                session.isMuted.toggle()
            } label: {
                Label(session.isMuted ? "Без звука" : "Со звуком",
                      systemImage: session.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(session.currentVideoBitrateBps == 0 && !session.supportsDestinationPause)

            Button(role: .destructive) {
                showStopConfirmation = true
            } label: {
                Label("Стоп", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
    }
}
