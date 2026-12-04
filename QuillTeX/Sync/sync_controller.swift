import Foundation
import Combine

/// Coordinates the manual sync operation shared by the toolbar and context menus.
@MainActor
final class SyncController: ObservableObject {
    static let shared = SyncController()

    @Published private(set) var isSyncing = false
    @Published private(set) var statusMessage = "Not synced yet"
    @Published private(set) var lastError: String?
    @Published private(set) var lastSyncAt: Date?

    private let ledgerStore: SyncLedgerStore
    private var task: Task<Void, Never>?
    private var enabledSubscription: AnyCancellable?

    init() {
        ledgerStore = SyncLedgerStore(directory: DocumentCatalog.shared.directory)
        let ledger = ledgerStore.load()
        lastSyncAt = ledger.lastSyncAt
        if let date = ledger.lastSyncAt {
            statusMessage = "Last sync \(date.formatted(date: .abbreviated, time: .shortened))"
        }
        enabledSubscription = SyncSettings.shared.$isEnabled.removeDuplicates().sink { [weak self] enabled in
            if !enabled { self?.task?.cancel() }
        }
    }

    func syncNow(scope: SyncScope, onNotConfigured: () -> Void) {
        let settings = SyncSettings.shared
        guard settings.isEnabled, !isSyncing else { return }
        settings.loadPasswordIfNeeded()

        guard let baseURL = settings.baseURL,
              let configuration = settings.makeConfiguration(),
              settings.isConfigured else {
            onNotConfigured()
            return
        }

        isSyncing = true
        lastError = nil
        statusMessage = "Preparing…"

        let client = WebDAVClient(baseURL: baseURL,
                                  username: settings.trimmedAccount,
                                  password: settings.password)
        let catalog = DocumentCatalog.shared
        catalog.refreshMetadata()
        let engine = SyncEngine(catalog: catalog,
                                ledgerStore: ledgerStore,
                                transport: client,
                                configuration: configuration,
                                outputDirectory: BuildSettings.shared.outputDirectory)

        task = Task { [weak self] in
            defer {
                self?.isSyncing = false
                self?.task = nil
            }
            do {
                let summary = try await engine.run(scope: scope) { [weak self] message in
                    self?.statusMessage = message
                }
                guard let self else { return }
                self.lastError = nil
                self.lastSyncAt = Date()
                self.statusMessage = summary.message
                if !Task.isCancelled { QuillToast.shared.show(summary.message) }
            } catch {
                guard let self else { return }
                if Task.isCancelled {
                    self.statusMessage = "Sync cancelled"
                    return
                }
                self.lastError = error.localizedDescription
                self.statusMessage = "Sync failed"
                QuillDialogCenter.shared.showAlert("Sync Failed", error.localizedDescription)
            }
        }
    }
}

extension ProjectStore {
    func sync(_ scope: SyncScope = .library) {
        SyncController.shared.syncNow(scope: scope) {
            SettingsNavigation.shared.section = .sync
            openSettingsTab()
        }
    }
}
