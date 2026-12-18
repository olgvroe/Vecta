import Foundation

extension NativeAnalysisQueue.RecipeSnapshot {
    static func selected(recipeID: String, formats: [VectaSummaryInterpretation], templates: [AISummaryTemplate]) throws -> Self {
        let recipes = NativeSummarySelection.recipes(formats: formats, templates: templates)
        guard let recipe = NativeSummarySelection.selected(recipeID, legacyFormat: nil, in: recipes) else {
            throw AIProcessingError.invalidRequest
        }
        let snapshot = Self(format: recipe.format, summaryTemplate: recipe.template)
        try snapshot.validate()
        return snapshot
    }
}

extension NativeAnalysisQueue.Job {
    func resolvedRecipeSnapshot(fallbackSettings: AIAutomaticSettings, formats: [VectaSummaryInterpretation],
                                templates: [AISummaryTemplate]) throws -> NativeAnalysisQueue.RecipeSnapshot {
        if let recipeSnapshot {
            try recipeSnapshot.validate()
            return recipeSnapshot
        }
        return try .selected(recipeID: (settings ?? fallbackSettings).summaryRecipeID, formats: formats, templates: templates)
    }
}

@MainActor extension NativeMacModel {
    var batchCompletionMessage: String {
        batchFailures == 0 ? VL.text("Расшифровки и саммари готовы. Ранее созданные результаты сохранены.")
            : VL.text("Обработка завершена. Не удалось обработать записей: \(batchFailures). Повторите обработку нужной записи на её экране.")
    }

    func enqueueAllUnprocessed(includeSummary: Bool) {
        guard purgingRecording == nil, !batchScanning, let library, let host = localAI, let queue = analysisQueue else { return }
        guard host.supported else {
            batchMessage = VL.text("Локальная обработка доступна с macOS 15.")
            return
        }
        let localItems = orderedItems(oldestFirst: false).filter { $0.audioURL != nil }
        guard !localItems.isEmpty else {
            batchMessage = VL.text("Нет скачанных на Mac записей для обработки.")
            return
        }
        let scope = NativeLibraryOperationScope(library: library, host: host, generation: libraryGeneration)
        batchScanning = true
        batchMessage = VL.text("Проверяем записи для очереди…")
        Task {
            defer { if ownsLibraryOperation(scope, checkCancellation: false) { batchScanning = false } }
            var targets: [NativeRecordingIdentity] = []
            for item in localItems {
                guard ownsLibraryOperation(scope) else { return }
                let history = (try? await library.localHistory(for: item.identity)) ?? []
                let legacy = try? await library.legacyHistory(for: item.identity)
                let decision = NativeAnalysisPolicy.decision(
                    history: history,
                    legacyTranscript: item.local?.transcript,
                    legacySummary: (legacy?.results ?? []).contains { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                )
                switch decision {
                case .full:
                    targets.append(item.identity)
                case .summaryOnly:
                    if includeSummary { targets.append(item.identity) }
                case .complete, .waiting:
                    break
                }
            }
            guard ownsLibraryOperation(scope) else { return }
            guard !targets.isEmpty else {
                batchMessage = includeSummary
                    ? VL.text("У всех скачанных записей уже есть расшифровка и саммари.")
                    : VL.text("Все скачанные записи уже расшифрованы.")
                return
            }
            do {
                if queue.jobs.isEmpty { batchFailures = 0 }
                let settings = automaticPostSyncSettings(includeSummary: includeSummary)
                let recipe = try automaticRecipeSnapshot(settings: settings)
                try queue.append(targets, settings: settings, recipeSnapshot: recipe)
                batchCount = queue.jobs.count
                batchMessage = includeSummary
                    ? VL.text("В очереди на расшифровку и саммари: \(targets.count)")
                    : VL.text("В очереди на расшифровку: \(targets.count)")
                await pumpAnalysisQueue()
            } catch {
                batchMessage = VL.text("Не удалось сохранить очередь обработки: ") + error.localizedDescription
            }
        }
    }
    func pumpAnalysisQueue(historyReader: ((NativeRecordingIdentity) async throws -> [AIProcessingResult])? = nil) async {
        guard !Task.isCancelled, purgingRecording == nil, localAI?.queuePaused != true, !batchChecking, let queue = analysisQueue, let job = queue.jobs.first,
              let library, let host = localAI else { return }
        let scope = NativeLibraryOperationScope(library: library, host: host, generation: libraryGeneration)
        func ownsQueue(checkCancellation: Bool = true) -> Bool {
            ownsLibraryOperation(scope, checkCancellation: checkCancellation) && analysisQueue === queue
        }
        if let bundle = job.conferenceBundleID, job.requestID == nil {
            guard let activities = NativeConferenceActivity.snapshot(allowed: [bundle]) else {
                batchMessage = VL.text("Запись сохранена. Не удалось проверить завершение конференции; отложенная обработка ожидает.")
                return
            }
            if activities.contains(where: \.audioActive) {
                conferenceQuietSince[job.identity] = nil
                batchMessage = VL.text("Запись сохранена. Обработка начнётся после завершения конференции.")
                return
            }
            if conferenceQuietSince[job.identity] == nil { conferenceQuietSince[job.identity] = Date() }
            guard Date().timeIntervalSince(conferenceQuietSince[job.identity]!) >= 45 else { return }
        }
        batchChecking = true
        defer { if ownsQueue(checkCancellation: false) { batchChecking = false; batchCount = queue.jobs.count } }
        do {
            if let requestID = job.requestID {
                guard let result = try LocalAIFileStore(root: host.root).result(requestID) else {
                    batchFailures += 1
                    batchMessage = VL.text("Не найден сохранённый запрос обработки. Повторите синхронизацию.")
                    try queue.remove(job.identity,failed:true); return
                }
                if result.stage.isActive {
                    batchActiveRequest = requestID
                    batchProgress = result.recognitionProgress
                    batchTitle = library.items.first(where: { $0.identity == job.identity })?.title
                    if result.stage == .queued, let waitNote = host.message, !waitNote.isEmpty {
                        batchMessage = waitNote
                    } else {
                        batchMessage = result.stage.title + VL.text(" · осталось записей: \(queue.jobs.count)")
                    }
                    return
                }
                batchActiveRequest = nil; batchProgress = nil; batchTitle = nil
                conferenceQuietSince[job.identity] = nil
                if result.stage == .completed, let title = result.recordingTopicTitle {
                    _ = library.recordingStore.saveGeneratedTitle(sessionID: job.identity.sessionID, serialNumber: job.identity.serialNumber, title: title)
                    library.reloadLibrary()
                }
                try queue.remove(job.identity,failed:result.stage != .completed || result.visualError != nil)
                if result.stage != .completed || result.visualError != nil { batchFailures += 1 }
                batchMessage = result.stage == .completed ? (queue.jobs.isEmpty ? batchCompletionMessage : VL.text("В очереди обработки: \(queue.jobs.count)"))
                    : VL.text("Обработка записи остановлена: ") + (result.error ?? result.stage.title)
                if result.stage == .completed, !result.request.wantsSummary, queue.jobs.isEmpty {
                    batchMessage = job.conferenceBundleID != nil
                        ? VL.text("Расшифровка готова. Автоматическое саммари для этой конференции отключено.")
                        : VL.text("Расшифровка и разделение по спикерам готовы.")
                }
                if selected == job.identity { await reloadAnalysis() }
                return
            }
            guard !Task.isCancelled, !requestingAnalysis, pendingAnalysis == nil, host.activeRequest == nil,host.libraryWaitingCount==0 else { return }
            guard let item = library.items.first(where: { $0.identity == job.identity }), item.audioURL != nil else {
                try queue.remove(job.identity); return
            }
            let history: [AIProcessingResult]
            if let historyReader { history = try await historyReader(job.identity) }
            else { history = try await library.localHistory(for: job.identity) }
            guard ownsQueue() else { return }
            let legacy = try await library.legacyHistory(for: job.identity)
            guard ownsQueue() else { return }
            let settings=job.settings ?? host.automaticSettings
            guard settings.model.isProductionModel else {
                batchMessage=AIProcessingError.retiredModel.localizedDescription
                return // Preserve queued settings until an explicit new MLX request.
            }
            let summaryNeeded = settings.conference?.summary ?? true
            let diarizationNeeded = settings.conference?.diarization ?? true
            let decision = NativeAnalysisPolicy.decision(history: history, legacyTranscript: item.local?.transcript,
                legacySummary: legacy.results.contains { !$0.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
            let source: UUID?
            switch decision {
            case .complete:
                try queue.remove(job.identity)
                if queue.jobs.isEmpty { batchMessage = batchCompletionMessage }
                return
            case .waiting:
                if let active = history.first(where: { $0.stage.isActive }) { try queue.attach(active.request.id, to: job.identity) }
                return
            case .summaryOnly(let id):
                if !summaryNeeded {
                    try queue.remove(job.identity)
                    if queue.jobs.isEmpty { batchMessage = VL.text("Расшифровка и разделение по спикерам готовы.") }
                    return
                }
                source = id
            case .full: source = nil
            }
            let needed = (summaryNeeded ? [settings.model.rawValue] : []) +
                (source == nil ? host.speechEngine.modelIDs(diarization: diarizationNeeded) : [])
            guard host.supported, needed.allSatisfy({ host.statuses[$0]?.state == .installed }) else {
                batchMessage = summaryNeeded
                    ? VL.text("Очередь сохранена. Для обработки установите выбранную модель распознавания, SpeakerKit и выбранную модель Qwen в разделе «Локальный ИИ».")
                    : VL.text("Очередь сохранена. Для расшифровки установите выбранную модель распознавания и SpeakerKit в разделе «Локальный ИИ».")
                return
            }
            guard ownsQueue() else { return }
            // Only legacy jobs may consult the current catalog. A captured
            // no-template choice must not pick up a later edit or replacement.
            let recipe = try job.resolvedRecipeSnapshot(fallbackSettings: settings, formats: formats, templates: workspace.templates)
            let requestID = try await library.requestLocalAI(for: job.identity, format: recipe.format, transcriptRequestID: source,summaryTemplate:recipe.summaryTemplate,automaticSettings:settings)
            guard ownsQueue() else { library.cancelLocalAI(requestID); return }
            try queue.attach(requestID, to: job.identity)
            batchActiveRequest = requestID
            batchMessage = VL.text("Локальная обработка · осталось записей: \(queue.jobs.count)")
            if selected == job.identity { if analysisID == nil { analysisID = requestID }; await reloadAnalysis() }
        } catch AIProcessingError.busy {
            // Another user request owns the bounded mailbox. Keep this job.
        } catch {
            guard ownsQueue() else { return }
            batchFailures += 1
            batchActiveRequest = nil; batchProgress = nil; batchTitle = nil
            batchMessage = VL.text("Не удалось обработать запись: ") + error.localizedDescription
            try? queue.remove(job.identity,failed:true) // no automatic failure/retry loop
        }
    }
}
