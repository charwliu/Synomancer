import Foundation
import SwiftUI

struct ReaderGitHubNotesSettings: View {
    let library: ReaderLibrary
    let existing: ReaderGitHubBinding?
    let onChange: (ReaderGitHubBinding?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var repository = ""
    @State private var branch = "main"
    @State private var folder = "Notes"
    @State private var token = ""
    @State private var privateKey = ""
    @State private var hasPrivateKey = false
    @State private var automatic = false
    @State private var working = false
    @State private var issue: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Private GitHub Repository") {
                    TextField("Owner/Repository", text: $repository)
                        .autocorrectionDisabled()
                    TextField("Branch", text: $branch).autocorrectionDisabled()
                    TextField("Notes Folder", text: $folder).autocorrectionDisabled()
                    SecureField("GitHub Access Token", text: $token)
                    Text("Use a repository-scoped token with Contents read and write access. The branch must have an initial commit.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Automatically Sync in Notes", isOn: $automatic)
                }
                Section("Private Notes Key") {
                    SecureField("X25519 Private Key (PKCS #8)", text: $privateKey)
                    if !hasPrivateKey {
                        Button("Generate Private Key") { privateKey = ReaderGitHubNotesClient.newPrivateKey() }
                    }
                    if hasPrivateKey || !privateKey.isEmpty {
                        Button("Copy Key for Other Device") { copyKey() }
                    }
                    Text("Import the same private key on your Mac and iPad. It is stored in this device’s Keychain.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if let issue { Text(issue).foregroundStyle(.red) }
                if existing != nil {
                    Button("Disconnect GitHub", role: .destructive) {
                        Task { await disconnect() }
                    }
                }
            }
            .disabled(working)
            .navigationTitle("GitHub Notes")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") { Task { await connect() } }.disabled(working)
                }
            }
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 500, minHeight: 470)
        #endif
        .task {
            guard let existing else { return }
            repository = existing.name
            branch = existing.branch
            folder = existing.folder
            automatic = existing.automatic
            hasPrivateKey = (try? ChatSecrets.read(existing.privateKeyAccount).isEmpty) == false
        }
    }

    private func connect() async {
        working = true
        defer { working = false }
        do {
            var binding = try ReaderGitHubBinding(repository: repository, branch: branch, folder: folder, automatic: automatic)
            let entered = token.trimmingCharacters(in: .whitespacesAndNewlines)
            let credential = if entered.isEmpty, let existing { try ChatSecrets.read(existing.credentialAccount) } else { entered }
            let head = try await ReaderGitHubNotesClient(binding: binding, token: credential).head()
            binding.repositoryID = head.repositoryID
            let savedKey = try ChatSecrets.read(binding.privateKeyAccount)
            if let supplied = try ReaderGitHubNotesClient.privateKey(privateKey) {
                if let saved = try ReaderGitHubNotesClient.privateKey(savedKey),
                   saved.rawRepresentation != supplied.rawRepresentation {
                    throw ReaderGitHubError.privateKeyChanged
                }
                if savedKey.isEmpty { try ChatSecrets.save(privateKey, account: binding.privateKeyAccount) }
            }
            try ChatSecrets.save(credential, account: binding.credentialAccount)
            do {
                try await library.setGitHubNotesBinding(binding)
            } catch {
                try? ChatSecrets.save("", account: binding.credentialAccount)
                throw error
            }
            clearPreviousSecrets()
            onChange(binding)
            dismiss()
        } catch { issue = error.localizedDescription }
    }

    private func copyKey() {
        do {
            let key = if privateKey.isEmpty, let existing { try ChatSecrets.read(existing.privateKeyAccount) } else { privateKey }
            guard try ReaderGitHubNotesClient.privateKey(key) != nil else { throw ReaderGitHubError.privateKey }
            let transfer = key.replacingOccurrences(of: "-----BEGIN PRIVATE KEY-----", with: "")
                .replacingOccurrences(of: "-----END PRIVATE KEY-----", with: "")
                .filter { !$0.isWhitespace }
            Clipboard.shared.setString(transfer)
        } catch { issue = error.localizedDescription }
    }

    private func disconnect() async {
        working = true
        defer { working = false }
        do {
            try await library.setGitHubNotesBinding(nil)
            clearPreviousSecrets()
            onChange(nil)
            dismiss()
        } catch { issue = error.localizedDescription }
    }

    private func clearPreviousSecrets() {
        guard let existing else { return }
        try? ChatSecrets.save("", account: existing.credentialAccount)
    }
}
