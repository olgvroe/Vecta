import AppKit
import SwiftUI

private enum SettingsTab: String, CaseIterable, Identifiable {
    case general, sync, processing, speakers, agents
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: return VL.text("Основные")
        case .sync: return VL.text("Синхронизация")
        case .processing: return VL.text("Обработка")
        case .speakers: return VL.text("Собеседники")
        case .agents: return VL.text("ИИ-агенты")
        }
    }
    var icon: String {
        switch self {
        case .general: return "slider.horizontal.3"
        case .sync: return "arrow.triangle.2.circlepath"
        case .processing: return "waveform"
        case .speakers: return "person.2"
        case .agents: return "sparkles"
        }
    }
}

private enum PostSyncMode: String, CaseIterable, Identifiable {
    case downloadOnly, transcribeOnly, transcribeAndSummary
    var id: String { rawValue }
    var title: String {
        switch self {
        case .downloadOnly: return VL.text("Только скачать на Mac")
        case .transcribeOnly: return VL.text("Расшифровка и спикеры")
        case .transcribeAndSummary: return VL.text("Расшифровка и саммари")
        }
    }
    var detail: String {
        switch self {
        case .downloadOnly: return VL.text("Записи просто сохраняются в библиотеку без автоматической обработки.")
        case .transcribeOnly: return VL.text("Автоматическая расшифровка речи и разделение по спикерам без генерации саммари.")
        case .transcribeAndSummary: return VL.text("Полная обработка: расшифровка, спикеры и саммари в выбранном формате.")
        }
    }
}

struct SettingsTabBar<Tab: Hashable & Identifiable>: View {
    let tabs: [Tab]
    @Binding var selection: Tab
    let title: (Tab) -> String
    let icon: (Tab) -> String
    var body: some View {
        HStack(spacing: 4) {
            ForEach(tabs) { tab in
                let active = selection == tab
                Button { selection = tab } label: {
                    HStack(spacing: 6) {
                        Image(systemName: icon(tab)).font(.system(size: 12))
                        Text(title(tab)).font(.system(size: 12, weight: active ? .semibold : .medium)).lineLimit(1)
                    }
                    .padding(.horizontal, 12).padding(.vertical, 8)
                    .background(active ? Ink.selection : .clear)
                    .foregroundColor(active ? Ink.text : Ink.secondary)
                    .cornerRadius(7)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }
        .padding(4)
        .background(Ink.surface)
        .cornerRadius(9)
    }
}

struct NativeGeneralSettings: View {
    @ObservedObject var model: NativeMacModel
    @AppStorage("vecta.appearance") private var appearance = "dark"
    @AppStorage("vecta.skipDeleteToTrashConfirmation") private var skipDeleteConfirmation = false
    @State private var tab: SettingsTab = .general
    @State private var continuousWarning = false
    @State private var showAgentPrompt = false
    @State private var showDeveloperAPI = false
    private var syncSelection: Binding<NativeSyncInterval> {
        Binding<NativeSyncInterval>(get: { model.autoSyncInterval }, set: { value in
            if value == .continuous && model.autoSyncInterval != .continuous { continuousWarning = true }
            else { model.setAutoSyncInterval(value) }
        })
    }
    private var postSyncMode: PostSyncMode {
        if model.automaticSummary { return .transcribeAndSummary }
        if model.automaticTranscription { return .transcribeOnly }
        return .downloadOnly
    }
    private func selectPostSyncMode(_ mode: PostSyncMode) {
        switch mode {
        case .downloadOnly:
            model.setAutomaticSummary(false)
            model.setAutomaticTranscription(false)
        case .transcribeOnly:
            model.setAutomaticSummary(false)
            model.setAutomaticTranscription(true)
        case .transcribeAndSummary:
            model.setAutomaticTranscription(true)
            model.setAutomaticSummary(true)
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 16) {
                ScreenTitle(title: VL.text("Настройки"), subtitle: VL.text("Всё разложено по разделам."))
                SettingsTabBar(tabs: SettingsTab.allCases, selection: $tab, title: \.title, icon: \.icon)
            }.padding(.horizontal, 32).padding(.top, 28).padding(.bottom, 16)
            Divider().overlay(Ink.border)
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch tab {
                    case .general: generalTab
                    case .sync: syncTab
                    case .processing: processingTab
                    case .speakers: NativeVoiceSettings(model: model)
                    case .agents: agentsTab
                    }
                }.frame(maxWidth: 760, alignment: .leading).padding(.horizontal, 32).padding(.vertical, 24).frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .onAppear { model.loadWorkspace() }
        .onChange(of: model.processingRoot ?? model.localAI?.root) { _ in model.loadWorkspace() }
        .alert(VL.text("Постоянное подключение к Plaud"), isPresented: $continuousWarning) {
            Button(VL.text("Включить постоянно")) { model.setAutoSyncInterval(.continuous) }
            Button(VL.text("Отмена"), role: .cancel) {}
        } message: { Text(VL.text("Vecta будет поддерживать Bluetooth-соединение с Plaud. Это может привести к более быстрому разряду устройства.")) }
    }

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text(VL.text("Внешний вид и язык")).font(.system(size: 16, weight: .semibold))
                NativeLanguagePicker(model: model)
                Divider().overlay(Ink.border)
                HStack {
                    Text(VL.text("Оформление")).foregroundColor(Ink.secondary)
                    Spacer()
                    Picker(VL.text("Тема"), selection: $appearance) {
                        ForEach(VectaAppearance.allCases) { Text($0.title).tag($0.rawValue) }
                    }.labelsHidden().frame(width: 200)
                }
            }.padding(20).background(Ink.surface).cornerRadius(9)

            NativeApplicationBehaviorSettings(settings: model.applicationSettings)

            VStack(alignment: .leading, spacing: 14) {
                Text(VL.text("Библиотека")).font(.system(size: 16, weight: .semibold))
                HStack {
                    Text(VL.text("Папка обработки")).foregroundColor(Ink.secondary)
                    Spacer()
                    Text(VectaLegacyPaths.presentationFolder(model.library?.exporter.folderName))
                }
                HStack(spacing: 10) {
                    if let host = model.localAI { Button(VL.text("Показать в Finder")) { NSWorkspace.shared.open(host.root) }.buttonStyle(QuietButton()) }
                    Button(VL.text("Открыть существующую библиотеку…"), action: model.selectExistingLibrary).buttonStyle(QuietButton()).disabled(model.busy || model.analysisBusy)
                }
                Divider().overlay(Ink.border)
                Toggle(VL.text("Спрашивать подтверждение перед удалением в корзину"), isOn: Binding(get: { !skipDeleteConfirmation }, set: { skipDeleteConfirmation = !$0 }))
                    .toggleStyle(.checkbox)
            }.padding(20).background(Ink.surface).cornerRadius(9)

            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Vecta " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.0") + " (build " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "100") + ")")
                        .font(.system(size: 13, weight: .medium))
                    Text(VL.text("Записи на диктофоне не удаляются автоматически. Всё хранится на этом Mac.")).font(.system(size: 11)).foregroundColor(Ink.muted)
                }
                Spacer()
                if let resources = Bundle.main.resourceURL, FileManager.default.fileExists(atPath: resources.appendingPathComponent("LocalAI/Licenses").path) {
                    Button(VL.text("Лицензии компонентов ИИ")) { NSWorkspace.shared.open(resources.appendingPathComponent("LocalAI/Licenses")) }.buttonStyle(QuietButton())
                }
            }.padding(18).background(Ink.surface).cornerRadius(9)
        }
    }

    private var syncTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                Text(VL.text("Автоматическая синхронизация")).font(.system(size: 16, weight: .semibold))
                HStack {
                    Text(VL.text("Интервал")).foregroundColor(Ink.secondary)
                    Spacer()
                    Picker(VL.text("Интервал автосинхронизации"), selection: syncSelection) {
                        ForEach(NativeSyncInterval.allCases) { interval in Text(interval.title).tag(interval) }
                    }.labelsHidden().frame(width: 200)
                }
                if model.autoSyncInterval == .off {
                    Text(VL.text("Автоподключение отключено. Синхронизацию можно запустить вручную.")).font(.system(size: 12)).foregroundColor(Ink.secondary)
                } else if model.savedDevice == nil {
                    Text(VL.text("Сначала выберите свой Plaud на экране устройства.")).font(.system(size: 12)).foregroundColor(Ink.secondary)
                } else if model.autoSyncInterval == .continuous {
                    Label(VL.text("Соединение поддерживается постоянно (проверка каждые 30 с). Может быстрее разряжать Plaud."), systemImage: "battery.25").font(.system(size: 12)).foregroundColor(Ink.secondary)
                } else if let next = model.nextAutoSync {
                    Text(VL.text("Следующая попытка: ") + next.vectaFormatted(date: .abbreviated, time: .shortened)).font(.system(size: 12)).foregroundColor(Ink.secondary)
                }
                Divider().overlay(Ink.border)
                Toggle(VL.text("Автоматический Fast transfer для больших файлов"), isOn: Binding(get: { model.automaticFastTransfer }, set: model.setAutomaticFastTransfer))
                    .toggleStyle(.checkbox)
                Text(VL.text("Записи больше 1,5 МБ автоматически передаются по Wi‑Fi точкой доступа PLAUD, после чего Mac возвращается в вашу сеть.")).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(3)
            }.padding(20).background(Ink.surface).cornerRadius(9)

            VStack(alignment: .leading, spacing: 14) {
                Text(VL.text("После синхронизации")).font(.system(size: 16, weight: .semibold))
                VStack(spacing: 8) {
                    ForEach(PostSyncMode.allCases) { mode in
                        let selected = postSyncMode == mode
                        Button { selectPostSyncMode(mode) } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                                    .foregroundColor(selected ? Ink.text : Ink.muted)
                                    .padding(.top, 2)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(mode.title).font(.system(size: 13, weight: .medium)).foregroundColor(Ink.text)
                                    Text(mode.detail).font(.system(size: 11)).foregroundColor(Ink.secondary).fixedSize(horizontal: false, vertical: true)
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
                if postSyncMode == .transcribeAndSummary {
                    Divider().overlay(Ink.border)
                    NativeAutomaticFormats(model: model)
                }
            }.padding(20).background(Ink.surface).cornerRadius(9)
        }
    }

    private var processingTab: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(VL.text("Движок и память")).font(.system(size: 16, weight: .semibold))
                    Spacer()
                    Button(VL.text("Настроить модели")) { model.destination = .ai }.buttonStyle(QuietButton())
                }
                if let host = model.localAI {
                    HStack {
                        Text(VL.text("Распознавание речи")).foregroundColor(Ink.secondary)
                        Spacer()
                        Picker(VL.text("Модель распознавания речи"), selection: Binding(
                            get: { host.speechEngine == .whisper ? .parakeet : host.speechEngine },
                            set: host.selectSpeechEngine
                        )) {
                            ForEach(AISpeechEngineID.selectableCases) { engine in Text(engine.title).tag(engine) }
                        }.labelsHidden().frame(width: 300)
                    }
                    Divider().overlay(Ink.border)
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "checkmark.circle.fill").foregroundColor(Ink.success).padding(.top, 2)
                        Text(host.speechEngine == .gigaam
                             ? VL.text("GigaAM v3 загружается за ~1 с, работает в пределах ~1,2 ГБ RAM и сразу освобождает память после завершения (0 МБ в простое).")
                             : VL.text("Parakeet TDT v3 загружается за ~1 с, работает в пределах ~2 ГБ RAM и сразу освобождает память после завершения (0 МБ в простое)."))
                            .font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(3)
                    }
                }
            }.padding(20).background(Ink.surface).cornerRadius(9)

            VStack(alignment: .leading, spacing: 14) {
                Text(VL.text("Фоновая индексация и поиск")).font(.system(size: 16, weight: .semibold))
                Toggle(VL.text("Индексация и AI-поиск по библиотеке"), isOn: Binding(get: { model.libraryIndexingEnabled }, set: model.setLibraryIndexingEnabled))
                    .toggleStyle(.checkbox)
                Text(VL.text("Строит локальный смысловой индекс расшифровок для AI-поиска во «Всех записях». Можно выключить, чтобы убрать фоновую нагрузку — локальный API агентов работает и без него.")).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(3)
            }.padding(20).background(Ink.surface).cornerRadius(9)

            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(VL.text("Форматы саммари")).font(.system(size: 14, weight: .medium))
                    Text(VL.text("Шаблоны, промпты и структура отчётов.")).font(.system(size: 12)).foregroundColor(Ink.secondary)
                }
                Spacer()
                Button(VL.text("Форматы саммари")) { model.destination = .formats }.buttonStyle(QuietButton())
            }.padding(20).background(Ink.surface).cornerRadius(9)
        }
    }

    private var agentsTab: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Text(VL.text("Подключение ИИ-агентов")).font(.system(size: 16, weight: .semibold))
                    Spacer()
                    HStack(spacing: 6) {
                        Circle().fill(model.localAPIEnabled ? Ink.success : Ink.muted).frame(width: 7, height: 7)
                        Text(model.localAPIEnabled ? (model.localAPIStatus.isEmpty ? "http://127.0.0.1:\(model.localAPIPort)" : model.localAPIStatus) : VL.text("Выключен"))
                            .font(.system(size: 11, design: .monospaced)).foregroundColor(Ink.secondary)
                    }
                }
                Toggle(VL.text("Включить локальный API (127.0.0.1)"), isOn: Binding(get: { model.localAPIEnabled }, set: model.setLocalAPIEnabled))
                    .toggleStyle(.checkbox)
                Text(VL.text("Скопируйте промпт и отправьте его вашему агенту (Codex, Antigravity, Claude Code, OpenCode) — он сам подключит API Vecta, установит скилл и проверит доступ к расшифровкам со спикерами.")).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(3)
                if model.localAPIEnabled {
                    HStack(spacing: 10) {
                        Button(action: model.copyLocalAPIAgentPrompt) {
                            Label(VL.text("Скопировать промпт для подключения агента"), systemImage: "sparkles")
                        }.buttonStyle(QuietButton(primary: true))
                        if model.bundledAgentSkillURL != nil {
                            Button(VL.text("Файлы скилла"), action: model.revealBundledAgentSkill).buttonStyle(QuietButton())
                        }
                    }
                    DisclosureGroup(VL.text("Посмотреть текст промпта"), isExpanded: $showAgentPrompt) {
                        Text(model.localAPIAgentPrompt)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(Ink.secondary)
                            .textSelection(.enabled)
                            .padding(12)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Ink.canvas)
                            .cornerRadius(7)
                    }.font(.system(size: 12))
                    Divider().overlay(Ink.border)
                    DisclosureGroup(VL.text("Токен, curl и путь конфигурации"), isExpanded: $showDeveloperAPI) {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack(spacing: 10) {
                                Button(VL.text("Скопировать curl"), action: model.copyLocalAPICurlExample).buttonStyle(QuietButton())
                                Button(VL.text("Скопировать токен"), action: model.copyLocalAPIToken).buttonStyle(QuietButton())
                                Button(VL.text("Обновить токен"), action: model.regenerateLocalAPIToken).buttonStyle(QuietButton())
                            }
                            Text(VL.text("Конфигурация для агентов сохраняется в ~/Library/Application Support/Vecta/api.json (права 600). Доступ только с этого Mac (127.0.0.1), сам токен в промпт не вставляется.")).font(.system(size: 11)).foregroundColor(Ink.muted).lineSpacing(3)
                        }.padding(.top, 8)
                    }.font(.system(size: 12))
                }
            }.padding(20).background(Ink.surface).cornerRadius(9)
        }
    }
}

struct NativeSpeakerControls:View {
    @ObservedObject var model:NativeMacModel
    @State private var editing:NativeSpeakerSelection?
    @State private var pendingMerge:(source:String,target:String)?
    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            ForEach(model.resolvedConversation.identities.values.sorted{$0.id<$1.id}) {identity in
                VStack(alignment:.leading,spacing:8) {
                    HStack {
                        NativeSpeakerIdentityActions(model:model,speakerID:identity.id,allowsConfirmation:true,editingSpeaker:$editing)
                        Spacer()
                        Menu {ForEach(model.resolvedConversation.identities.values.filter{$0.id != identity.id}.sorted{$0.id<$1.id}) {target in Button(VL.text("Объединить с ")+target.displayName) {
                            if model.speakerMergeNeedsConfirmation(identity.id,into:target.id) {pendingMerge=(identity.id,target.id)}
                            else {model.mergeSpeaker(identity.id,into:target.id)}
                        }}} label:{Image(systemName:"ellipsis")}.help(VL.text("Исправить разделение собеседников"))
                    }
                    Text(identity.isVoiceConfirmed ? VL.text("Подтверждено вами"):identity.origin=="voiceSuggestion" ? VL.text("По сходству голоса · подтвердите, кто говорит"):identity.origin=="userUnknown" ? VL.text("Вы указали: неизвестный"):identity.origin=="manual" ? VL.text("Имя в этой записи"):VL.text("Имя не указано")).font(.system(size:11)).foregroundColor(Ink.secondary)
                    HStack {
                        if identity.origin=="voiceSuggestion" {Text(VL.text("«Да» подтверждает голос и сохраняет доступный образец. «Нет» открывает выбор другого или нового человека.")).font(.system(size:11)).foregroundColor(Ink.secondary).fixedSize(horizontal:false,vertical:true)}
                        Spacer()
                        Button(VL.text("Выбрать собеседника")) {editing=NativeSpeakerSelection(id:identity.id)}.buttonStyle(QuietButton())
                    }
                }.padding(.vertical,4)
            }
        }.padding(16).background(Ink.surface).cornerRadius(9)
        .sheet(item:$editing) {person in NativeSpeakerSheet(model:model,speakerID:person.id,rejectedProfileID:person.rejectedProfileID)}
        .alert(VL.text("Объединить разных собеседников?"),isPresented:Binding(get:{pendingMerge != nil},set:{if !$0 {pendingMerge=nil}})) {
            if let merge=pendingMerge {
                Button(VL.text("Объединить с ")+model.resolvedConversation.name(merge.target)) {
                    model.mergeSpeaker(merge.source,into:merge.target,allowProfileChange:true);pendingMerge=nil
                }
            }
            Button(VL.text("Отмена"),role:.cancel) {pendingMerge=nil}
        } message:{
            Text(VL.text("Для этих частей записи выбраны или предложены разные люди. Реплики и образцы объединённых частей будут привязаны к выбранному человеку. Остальные записи и профили не объединяются."))
        }
    }
}

struct NativeVoiceSettings:View {
    @ObservedObject var model:NativeMacModel
    @State private var search=""
    @State private var editing:AIVoiceProfile?
    var body:some View {
        VStack(alignment:.leading,spacing:16) {
            Text(VL.text("Собеседники")).font(.system(size:18,weight:.semibold))
            Toggle(VL.text("Предлагать сохранённых собеседников"),isOn:Binding(get:{model.voiceLibrary.recognitionEnabled},set:{enabled in model.updateVoices{$0.recognitionEnabled=enabled}})).toggleStyle(.checkbox)
            Text(VL.text("Подтверждение сохранённого собеседника добавляет образец записи в его профиль. При сравнении учитываются несколько образцов; имя подтверждаете вы. Всё остаётся на этом Mac.")).font(.system(size:12)).foregroundColor(Ink.secondary)
            if model.voiceLibrary.activeProfiles.isEmpty {
                Text(VL.text("Откройте расшифровку, выберите «Новый человек» и включите «Сохранить голос для будущих записей».")).font(.system(size:12)).foregroundColor(Ink.secondary)
                Button(VL.text("Выбрать запись")) {model.select(nil);model.destination = .library}.buttonStyle(QuietButton())
            } else {
                TextField(VL.text("Найти собеседника"),text:$search).textFieldStyle(.roundedBorder)
                ForEach(model.voiceLibrary.activeProfiles.filter {search.isEmpty || $0.name.localizedCaseInsensitiveContains(search)}.sorted{$0.name.localizedStandardCompare($1.name) == .orderedAscending}) {profile in
                    Button {editing=profile} label: {
                        HStack(spacing:12) {
                            Image(systemName:"person.crop.circle").font(.system(size:22)).foregroundColor(Ink.secondary)
                            VStack(alignment:.leading,spacing:3) {Text(profile.name).foregroundColor(Ink.text);Text(VL.text("Образцов голоса: \(profile.samples.count)")).font(.system(size:11)).foregroundColor(Ink.secondary)}
                            Spacer();Image(systemName:"chevron.right").foregroundColor(Ink.muted)
                        }.padding(.vertical,6).contentShape(Rectangle())
                    }.buttonStyle(.plain).accessibilityLabel(VL.text("Открыть собеседника ")+profile.name)
                }
                if model.voiceLibrary.activeProfiles.allSatisfy({!search.isEmpty && !$0.name.localizedCaseInsensitiveContains(search)}) {Text(VL.text("Никого не найдено")).foregroundColor(Ink.secondary)}
            }
        }.padding(20).background(Ink.surface).cornerRadius(9)
        .onAppear {if let host=model.localAI,let voices=try? AIConversationStore(root:host.root).voices(){model.voiceLibrary=voices}}
        .sheet(item:$editing) {profile in NativeVoiceProfileSheet(model:model,profileID:profile.id)}
    }
}

struct NativeSummaryModelPicker: View {
    @ObservedObject var host: LocalAIHost
    var body: some View {
        Picker(VL.text("Модель ИИ"), selection: Binding(get: { host.summaryModel }, set: host.selectSummaryModel)) {
            ForEach([AISummaryModelID.qwen4b,.qwen9b],id:\.self) { model in Text(model.selectionTitle).tag(model).disabled(!model.compatible()) }
        }.labelsHidden()
    }
}

struct NativeAISettings: View {
    @ObservedObject var host: LocalAIHost
    @State private var removing: String?
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                ScreenTitle(title: VL.text("Локальный ИИ"), subtitle: VL.text("Записи и результаты остаются на вашем Mac."))
                engineCard
                HStack { Text(VL.text("Модель для всех задач")).foregroundColor(Ink.secondary); Spacer(); NativeSummaryModelPicker(host: host).frame(width: 210) }
                Text(VL.text("Выбранная модель используется для саммари, инфографики и AI-ассистента. Выбор модели не запускает скачивание. Распознавание записей — до 6 часов; требуется Apple Silicon и macOS 15+."))
                    .font(.system(size: 12)).foregroundColor(Ink.muted).lineSpacing(4)
                Text(VL.text("Установленные модели")).font(.system(size: 18, weight: .semibold))
                VStack(spacing: 1) { ForEach(host.registry.models.filter { ["qwen4b", "qwen9b"].contains($0.id) }) { model in modelRow(model) } }
                if !host.supported { Text(VL.text("Локальный ИИ недоступен в этой версии macOS.")).foregroundColor(Color(hex: 0xE9B949)) }
                if let message = host.message { Text(message).font(.system(size: 12)).foregroundColor(Ink.secondary) }
                Button(VL.text("Установить все модели")) { host.installAll() }.buttonStyle(QuietButton(primary:true)).disabled(!host.supported || host.removingSpeech)
                Text(VL.text("Можно скачивать несколько моделей одновременно. Установка не меняет выбранную модель для обработки.")).font(.system(size:12)).foregroundColor(Ink.secondary)
                Button(VL.text("Проверить модели")) { Task { await host.refreshModels() } }.buttonStyle(QuietButton()).disabled(host.activeRequest != nil || host.installingSpeech)
            }.frame(maxWidth: 760, alignment: .leading).padding(32).frame(maxWidth: .infinity, alignment: .topLeading)
        }.confirmationDialog(VL.text("Удалить модель с этого Mac?"), isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } })) {
            Button(VL.text("Удалить модель"), role: .destructive) { if let removing { if removing == "speech" {host.removeSpeech()} else {host.remove(removing)} }; removing = nil }
            Button(VL.text("Отмена"), role: .cancel) { removing = nil }
        } message: { Text(VL.text("Записи, транскрипты и саммари сохранятся. Для новой обработки модель потребуется установить снова.")) }
    }
    /// Recognition engine choice. Diarization, summaries and exports are shared.
    private var engineCard:some View {
        let activeEngine: AISpeechEngineID = host.speechEngine == .whisper ? .parakeet : host.speechEngine
        let missing = activeEngine.modelIDs().filter { host.statuses[$0]?.state != .installed }
        let busy = missing.contains(where: host.isModelBusy)
        let activeModelID = activeEngine == .gigaam ? "gigaam" : "parakeet"
        let installLabel = activeEngine == .gigaam
            ? VL.text("Установить GigaAM v3 и SpeakerKit")
            : VL.text("Установить Parakeet TDT v3 и SpeakerKit")
        return VStack(alignment:.leading,spacing:14) {
            HStack(alignment:.center,spacing:12) {
                Image(systemName:"waveform").font(.system(size:22)).frame(width:38,height:38).background(Ink.elevated).cornerRadius(8)
                VStack(alignment:.leading,spacing:5) {
                    Text(VL.text("Распознавание речи и спикеры")).font(.system(size:18,weight:.semibold))
                    Text(VL.text("Выберите модель для новых записей")).font(.system(size:12)).foregroundColor(Ink.secondary)
                }
                Spacer()
                Picker(VL.text("Модель распознавания речи"),selection:Binding(get:{activeEngine},set:host.selectSpeechEngine)) {
                    ForEach(AISpeechEngineID.selectableCases) {engine in Text(engine.title).tag(engine)}
                }.labelsHidden().frame(width:310)
            }
            Text(activeEngine.description).font(.system(size:12)).foregroundColor(Ink.secondary).lineSpacing(3)
            Text(VL.text("Разделение реплик по голосам (SpeakerKit), саммари, инфографика, ассистент и экспорт работают одинаково с обеими моделями. Выбор применяется к новым обработкам, уже готовые расшифровки не меняются.")).font(.system(size:12)).foregroundColor(Ink.muted).lineSpacing(3)
            VStack(spacing: 8) {
                if let asrModel = host.registry.models.first(where: { $0.id == activeModelID }) { modelRow(asrModel) }
                if let speakerModel = host.registry.models.first(where: { $0.id == "speaker" }) { modelRow(speakerModel) }
            }
            if !missing.isEmpty && !busy {
                Button(installLabel) { host.installRecognition() }.buttonStyle(QuietButton(primary:true)).disabled(!host.supported || host.removingSpeech)
                Text(VL.text("Модель речи и SpeakerKit скачиваются параллельно одной кнопкой. В простое обе модели занимают 0 МБ RAM.")).font(.system(size:12)).foregroundColor(Ink.secondary)
            }
        }.padding(20).background(Ink.surface).cornerRadius(9)
    }
    private func modelRow(_ model: LocalModelDefinition) -> some View {
        let status = host.statuses[model.id]
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 14) {
                Image(systemName: ["whisper", "speaker", "tokenizer", "gigaam", "parakeet"].contains(model.id) ? "waveform" : "sparkles").font(.system(size: 19)).frame(width: 38, height: 38).background(Ink.elevated).cornerRadius(8)
                VStack(alignment: .leading, spacing: 6) {
                    Text(AISummaryModelID(rawValue:model.id)?.title ?? VL.string(model.title)).font(.system(size: 15, weight: .medium))
                    if let llm=AISummaryModelID(rawValue:model.id) {
                        Text(llm == .qwen9b ? VL.text("От 16 ГБ памяти"):VL.text("От 8 ГБ памяти")).font(.system(size:12)).foregroundColor(Ink.secondary)
                        Text(llm.description).font(.system(size:12)).foregroundColor(Ink.secondary)
                        Label(VL.text("Саммари · Инфографика · Ассистент"),systemImage:llm == .qwen9b ? "rectangle.3.group":"bubble.left.and.text.bubble.right").font(.system(size:11,weight:.medium))
                        DisclosureGroup(VL.text("Технические сведения")) {Text(VL.string(model.title)+" · "+llm.memoryRequirement).font(.system(size:11)).foregroundColor(Ink.secondary)}.font(.system(size:11))
                    }
                    Text(VL.string(model.variant) + " · " + VL.bytes(model.size)).font(.system(size: 11)).foregroundColor(Ink.muted)
                }
                Spacer()
                if status?.state == .installed {
                    Label(VL.text("Установлена"), systemImage: "checkmark.circle.fill").font(.system(size: 11)).foregroundColor(Ink.success)
                    Button(VL.text("Удалить…")) { removing = model.id }.buttonStyle(QuietButton()).disabled(host.activeRequest != nil)
                } else if [.preparing, .downloading].contains(status?.state) {
                    Button(VL.text("Пауза")) { host.cancelDownload(model.id) }.buttonStyle(QuietButton())
                } else if [.verifying, .deleting].contains(status?.state) {
                    ProgressView().controlSize(.small); Text(status?.state == .deleting ? VL.text("Удаляем…") : VL.text("Проверяем…")).font(.system(size: 11)).foregroundColor(Ink.secondary)
                } else {
                    Button(status?.state == .damaged ? VL.text("Восстановить") : VL.text("Установить / продолжить")) { host.install(model.id) }.buttonStyle(QuietButton(primary: true)).disabled(!host.supported)
                }
            }
            if status?.state == .downloading {
                ProgressView(value: status?.fraction ?? 0)
                Text("\(Int((status?.fraction ?? 0) * 100))% · " + VL.bytes(status?.received ?? 0) + " · " + VL.bytes(Int64(host.downloadSpeeds[model.id] ?? 0)) + "/s").font(.system(size: 11)).foregroundColor(Ink.secondary)
            }
            if status?.state != .installed && status?.state != .deleting {
                Button(VL.text("Удалить незавершённую загрузку…")) { removing = model.id }.buttonStyle(QuietButton()).disabled(host.activeRequest != nil)
            }
            if let error = status?.error { Text(error).font(.system(size: 12)).foregroundColor(Ink.error) }
        }.padding(18).background(Ink.surface).cornerRadius(9)
    }
}


struct NativeApplicationBehaviorSettings: View {
    @ObservedObject var settings: NativeApplicationSettings
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(VL.text("Запуск и фоновая работа")).font(.system(size: 18, weight: .semibold))
            Toggle(VL.text("Запускать при входе в macOS"), isOn: Binding(get: { settings.launchAtLoginEnabled }, set: settings.setLaunchAtLoginEnabled))
                .toggleStyle(.checkbox)
            Text(VL.text("Vecta будет запускаться автоматически после входа в вашу учётную запись на Mac.")).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(4)
            if let message = settings.loginStatusMessage {
                Text(message).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(4)
                Button(VL.text("Открыть объекты входа macOS"), action: settings.openLoginSettings).buttonStyle(QuietButton())
            }
            Toggle(VL.text("Работать в фоновом режиме"), isOn: Binding(get: { settings.backgroundOperationEnabled }, set: settings.setBackgroundOperationEnabled))
                .toggleStyle(.checkbox)
            Text(VL.text("При закрытии окна Vecta продолжает синхронизацию и обработку записей. Открыть окно снова можно из Dock или строки меню. Чтобы завершить работу, выберите «Завершить Vecta» или нажмите ⌘Q. Если выключить эту настройку, закрытие окна завершит приложение.")).font(.system(size: 12)).foregroundColor(Ink.secondary).lineSpacing(4)
        }.padding(20).background(Ink.surface).cornerRadius(9)
    }
}
