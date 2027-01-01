import CloudKit
import CredentialRecovery
import SwiftUI

struct CredentialRecoverySettings: View {
    @State private var recoveryWords = ""
    @State private var newPhrase: RecoveryPhrase?
    @State private var session: RestoredCredentials?
    @State private var revealed: RevealedPassword?
    @State private var domain = ""
    @State private var login = ""
    @State private var activity: Task<Void, Never>?
    @State private var activityID: UUID?
    @State private var failure: String?
    @State private var confirmation: RotationConfirmation?

    private struct RevealedPassword {
        let account: PasswordAccount
        let password: WebsitePassword
    }

    private struct RotationConfirmation {
        let account: PasswordAccount
        let version: UInt64
        var discard = false
    }

    var body: some View {
        Form {
            if let session {
                unlockedSections(session)
                    .disabled(activity != nil)
            } else if let newPhrase {
                newBackupSection(newPhrase)
                    .disabled(activity != nil)
            } else {
                recoverSection
                    .disabled(activity != nil)
            }

            if activity != nil {
                Section { ProgressView("Contacting iCloud…") }
            }
            if let failure {
                Section { Text(verbatim: failure).foregroundStyle(.red) }
            }
        }
        .formStyle(.grouped)
        .onDisappear(perform: lock)
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in lock() }
        .confirmationDialog(
            confirmation?.discard == true ? "Discard Pending Password?" : "Confirm Password Change?",
            isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
            titleVisibility: .visible, presenting: confirmation
        ) { change in
            if change.discard {
                Button("Discard Pending Password", role: .destructive) { complete(change) }
            } else {
                Button("Confirm Password Change") { complete(change) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { change in
            if change.discard {
                Text("Discard only after checking that the website still accepts the current password.")
            } else {
                Text("Confirm only after signing in to the website with the pending password.")
            }
        }
    }

    private var recoverSection: some View {
        Section("Credential Recovery") {
            SecureField("Recovery Phrase", text: $recoveryWords)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
                .privacySensitive()
                .accessibilityIdentifier("credential-recovery-phrase")
            Button("Restore from iCloud") {
                let words = recoveryWords
                recoveryWords = ""
                run {
                    let restored = try await CredentialRecoveryIntegration.restore(words: words)
                    try Task.checkCancellation()
                    session = restored
                }
            }
            .disabled(recoveryWords.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .accessibilityIdentifier("credential-recovery-restore")
            Button("Create Recovery Backup") {
                recoveryWords = ""
                failure = nil
                do { newPhrase = try RecoveryPhrase.generate() }
                catch { failure = message(for: error) }
            }
            Text("Use the same iCloud account on both devices.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func newBackupSection(_ phrase: RecoveryPhrase) -> some View {
        Section("Save Your Recovery Phrase") {
            Text(verbatim: phrase.text)
                .font(.body.monospaced())
                .privacySensitive()
                .accessibilityIdentifier("credential-recovery-new-words")
            Text("Write these words down in order. You will need them to open this backup on another device.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button("I Saved the Words") {
                run {
                    let created = try await CredentialRecoveryIntegration.create(phrase: phrase)
                    try Task.checkCancellation()
                    newPhrase = nil
                    session = created
                }
            }
            Button("Cancel", role: .cancel) { newPhrase = nil }
        }
    }

    @ViewBuilder
    private func unlockedSections(_ session: RestoredCredentials) -> some View {
        Section("Credential Recovery") {
            LabeledContent("SQRL Identity") {
                Text(verbatim: session.sqrlFingerprint)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("credential-recovery-sqrl-fingerprint")
            }
            Button("Refresh Versions") { run { try await refresh(session.vault) } }
            Button("Lock Credentials") { lock() }
        }
        Section("Website Passwords") {
            if session.profiles.isEmpty {
                Text("No website passwords").foregroundStyle(.secondary)
            }
            ForEach(session.profiles, id: \.account) { profile in
                profileRow(profile, vault: session.vault)
            }
            TextField("Website Domain", text: $domain)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            TextField("Account Name (Optional)", text: $login)
                .autocorrectionDisabled()
                #if os(iOS)
                .textInputAutocapitalization(.never)
                #endif
            Button("Prepare Password") {
                let domain = domain.trimmingCharacters(in: .whitespacesAndNewlines)
                let login = login
                run {
                    let account = try PasswordAccount(domain: domain, login: login)
                    let password = try await session.vault.preparePasswordRotation(for: account)
                    try await refresh(session.vault)
                    revealed = RevealedPassword(account: account, password: password)
                    self.domain = ""
                    self.login = ""
                }
            }
            .disabled(domain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
    }

    private func profileRow(_ profile: PasswordProfile, vault: CredentialVault) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: profile.account.domain).font(.headline)
            if !profile.account.login.isEmpty {
                Text(verbatim: profile.account.login).foregroundStyle(.secondary)
            }
            if let current = profile.current {
                LabeledContent("Current Password Version") { Text(current.number, format: .number.grouping(.never)) }
                    .accessibilityIdentifier("credential-recovery-current-version")
                Button("Show Current Password") {
                    run {
                        let password = try await vault.currentPassword(for: profile.account)
                        try Task.checkCancellation()
                        revealed = RevealedPassword(account: profile.account, password: password)
                    }
                }
            } else {
                Text("No confirmed password").foregroundStyle(.secondary)
            }
            if let pending = profile.pending {
                LabeledContent("Pending Password Version") { Text(pending.number, format: .number.grouping(.never)) }
                Button("Show Pending Password") {
                    run {
                        let password = try await vault.pendingPassword(for: profile.account)
                        try Task.checkCancellation()
                        if let password {
                            revealed = RevealedPassword(account: profile.account, password: password)
                        } else {
                            try await refresh(vault)
                        }
                    }
                }
                Button("Confirm Password Change") {
                    confirmation = RotationConfirmation(account: profile.account, version: pending.number)
                }
                Button("Discard Pending Password") {
                    confirmation = RotationConfirmation(account: profile.account, version: pending.number, discard: true)
                }
            } else {
                Button("Prepare Next Version") {
                    run {
                        let password = try await vault.preparePasswordRotation(for: profile.account)
                        try await refresh(vault)
                        revealed = RevealedPassword(account: profile.account, password: password)
                    }
                }
            }
            if let revealed, revealed.account == profile.account {
                LabeledContent("Revealed Password Version") {
                    Text(revealed.password.version.number, format: .number.grouping(.never))
                }
                Text(verbatim: revealed.password.value)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                    .privacySensitive()
                Button("Hide Password") { self.revealed = nil }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }

    private func complete(_ change: RotationConfirmation) {
        guard let vault = session?.vault else { return }
        revealed = nil
        run {
            if change.discard {
                try await vault.discardPasswordRotation(for: change.account, version: change.version)
            } else {
                try await vault.confirmPasswordRotation(for: change.account, version: change.version)
            }
            try await refresh(vault)
        }
    }

    private func refresh(_ vault: CredentialVault) async throws {
        let profiles = try await vault.profiles()
        try Task.checkCancellation()
        session?.profiles = profiles.sorted {
            ($0.account.domain, $0.account.login) < ($1.account.domain, $1.account.login)
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard activity == nil else { return }
        failure = nil
        let id = UUID()
        activityID = id
        activity = Task {
            defer {
                if activityID == id {
                    activity = nil
                    activityID = nil
                }
            }
            do { try await work() }
            catch is CancellationError {}
            catch {
                if activityID == id { failure = message(for: error) }
            }
        }
    }

    private func lock() {
        activity?.cancel()
        activity = nil
        activityID = nil
        recoveryWords = ""
        newPhrase = nil
        session = nil
        revealed = nil
        domain = ""
        login = ""
        failure = nil
        confirmation = nil
    }

    private func message(for error: any Error) -> String {
        switch error as? CredentialRecoveryError {
        case .invalidRecoveryPhrase: return String(appLocalized: "Check the recovery words and their order.")
        case .backupNotFound: return String(appLocalized: "No backup was found for these words in this iCloud account.")
        case .backupAlreadyExists: return String(appLocalized: "This backup already exists. Restore it using the saved words.")
        case .backupAuthenticationFailed: return String(appLocalized: "The encrypted backup failed authentication.")
        case .invalidAccount: return String(appLocalized: "Enter a website domain without a path or scheme.")
        case .backupConflict, .rotationChanged, .rotationInProgress:
            return String(appLocalized: "This backup changed on another device. Refresh the versions and try again.")
        case .cloudAccountChanged: return String(appLocalized: "The iCloud account changed. Unlock the backup again.")
        default:
            if let cloudError = error as? CKError, cloudError.code == .notAuthenticated {
                return String(appLocalized: "Sign in to iCloud to use credential recovery.")
            }
            return error.localizedDescription
        }
    }
}
