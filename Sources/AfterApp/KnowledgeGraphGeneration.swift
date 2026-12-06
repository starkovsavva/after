import AfterCore
import AfterLocalization
import AfterPlatform
import AfterPlatformMacOS
import Foundation

extension AppStore {
    /// Cancel the graph task when recording starts so automation can retry its
    /// unfinished analysis later. Keep the lease until the subprocess exits.
    func cancelKnowledgeGraphGeneration() {
        knowledgeGraphAI.cancelGeneration()
        guard knowledgeGraphGenerationActive else { return }
        cancellationRequested = true
        runner.cancel()
    }

    func generateKnowledgeGraph(folderID: String?, instruction: String) async throws -> Data {
        try Task.checkCancellation()
        guard !busy, !isRecording, !startingRecording, !stoppingRecording, !isTerminating else {
            throw AppError.message(L("Дождитесь завершения текущей обработки или записи."))
        }
        let (profile, profileBytes) = try folderProfile(folderID: folderID)
        let configuration = profile.overrides.apply(to: settings)
        guard configuration.mode == "local", ["managed", "ollama", "lmstudio"].contains(configuration.localProvider) else {
            throw AppError.message(L("Выберите локальный ИИ для генерации связей графа."))
        }
        guard folderID == nil ? availableFeatures.knowledgeBase : profile.features?.knowledgeBase == true else {
            throw AppError.message(L("Включите базу знаний в настройках"))
        }
        let input = try JSONSerialization.data(withJSONObject: ["folderID": folderID as Any? ?? NSNull(),
                                                                "instruction": instruction], options: [.sortedKeys])
        let frozenSettings = WorkerEnvironment.json(try JSONEncoder().encode(configuration))
        let frozenProfile = WorkerEnvironment.json(profileBytes)

        beginJob(id: nil)
        knowledgeGraphGenerationActive = true
        defer { knowledgeGraphGenerationActive = false; endJob() }
        progressText = L("Предлагаю связи между материалами…")

        let lease = try await localRuntimeLease.acquire { [weak self] in
            guard let self else { return true }
            return await self.knowledgeGraphAdmissionCancelled
        }
        defer {
            if configuration.localProvider == "managed", knowledgeGraphAdmissionCancelled || Task.isCancelled {
                localService.stop()
            }
            Task { await localRuntimeLease.release(lease) }
        }
        try checkKnowledgeGraphAdmission()
        do {
            try await localService.ensure(root: root, settings: configuration,
                                          cancelled: { self.knowledgeGraphAdmissionCancelled })
            try checkKnowledgeGraphAdmission()
            let environment = ["POSLE_JOB_SETTINGS": frozenSettings, "POSLE_JOB_FOLDER_PROFILE": frozenProfile,
                               "POSLE_OLLAMA_URL": localService.baseURL]
            let result = try await runner.run(rustEngine, arguments: ["kb-graph-ai-generate", "--root", root.path],
                                              environment: environment, input: input) { _ in }
            try checkKnowledgeGraphAdmission()
            guard let preview = result?.knowledgeGraphPreviewJSON else {
                throw AppError.message(L("Модель не вернула проверяемый план. Изменения не применены."))
            }
            return Data(preview.utf8)
        } catch {
            if Task.isCancelled || knowledgeGraphAdmissionCancelled { throw CancellationError() }
            throw error
        }
    }

    private var knowledgeGraphAdmissionCancelled: Bool {
        cancellationRequested || isRecording || startingRecording || stoppingRecording || isTerminating
    }

    private func checkKnowledgeGraphAdmission() throws {
        try Task.checkCancellation()
        if knowledgeGraphAdmissionCancelled { throw CancellationError() }
    }
}
