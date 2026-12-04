import SwiftUI

struct SyncSettingsView: View {
    @ObservedObject private var settings = SyncSettings.shared
    @State private var connectionTest: Task<Void, Never>?
    @State private var testMessage: String?
    @State private var testIsError = false

    var body: some View {
        SettingsPage(
            title: "Sync",
            subtitle: "Upload PDFs and library details to Nutstore. One-way only."
        ) {
            SettingsCard(title: "Nutstore WebDAV") {
                SettingsRow(title: "Enable Sync") {
                    Toggle("Enable Sync", isOn: $settings.isEnabled)
                        .labelsHidden().toggleStyle(.switch).tint(.blue)
                }

                VStack(alignment: .leading, spacing: 12) {
                    field("Account", text: $settings.account, prompt: "name@example.com")
                    VStack(alignment: .leading, spacing: 6) {
                        Text("App password").font(.system(size: 12)).foregroundStyle(.secondary)
                        SecureField("Nutstore app password", text: $settings.password)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { settings.flushPassword() }
                    }
                    if let error = settings.credentialError {
                        Text(error).font(.system(size: 11)).foregroundStyle(.red)
                    }
                }
                .padding(.vertical, 8)
                .disabled(!settings.isEnabled)

                HStack(spacing: 10) {
                    Button(connectionTest == nil ? "Test Connection" : "Testing…") { testConnection() }
                        .buttonStyle(SettingsActionStyle())
                        .disabled(!settings.isEnabled || connectionTest != nil || !settings.isConfigured)
                    if let testMessage {
                        Text(testMessage)
                            .font(.system(size: 11))
                            .foregroundStyle(testIsError ? .red : .secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 10)
            }
        }
        .onAppear {
            if settings.isEnabled { settings.loadPasswordIfNeeded() }
        }
        .onChange(of: settings.isEnabled) { _, enabled in
            if enabled {
                settings.loadPasswordIfNeeded()
            } else {
                cancelConnectionTest()
            }
        }
        .onDisappear {
            cancelConnectionTest()
            settings.flushPassword()
        }
    }

    private func field(_ title: String, text: Binding<String>, prompt: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 12)).foregroundStyle(.secondary)
            TextField(prompt, text: text)
                .textFieldStyle(.roundedBorder)
        }
    }

    private func testConnection() {
        guard settings.isEnabled, connectionTest == nil else { return }
        settings.loadPasswordIfNeeded()
        guard let baseURL = settings.baseURL else {
            testMessage = "Enter a valid https:// WebDAV URL."
            testIsError = true
            return
        }
        guard !settings.trimmedAccount.isEmpty, !settings.password.isEmpty else {
            testMessage = "Enter the account and app password first."
            testIsError = true
            return
        }

        testMessage = nil
        testIsError = false
        let client = WebDAVClient(baseURL: baseURL,
                                  username: settings.trimmedAccount,
                                  password: settings.password)
        connectionTest = Task { @MainActor in
            do {
                try await client.testConnection()
                guard !Task.isCancelled else { return }
                testMessage = "Connected"
                testIsError = false
            } catch {
                guard !Task.isCancelled else { return }
                testMessage = error.localizedDescription
                testIsError = true
            }
            connectionTest = nil
        }
    }

    private func cancelConnectionTest() {
        connectionTest?.cancel()
        connectionTest = nil
        testMessage = nil
    }
}
