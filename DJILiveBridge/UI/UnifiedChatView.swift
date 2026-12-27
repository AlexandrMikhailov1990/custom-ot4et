import SwiftUI

/// Панель единого чата всех площадок (F-14): одна лента Twitch + YouTube + VK + custom,
/// фильтр по площадкам, отправка во все чаты и голосовая озвучка (вкл/выкл).
struct UnifiedChatPanel: View {
    @EnvironmentObject private var center: UnifiedChatCenter

    @State private var filterRaw = "all"
    @State private var draft = ""
    @State private var followTail = true

    private var filter: ChatPlatform? {
        ChatPlatform(rawValue: filterRaw)
    }

    private var filteredMessages: [ChatMessage] {
        guard let filter else { return center.messages }
        return center.messages.filter { $0.platform == filter }
    }

    private var voiceBinding: Binding<Bool> {
        Binding(
            get: { center.settings.voiceEnabled },
            set: { center.setVoiceEnabled($0) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            providerChips
            controlsRow
            if let filter {
                filterNotice
            }
            messageList
            composer
            if let report = center.lastSendReport {
                Text(report)
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding()
        .background(Color(.secondarySystemBackground))
        .cornerRadius(12)
    }

    // MARK: Шапка и переключатели

    private var header: some View {
        HStack(spacing: 10) {
            Text("Единый чат").font(.headline)
            Text("\(center.messages.count)")
                .font(.caption.bold())
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.18))
                .cornerRadius(6)
            Spacer()
            Toggle("Оверлей", isOn: $center.settings.showOverlay)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
            Toggle("Озвучка", isOn: voiceBinding)
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.caption)
                .tint(.green)
        }
    }

    private var providerChips: some View {
        let states = center.providerStates.keys.sorted {
            (center.providerPlatforms[$0]?.displayName ?? "") < (center.providerPlatforms[$1]?.displayName ?? "")
        }
        return Group {
            if states.isEmpty {
                Text("Чаты площадок появятся после старта эфира. Настройте канал/токены в назначениях.")
                    .font(.caption)
                    .foregroundColor(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(states, id: \.self) { destinationID in
                            let state = center.providerStates[destinationID] ?? .idle
                            let platform = center.providerPlatforms[destinationID] ?? .custom
                            HStack(spacing: 5) {
                                Circle().fill(color(named: state.dotColorName)).frame(width: 8, height: 8)
                                Text(platform.displayName).font(.caption.bold())
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(Color(platform.badgeColorHex).opacity(0.14))
                            .cornerRadius(8)
                            .help(state.humanText)
                        }
                    }
                }
            }
        }
    }

    private var controlsRow: some View {
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Button {
                    center.setVoiceEnabled(!center.settings.voiceEnabled)
                } label: {
                    Label(center.settings.voiceEnabled ? "Озвучка включена" : "Озвучка выключена",
                          systemImage: center.settings.voiceEnabled ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        .font(.subheadline.bold())
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(center.settings.voiceEnabled ? .green : .gray)

                if center.announcer.queuedCount > 0 || center.announcer.isSpeaking {
                    Button {
                        center.announcer.skipQueue()
                    } label: {
                        Label("Пропустить", systemImage: "forward.end.fill")
                    }
                    .buttonStyle(.bordered)
                }
            }

            Picker("Площадка", selection: $filterRaw) {
                Text("Все").tag("all")
                ForEach(ChatPlatform.allCases.filter { $0 != .demo }) { platform in
                    Text(platform.displayName).tag(platform.rawValue)
                }
            }
            .pickerStyle(.segmented)

            if center.announcer.isSpeaking || center.announcer.queuedCount > 0 {
                Text(center.announcer.queuedCount > 0
                     ? "В очереди озвучки: \(center.announcer.queuedCount) сообщ."
                     : "Озвучивается сообщение…")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
    }

    private var filterNotice: some View {
        Text("Показаны только сообщения: \(filter?.displayName ?? "")")
            .font(.caption2)
            .foregroundColor(.secondary)
    }

    // MARK: Лента

    private var messageList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    if filteredMessages.isEmpty {
                        Text(center.messages.isEmpty
                             ? "Сообщений пока нет — чат подключится к эфиру на выбранных площадках."
                             : "Нет сообщений этой площадки.")
                            .font(.footnote)
                            .foregroundColor(.secondary)
                            .padding(.vertical, 12)
                    }
                    ForEach(filteredMessages) { message in
                        ChatMessageRow(message: message)
                            .id(message.id)
                    }
                }
                .padding(.vertical, 4)
            }
            .frame(height: 240)
            .onChange(of: filteredMessages.last?.id) { _ in
                if followTail, let last = filteredMessages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            .onTapGesture {
                followTail.toggle()
            }
        }
    }

    // MARK: Отправка во все чаты

    private var composer: some View {
        HStack(spacing: 8) {
            TextField("Сообщение во все чаты…", text: $draft, axis: .vertical)
                .lineLimit(1...3)
                .onSubmit { submit() }
            Button {
                submit()
            } label: {
                Image(systemName: "paperplane.fill")
            }
            .disabled(draft.trimmingCharacters(in: .whitespaces).isEmpty)
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
    }

    private func submit() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        Task { await center.sendToAll(text: text) }
    }

    private func color(named name: String) -> Color {
        switch name {
        case "green": return .green
        case "yellow": return .yellow
        case "red": return .red
        case "orange": return .orange
        default: return .gray
        }
    }
}

/// Строка сообщения единого чата: бейдж площадки, автор, время, текст.
struct ChatMessageRow: View {
    let message: ChatMessage

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Text(message.platform.displayName)
                .font(.caption2.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color(message.platform.badgeColorHex))
                .cornerRadius(5)
                .frame(minWidth: 52)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(message.author)
                        .font(.subheadline.bold())
                        .foregroundColor(authorColor)
                        .lineLimit(1)
                    if message.kind == .donation {
                        Label("донат", systemImage: "heart.fill")
                            .font(.caption2.bold())
                            .foregroundColor(.pink)
                    }
                    Spacer()
                    Text(timeText)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Text(message.text)
                    .font(.subheadline)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var authorColor: Color {
        if let hex = message.authorColorHex, !hex.isEmpty {
            return Color(hex)
        }
        return Color(message.platform.badgeColorHex)
    }

    private var timeText: String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: message.receivedAt)
    }
}

/// Оверлей последних сообщений поверх превью на экране эфира.
struct ChatOverlayView: View {
    @EnvironmentObject private var center: UnifiedChatCenter

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Spacer()
            if center.settings.showOverlay {
                ForEach(Array(center.messages.suffix(4))) { message in
                    HStack(alignment: .top, spacing: 6) {
                        Text(message.platform.displayName)
                            .font(.caption2.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color(message.platform.badgeColorHex))
                            .cornerRadius(4)
                        Text("\(message.author): \(message.text)")
                            .font(.caption)
                            .foregroundColor(.white)
                            .lineLimit(2)
                            .shadow(color: .black.opacity(0.8), radius: 2, y: 1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.45))
                    .cornerRadius(8)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
    }
}

extension Color {
    /// Цвет из #RRGGBB (бейджи площадок, ник Twitch).
    init(_ hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        let r = Double((value >> 16) & 0xFF) / 255
        let g = Double((value >> 8) & 0xFF) / 255
        let b = Double(value & 0xFF) / 255
        self.init(red: r, green: g, blue: b)
    }
}
