import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NativeConferenceAutomationSettings: View {
    @ObservedObject var model: NativeMacModel
    @ObservedObject var preferences: NativeMacRecordingPreferences
    @State private var confirmingAutomaticRecording = false
    @State private var showingApplications = false
    @State private var showingDetails = false
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(VL.text("Автоматизация конференций")).font(.system(size: 16, weight: .semibold))
            Toggle(VL.text("Автоматически начинать запись"), isOn: Binding(get: { preferences.value.automaticStart }, set: { enabled in
                if enabled { confirmingAutomaticRecording = true } else { preferences.value.automaticStart = false }
            })).toggleStyle(.checkbox)
            Toggle(VL.text("Автоматически останавливать запись"), isOn: $preferences.value.automaticStop).toggleStyle(.checkbox)
            Toggle(VL.text("Спрашивать перед записью"), isOn: $preferences.value.askBeforeRecording).toggleStyle(.checkbox)
            Toggle(VL.text("Записывать только при наличии собеседников"), isOn: $preferences.value.onlyWithParticipants).toggleStyle(.checkbox)
            Divider().overlay(Ink.border)
            DisclosureGroup(VL.text("Приложения для обнаружения звонков"), isExpanded: $showingApplications) {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(applicationIDs, id: \.self) { id in
                        Toggle(applicationName(id), isOn: Binding(get: { preferences.value.enabledApplications.contains(id) }, set: { enabled in
                            if enabled { preferences.value.enabledApplications.append(id) }
                            else { preferences.value.enabledApplications.removeAll { $0 == id } }
                        })).toggleStyle(.checkbox)
                    }
                    Button(VL.text("Добавить приложение…"), action: chooseApplication).buttonStyle(QuietButton())
                }.padding(.top, 8)
            }.font(.system(size: 13))
            DisclosureGroup(VL.text("Как работает обнаружение звонков"), isExpanded: $showingDetails) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(VL.text("Vecta отслеживает одновременную активность микрофона и вывода звука выбранных приложений. Автоостановка срабатывает через 45 секунд тишины.")).font(.system(size: 11)).foregroundColor(Ink.secondary).lineSpacing(3)
                    Text(VL.text("Если число участников неизвестно, режим «только при наличии собеседников» всегда просит подтверждение.")).font(.system(size: 11)).foregroundColor(Ink.muted).lineSpacing(3)
                }.padding(.top, 6)
            }.font(.system(size: 12))
            if let monitor = model.conferenceMonitor { NativeConferenceSuggestion(monitor: monitor) }
        }.padding(20).background(Ink.surface).cornerRadius(9)
        .alert(VL.text("Разрешить автоматизацию записи?"), isPresented: $confirmingAutomaticRecording) {
            Button(VL.text("Включить автоматизацию")) {
                preferences.value.automaticStart = true
                model.conferenceMonitor?.requestNotifications()
            }
            Button(VL.text("Отмена"), role: .cancel) {}
        } message: {
            Text(VL.text("При включённых подтверждениях Vecta предложит запись уведомлением. Если выключить и подтверждение, и проверку собеседников, запись будет запускаться автоматически по признакам аудиоактивности. Такой режим может ошибаться. Убедитесь, что участники согласны на запись."))
        }
    }
    private var applicationIDs: [String] {
        Array(Set(NativeConferenceActivity.applications.map(\.id) + preferences.value.enabledApplications)).sorted { applicationName($0) < applicationName($1) }
    }
    private func applicationName(_ id: String) -> String {
        NativeConferenceActivity.applications.first(where: { $0.id == id })?.name ??
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)?.deletingPathExtension().lastPathComponent ?? id
    }
    private func chooseApplication() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier else { return }
            if !preferences.value.enabledApplications.contains(id) { preferences.value.enabledApplications.append(id) }
        }
    }
}

private struct NativeConferenceSuggestion: View {
    @ObservedObject var monitor: NativeConferenceMonitor
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let activity = monitor.suggestion {
                Text(VL.text("Возможная конференция: \(activity.application)")).font(.system(size: 14, weight: .medium))
                Text(VL.text("Собеседники уже присоединились? Нажмите «Начать запись», чтобы подтвердить и записывать звук."))
                    .font(.system(size: 12)).foregroundColor(Ink.secondary)
                HStack {
                    Button(VL.text("Начать запись")) { monitor.acceptSuggestion() }.buttonStyle(QuietButton(primary: true))
                    Button(VL.text("Не сейчас")) { monitor.dismissSuggestion() }.buttonStyle(QuietButton())
                }
            }
            if !monitor.message.isEmpty { Text(monitor.message).font(.system(size: 12)).foregroundColor(Ink.secondary) }
        }
    }
}

struct NativeConferenceProcessingSettings: View {
    @ObservedObject var model: NativeMacModel
    @ObservedObject var preferences: NativeMacRecordingPreferences
    private enum Mode: String, CaseIterable, Identifiable {
        case audioOnly, transcribeOnly, transcribeAndSummary
        var id: String { rawValue }
        var title: String {
            switch self {
            case .audioOnly: return VL.text("Только сохранить аудио")
            case .transcribeOnly: return VL.text("Расшифровка и спикеры")
            case .transcribeAndSummary: return VL.text("Расшифровка и саммари")
            }
        }
        var detail: String {
            switch self {
            case .audioOnly: return VL.text("Аудио сохраняется в библиотеку без автоматического запуска моделей.")
            case .transcribeOnly: return VL.text("Автоматическая расшифровка и разделение по спикерам без саммари.")
            case .transcribeAndSummary: return VL.text("Полная обработка: расшифровка, спикеры и саммари в выбранном формате.")
            }
        }
    }
    private var mode: Mode {
        if !preferences.value.automaticTranscription { return .audioOnly }
        return preferences.value.automaticSummary ? .transcribeAndSummary : .transcribeOnly
    }
    private func selectMode(_ value: Mode) {
        switch value {
        case .audioOnly:
            preferences.value.automaticTranscription = false
            preferences.value.automaticSummary = false
        case .transcribeOnly:
            preferences.value.automaticTranscription = true
            preferences.value.automaticSummary = false
        case .transcribeAndSummary:
            preferences.value.automaticTranscription = true
            preferences.value.automaticSummary = true
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text(VL.text("Обработка после конференции")).font(.system(size: 16, weight: .semibold))
                Spacer()
                Button(VL.text("Настроить модели")) { model.destination = .ai }.buttonStyle(QuietButton())
            }
            VStack(spacing: 8) {
                ForEach(Mode.allCases) { item in
                    let selected = mode == item
                    Button { selectMode(item) } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                .foregroundColor(selected ? Ink.text : Ink.muted)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title).font(.system(size: 13, weight: .medium)).foregroundColor(Ink.text)
                                Text(item.detail).font(.system(size: 11)).foregroundColor(Ink.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(12)
                        .background(selected ? Ink.elevated : Ink.canvas.opacity(0.45))
                        .cornerRadius(8)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
            if preferences.value.automaticTranscription {
                Divider().overlay(Ink.border)
                Toggle(VL.text("Автоматическая диаризация"), isOn: $preferences.value.automaticDiarization).toggleStyle(.checkbox)
                if preferences.value.automaticDiarization {
                    Toggle(VL.text("Распознавание знакомых голосов"), isOn: $preferences.value.recognizeKnownVoices).toggleStyle(.checkbox)
                }
                Toggle(VL.text("Отложенная обработка — только после завершения конференции"), isOn: $preferences.value.processAfterConference).toggleStyle(.checkbox)
                if preferences.value.automaticSummary {
                    Divider().overlay(Ink.border)
                    NativeAutomaticRecipePicker(model: model)
                    Toggle(VL.text("Автоматическое визуальное саммари"), isOn: $preferences.value.automaticVisualSummary).toggleStyle(.checkbox)
                }
            }
            if let job = model.analysisQueue?.jobs.first, job.conferenceBundleID != nil, job.requestID == nil {
                Button(VL.text("Обработать сохранённую конференцию сейчас")) {
                    do { try model.analysisQueue?.releaseConferenceWait(job.identity); model.conferenceQuietSince[job.identity] = nil; model.batchMessage = VL.text("Конференция готова к локальной обработке.") }
                    catch { model.batchMessage = error.localizedDescription }
                }.buttonStyle(QuietButton()).disabled(model.purgingRecording != nil)
            }
        }.padding(20).background(Ink.surface).cornerRadius(9)
        .onAppear { model.loadWorkspace() }
        .onChange(of: model.processingRoot ?? model.localAI?.root) { _ in model.loadWorkspace() }
    }
}
