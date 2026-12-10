import SwiftUI

struct ScrobblingSettingsView: View {
    @Environment(ScrobblingCoordinator.self) private var coordinator

    var body: some View {
        Form {
            if self.coordinator.services.isEmpty {
                Section {
                    ContentUnavailableView("No Scrobbling Services", systemImage: "music.note.list", description: Text(String(localized: "No scrobbling services are available to configure.")))
                }
            }
            ForEach(self.coordinator.services, id: \.serviceName) { ScrobbleServiceRow(service: $0) }
        }
        .formStyle(.grouped)
        .frame(minWidth: 400, minHeight: 300)
        .localizedNavigationTitle("Scrobbling")
    }
}

struct ScrobbleServiceRow: View {
    let service: any ScrobbleServiceProtocol
    @State private var settings = SettingsManager.shared
    @State private var isAuthenticating = false
    @State private var token = ""

    private var tokenService: (any TokenScrobbleServiceProtocol)? {
        self.service as? any TokenScrobbleServiceProtocol
    }

    var body: some View {
        Section(self.service.serviceName) {
            Toggle(isOn: Binding(get: { self.settings.isServiceEnabled(self.service.serviceName) }, set: { self.settings.setServiceEnabled(self.service.serviceName, $0) })) {
                let format = String(localized: String.LocalizationValue("Enable %@ Scrobbling"), bundle: AppLocalization.bundle)
                Text(String(format: format, locale: self.settings.contentLanguage.locale, self.service.serviceName as CVarArg))
            }
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(String(localized: "Account")).font(.headline)
                    Text(self.statusText).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                self.connectionButton
            }
            .padding(.vertical, 4)
            if let tokenService, !self.service.authState.isConnected {
                self.tokenEntry(for: tokenService)
            }
        }
    }

    private func tokenEntry(for tokenService: any TokenScrobbleServiceProtocol) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SecureField(String(localized: "User Token"), text: self.$token)
                .textContentType(.password)
                .onSubmit { Task { await self.connect(tokenService) } }
            HStack {
                Text(String(localized: "Paste the user token shown in your account settings."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                if let url = tokenService.tokenPageURL {
                    Link(String(localized: "Open Account Settings"), destination: url).font(.caption)
                }
            }
        }
    }

    private var statusText: String {
        switch self.service.authState {
        case .disconnected: String(localized: "Not connected")
        case .authenticating where self.tokenService != nil: String(localized: "Checking token…")
        case .authenticating: String(localized: "Waiting for authorization…")
        case let .connected(username): String(localized: "Connected as \(username)")
        case let .error(message): String(localized: "Error: \(message)")
        }
    }

    @ViewBuilder
    private var connectionButton: some View {
        switch self.service.authState {
        case .disconnected, .error:
            if let tokenService {
                Button(String(localized: "Connect")) { Task { await self.connect(tokenService) } }
                    .disabled(self.isAuthenticating || self.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button(String(localized: "Connect")) { Task { await self.authenticate() } }.disabled(self.isAuthenticating)
            }
        case .authenticating:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Button(String(localized: "Cancel")) { Task { await self.service.disconnect() } }
            }
        case .connected:
            Button(String(localized: "Disconnect")) { Task { await self.service.disconnect() } }
        }
    }

    private func connect(_ tokenService: any TokenScrobbleServiceProtocol) async {
        guard !self.isAuthenticating, !self.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        self.isAuthenticating = true
        defer { self.isAuthenticating = false }
        do {
            try await tokenService.connect(token: self.token)
            self.token = ""
        } catch {
            DiagnosticsLogger.scrobbling.error("Token connection failed for \(self.service.serviceName): \(error.localizedDescription)")
        }
    }

    private func authenticate() async {
        self.isAuthenticating = true
        defer { self.isAuthenticating = false }
        do {
            try await self.service.authenticate()
        } catch {
            DiagnosticsLogger.scrobbling.error("Auth failed for \(self.service.serviceName): \(error.localizedDescription)")
        }
    }
}
