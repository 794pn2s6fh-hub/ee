import Foundation
import Combine

@MainActor
final class AppExportCoordinator: ObservableObject {
    private struct Job {
        let app: InstalledApp
        let pairingPath: String
    }

    @Published private(set) var progressByAppID: [String: Int] = [:]
    @Published private(set) var resultByAppID: [String: URL] = [:]
    @Published private(set) var errorByAppID: [String: String] = [:]

    private var queue: [Job] = []
    private var queuedAppIDs = Set<String>()
    private var isProcessingQueue = false

    func progress(for appID: String) -> Int? {
        progressByAppID[appID]
    }

    func completedURL(for appID: String) -> URL? {
        resultByAppID[appID]
    }

    func error(for appID: String) -> String? {
        errorByAppID[appID]
    }

    func enqueue(app: InstalledApp, pairingPath: String) {
        let appID = app.id
        guard app.canExportAppBundle,
              !queuedAppIDs.contains(appID),
              resultByAppID[appID] == nil else { return }

        queuedAppIDs.insert(appID)
        progressByAppID[appID] = 0
        errorByAppID[appID] = nil
        queue.append(Job(app: app, pairingPath: pairingPath))

        guard !isProcessingQueue else { return }
        isProcessingQueue = true
        Task { @MainActor [weak self] in
            await self?.processQueue()
        }
    }

    func consumeResult(for appID: String) {
        resultByAppID.removeValue(forKey: appID)
        progressByAppID.removeValue(forKey: appID)
    }

    func consumeError(for appID: String) {
        errorByAppID.removeValue(forKey: appID)
        progressByAppID.removeValue(forKey: appID)
    }

    private func processQueue() async {
        while !queue.isEmpty {
            let job = queue.removeFirst()
            let appID = job.app.id

            do {
                let url = try await AirliftAppExporter.export(
                    app: job.app,
                    pairingPath: job.pairingPath,
                    progress: { [weak self] value in
                        Task { @MainActor in
                            guard let self, self.queuedAppIDs.contains(appID) else { return }
                            let current = self.progressByAppID[appID] ?? 0
                            self.progressByAppID[appID] = max(current, min(100, max(0, value)))
                        }
                    }
                )
                progressByAppID[appID] = 100
                resultByAppID[appID] = url
            } catch {
                errorByAppID[appID] = error.localizedDescription
                progressByAppID.removeValue(forKey: appID)
            }

            queuedAppIDs.remove(appID)
        }
        isProcessingQueue = false
    }
}
