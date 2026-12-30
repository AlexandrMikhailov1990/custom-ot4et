import SwiftUI

private struct LiveRoute: Hashable {}

/// Главный экран (F-11): статус камеры, назначения, пресет качества, кнопка «В эфир».
struct HomeView: View {
    @EnvironmentObject private var store: DestinationStore
    @EnvironmentObject private var session: StreamSession
    @EnvironmentObject private var chatCenter: UnifiedChatCenter

    @AppStorage("cameraSource") private var cameraSourceRaw = StreamSession.CameraSource.mock.rawValue
    @AppStorage("audioSource") private var audioSourceRaw = StreamSession.AudioSource.microphone.rawValue
    @AppStorage("presetID") private var presetID = QualityPreset.balanced.id
    @AppStorage("customWidth") private var customWidth = 1920
    @AppStorage("customHeight") private var customHeight = 1080
    @AppStorage("customFPS") private var customFPS = 30
    @AppStorage("customBitrateKbps") private var customBitrateKbps = 4500

    /// BLE-сессия DJI (синглтон): поиск/сопряжение камеры прямо на главном экране.
    @ObservedObject private var djiSession = DJIBLESession.shared
    @State private var djiWiFiPassword = DJIBLESession.shared.wifiPassword
    @State private var djiPairInProgress = false

    @State private var navigationPath = NavigationPath()
    @State private var showStartConfirmation = false
    @State private var showSettings = false
    @State private var localError: String?
    @State private var isPreparingBroadcast = false

    private var cameraSource: StreamSession.CameraSource {
        StreamSession.CameraSource(rawValue: cameraSourceRaw) ?? .mock
    }
    private var audioSource: StreamSession.AudioSource {
        StreamSession.AudioSource(rawValue: audioSourceRaw) ?? .microphone
    }

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ScrollView {
                VStack(spacing: 16) {
                    if session.isLive {
                        liveBanner
                    }
                    cameraSection
                    if cameraSource == .dji {
                        djiCameraSection
                    }
                    destinationsSection
                    qualitySection
                    audioSection
                    chatVoiceSection
                    ForegroundWarningBanner()
                    goLiveButton
                }
                .padding()
            }
            .navigationTitle("DJI Live Bridge")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Настройки")
                }
            }
            .navigationDestination(for: StreamDestination.self) { destination in
                DestinationEditView(destination: destination)
            }
            .navigationDestination(for: LiveRoute.self) { _ in
                LiveView()
            }
            .sheet(isPresented: $showSettings) {
                NavigationStack {
                    SettingsView()
                }
            }
            .confirmationDialog(
                "Начать трансляцию?",
                isPresented: $showStartConfirmation,
                titleVisibility: .visible
            ) {
                Button("В эфир") { startBroadcast() }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(confirmMessage)
            }
            .alert("Ошибка", isPresented: errorAlertBinding) {
                Button("Понятно", role: .cancel) { session.errorMessage = nil; localError = nil }
            } message: {
                Text(session.errorMessage ?? localError ?? "")
            }
        }
    }

    // MARK: Секции

    private var liveBanner: some View {
        Button {
            navigationPath.append(LiveRoute())
        } label: {
            HStack {
                Circle().fill(.red).frame(width: 10, height: 10)
                Text("Эфир идёт • \(FormatHelper.duration(session.elapsed))")
                    .font(.headline)
                Spacer()
                Image(systemName: "chevron.right")
            }
            .padding()
            .background(Color.red.opacity(0.12))
            .cornerRadius(12)
        }
        .buttonStyle(.plain)
    }

    private var cameraSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Источник видео").font(.headline)
            Picker("Источник видео", selection: $cameraSourceRaw) {
                ForEach(StreamSession.CameraSource.allCases, id: \.self) { source in
                    Text(source.rawValue).tag(source.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .disabled(session.isLive)

            HStack {
                Image(systemName: "video.fill")
                Text(session.isLive ? session.cameraStateText : cameraHint)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                Spacer()
                if let battery = session.cameraBatteryPercent {
                    Label("\(battery)%", systemImage: "battery.\(batteryLevelSymbol(battery))")
                        .font(.subheadline)
                        .foregroundColor(battery < 20 ? .red : .secondary)
                }
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var cameraHint: String {
        switch cameraSource {
        case .dji: return "Камера сама выйдет в Wi-Fi и начнёт RTMP-стрим (без DJI SDK)"
        case .iphone: return "Встроенная камера iPhone"
        case .usb: return "USB-камера в режиме веб-камеры (только iPad, iOS 17+)"
        case .mock: return "Синтетическая картинка для проверки RTMP"
        }
    }

    /// Пред-подключение DJI-камеры по BLE: поиск, выбор, сопряжение, поля Wi-Fi.
    private var djiCameraSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Камера DJI по Bluetooth (без DJI SDK)").font(.headline)

            HStack {
                Image(systemName: phaseSymbol)
                Text(djiSession.phase.statusText)
                    .font(.subheadline)
                    .foregroundColor(phaseColor)
                Spacer()
                if let battery = djiSession.batteryLevel {
                    Label("\(battery)%", systemImage: "battery.\(batteryLevelSymbol(battery))")
                        .font(.subheadline)
                        .foregroundColor(battery < 20 ? .red : .secondary)
                }
            }

            TextField("SSID Wi-Fi для камеры", text: Binding(
                get: { djiSession.wifiSSID },
                set: { djiSession.wifiSSID = $0 }))
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            SecureField("Пароль Wi-Fi", text: $djiWiFiPassword)
                .textFieldStyle(.roundedBorder)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .onChange(of: djiWiFiPassword) { newValue in
                    djiSession.wifiPassword = newValue
                }
            Text("Камера выйдет в эту сеть сама и будет транслировать напрямую на сервер. Сеть должна иметь доступ в интернет; iPhone останется пультом сопряжения — приложение держите открытым. Пароль хранится только в Keychain этого устройства.")
                .font(.footnote)
                .foregroundColor(.secondary)

            Button {
                djiSession.scanDevices()
            } label: {
                Label("Найти камеры DJI", systemImage: "magnifyingglass")
            }
            .disabled(session.isLive || isDJIConnectInProgress)

            if !djiSession.discoveredDevices.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Найдено рядом:").font(.subheadline).foregroundColor(.secondary)
                    ForEach(djiSession.discoveredDevices) { device in
                        Button {
                            connectDJI(to: device.id)
                        } label: {
                            HStack {
                                Image(systemName: djiSession.preferredDeviceID == device.id ? "checkmark.circle.fill" : "video.circle")
                                VStack(alignment: .leading) {
                                    Text(device.name)
                                    Text(device.model).font(.footnote).foregroundColor(.secondary)
                                }
                                Spacer()
                                Text("\(device.rssi) дБм").font(.footnote).foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                        .disabled(session.isLive || isDJIConnectInProgress)
                    }
                }
            }

            Text("Прямой стрим с камеры возможен только на одно назначение. Для мультистрима на 2–3 площадки выберите камерой iPhone.")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var isDJIConnectInProgress: Bool {
        djiPairInProgress
    }

    private var phaseSymbol: String {
        switch djiSession.phase {
        case .idle: return "video.slash"
        case .scanning, .connecting: return "magnifyingglass"
        case .pairing: return "link"
        case .paired, .resetting, .preparing, .wifiSetup, .configuring, .startingStream: return "video.fill"
        case .streaming: return "antenna.radiowaves.left.and.right"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var phaseColor: Color {
        switch djiSession.phase {
        case .failed: return .red
        case .streaming, .paired: return .green
        default: return .secondary
        }
    }

    private func connectDJI(to deviceID: UUID) {
        djiPairInProgress = true
        djiSession.connectAndPair(deviceID: deviceID) { _ in
            DispatchQueue.main.async { djiPairInProgress = false }
        }
    }

    private func batteryLevelSymbol(_ percent: Int) -> String {
        switch percent {
        case 76...100: return "100"
        case 51...75: return "75"
        case 26...50: return "50"
        case 1...25: return "25"
        default: return "0"
        }
    }

    private var destinationsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Назначения").font(.headline)
                Spacer()
                Text("\(store.enabledDestinations.count) из \(StreamDestination.maxActiveDestinations) в эфире")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                Button {
                    guard store.destinations.count < StreamDestination.maxActiveDestinations else {
                        localError = "Можно добавить не более \(StreamDestination.maxActiveDestinations) назначений."
                        return
                    }
                    let draft = StreamDestination(name: "Новое назначение", platform: .custom, baseURLString: "")
                    navigationPath.append(draft)
                } label: {
                    Image(systemName: "plus.circle.fill")
                }
                .accessibilityLabel("Добавить назначение")
            }

            if store.destinations.isEmpty {
                Text("Нет назначений. Нажмите «+», чтобы добавить Twitch, YouTube, VK или свой RTMP-сервер.")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            ForEach(store.destinations) { destination in
                destinationRow(destination)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private func destinationRow(_ destination: StreamDestination) -> some View {
        let runtimeState = session.destinationStates[destination.id] ?? .idle
        let hasKey = store.hasStreamKey(for: destination)
        return HStack(spacing: 10) {
            // Тап по строке (кроме тумблера) открывает редактор назначения:
            // без этого существующие назначения нельзя ни изменить, ни удалить.
            NavigationLink(value: destination) {
                HStack(spacing: 10) {
                    StatusDot(state: session.isLive ? runtimeState : .idle)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(destination.name).font(.body)
                        Text(destination.platform.displayName)
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let host = URL(string: destination.baseURLString)?.host {
                            Text(host)
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if destination.isEnabled && !hasKey {
                        Text("нет ключа")
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            }
            .buttonStyle(.plain)
            Toggle("", isOn: Binding(
                get: { destination.isEnabled },
                set: { store.setEnabled($0, for: destination) }
            ))
            .labelsHidden()
            .disabled(session.isLive)
            Image(systemName: "chevron.right")
                .font(.footnote)
                .foregroundColor(.secondary)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private var qualitySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Качество").font(.headline)
            Picker("Пресет качества", selection: $presetID) {
                ForEach(QualityPreset.all, id: \.id) { preset in
                    Text(preset.title).tag(preset.id)
                }
                Text("Ручной").tag("custom")
            }
            .pickerStyle(.segmented)

            if presetID == "custom" {
                customQualityControls
            } else if let preset = QualityPreset.all.first(where: { $0.id == presetID }) {
                Text("\(preset.width)×\(preset.height), \(preset.fps) fps, \(FormatHelper.bitrate(preset.videoBitrateBps)), ключ каждые \(preset.keyframeIntervalSeconds) c")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var customQualityControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Разрешение", selection: Binding(
                get: { "\(customWidth)x\(customHeight)" },
                set: { value in
                    let parts = value.split(separator: "x").compactMap { Int($0) }
                    if parts.count == 2 {
                        customWidth = parts[0]
                        customHeight = parts[1]
                    }
                }
            )) {
                Text("1280×720").tag("1280x720")
                Text("1920×1080").tag("1920x1080")
            }
            .pickerStyle(.segmented)

            Picker("Кадры в секунду", selection: $customFPS) {
                ForEach([24, 25, 30, 50, 60], id: \.self) { fps in
                    Text("\(fps)").tag(fps)
                }
            }
            .pickerStyle(.segmented)
            Text("FPS").font(.caption).foregroundColor(.secondary)

            HStack {
                Text("Битрейт видео").font(.subheadline)
                Spacer()
                Text("\(customBitrateKbps) кбит/с").font(.subheadline).foregroundColor(.secondary)
            }
            Slider(value: Binding(
                get: { Double(customBitrateKbps) },
                set: { customBitrateKbps = Int($0) }
            ), in: 800...8000, step: 100)
        }
    }

    private var audioSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Аудио").font(.headline)
            Picker("Источник аудио", selection: $audioSourceRaw) {
                ForEach(StreamSession.AudioSource.allCases, id: \.self) { source in
                    Text(source.rawValue).tag(source.rawValue)
                }
            }
            .pickerStyle(.segmented)
            .disabled(session.isLive)
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var chatVoiceSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Единый чат и озвучка").font(.headline)
            Toggle("Озвучка сообщений голосом", isOn: Binding(
                get: { chatCenter.settings.voiceEnabled },
                set: { chatCenter.setVoiceEnabled($0) }
            ))
            .font(.subheadline)
            Toggle("Демо-сообщения чата (проверка)", isOn: $chatCenter.settings.demoEnabled)
                .font(.subheadline)
            Text("Чат всех площадок (Twitch, YouTube, VK) соберётся в одну ленту на экране эфира. Новые сообщения при включённой озвучке произносятся голосом на iPhone.")
                .font(.footnote)
                .foregroundColor(.secondary)
            if chatCenter.settings.demoEnabled {
                Button {
                    chatCenter.injectDemoMessage()
                } label: {
                    Label("Отправить тестовое сообщение", systemImage: "bubble.left.and.bubble.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    private var goLiveButton: some View {
        Button {
            showStartConfirmation = true
        } label: {
            HStack {
                Circle().fill(.white).frame(width: 12, height: 12)
                Text(session.isLive ? "Эфир уже идёт" : (isPreparingBroadcast ? "Подготовка…" : "В эфир"))
                    .font(.headline)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.borderedProminent)
        .tint(.red)
        .disabled(session.isLive || isPreparingBroadcast || store.enabledDestinations.filter { store.hasStreamKey(for: $0) }.isEmpty)
    }

    // MARK: Логика старта

    private var errorAlertBinding: Binding<Bool> {
        Binding(
            get: { session.errorMessage != nil || localError != nil },
            set: { if !$0 { session.errorMessage = nil; localError = nil } }
        )
    }

    private var confirmMessage: String {
        let count = store.enabledDestinations.filter { store.hasStreamKey(for: $0) }.count
        let names = store.enabledDestinations.filter { store.hasStreamKey(for: $0) }.map(\.name).joined(separator: ", ")
        return "Трансляция начнётся на \(count) назнач.: \(names). Приложение нужно держать открытым."
    }

    private var selectedPreset: QualityPreset? {
        if presetID == "custom" {
            return try? QualityPreset.custom(
                width: customWidth, height: customHeight, fps: customFPS,
                videoBitrateBps: customBitrateKbps * 1000)
        }
        return QualityPreset.all.first { $0.id == presetID } ?? .balanced
    }

    private func startBroadcast() {
        guard !isPreparingBroadcast else { return }
        guard let preset = selectedPreset else {
            localError = "Проверьте ручные настройки качества."
            return
        }
        let enabled = store.enabledDestinations.filter { store.hasStreamKey(for: $0) }
        guard !enabled.isEmpty else {
            localError = "Нет включённых назначений с заданным stream key."
            return
        }
        let resolved: [(destination: StreamDestination, publishURL: URL)] = enabled.compactMap { destination in
            store.publishURL(for: destination).map { (destination, $0) }
        }
        guard resolved.count == enabled.count else {
            localError = "У одного из назначений некорректный RTMP URL."
            return
        }
        var djiWiFi: (ssid: String, password: String)? = nil
        if cameraSource == .dji {
            guard resolved.count == 1 else {
                localError = "Прямая трансляция с камеры DJI идёт только на одно назначение. Отключите лишние назначения или выберите камеру iPhone для мультистрима."
                return
            }
            guard !djiSession.wifiSSID.isEmpty else {
                localError = "Для камеры DJI укажите SSID Wi-Fi: камера сама выйдет в эту сеть и начнёт стрим."
                return
            }
            djiWiFi = (ssid: djiSession.wifiSSID, password: djiSession.wifiPassword)
        }
        let config = StreamSession.Config(
            cameraSource: cameraSource,
            audioSource: audioSource,
            preset: preset,
            destinations: resolved,
            djiWiFi: djiWiFi)

        // Twitch: если для назначения включён тумблер «Применять перед эфиром»,
        // сначала обновляем название/категорию/язык/теги канала через Helix API.
        let twitchToApply = resolved.map(\.destination).filter { destination in
            destination.platform == .twitch
                && destination.twitchBroadcastSettings.applyOnStreamStart
                && destination.twitchBroadcastSettings.hasApplicableValues
        }
        if !twitchToApply.isEmpty {
            isPreparingBroadcast = true
            Task { @MainActor in
                defer { isPreparingBroadcast = false }
                do {
                    for destination in twitchToApply {
                        try await PlatformService.applyTwitchBroadcastSettings(
                            destinationID: destination.id,
                            settings: destination.twitchBroadcastSettings)
                    }
                } catch {
                    localError = "Не удалось применить настройки трансляции Twitch: \(error.localizedDescription)\nЭфир не запущен. Войдите через Twitch в редакторе назначения или отключите «Применять перед эфиром»."
                    return
                }
                beginBroadcast(config: config, resolved: resolved)
            }
            return
        }

        beginBroadcast(config: config, resolved: resolved)
    }

    private func beginBroadcast(
        config: StreamSession.Config,
        resolved: [(destination: StreamDestination, publishURL: URL)]
    ) {
        session.start(config: config)
        if session.errorMessage == nil {
            // Единый чат всех площадок стартует вместе с эфиром.
            chatCenter.isStreaming = true
            chatCenter.start(destinations: resolved.map(\.destination))
            navigationPath.append(LiveRoute())
        }
    }
}
