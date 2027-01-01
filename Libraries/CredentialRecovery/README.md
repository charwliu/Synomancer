# CredentialRecovery

A Swift library for macOS 14 and iOS 17 that restores a SQRL identity and
deterministic website passwords from one English BIP-39 recovery phrase. The
host chooses the backup store. The provided CloudKit store uses the user's
private database. It needs no additional app-specific recovery secret.

## Create and restore

In Synomancer on macOS and iPad, open **Settings → Credentials**. On the
first device, choose **Create Recovery Backup**, save the 24 words offline,
then confirm that you saved them. On the new device, enter those words and
choose **Restore from iCloud**. The view shows the recovered SQRL identity
fingerprint and the last confirmed password version for each website account.

Use the same CloudKit container, environment, and iCloud account on each
device. Synomancer uses the private database in `iCloud.com.synomancer.notebook`.
Deploy the `CredentialRecoveryBackupV1` record type and its `sealedBackup`
Bytes field when deploying the production CloudKit schema.

```swift
import CloudKit
import CredentialRecovery

let store = try await CloudKitRecoveryBackupStore(container: .default())

// On the first device, show the randomly generated words for offline safekeeping.
let phrase = try RecoveryPhrase.generate()
let vault = try await CredentialVault.create(phrase: phrase, in: store)

// On the new device, retrieve and decrypt the existing backup by entering the words.
let restored = try await CredentialVault.restore(
    phrase: RecoveryPhrase(enteredWords), from: store
)
let profiles = restored.profiles
let sqrlKeys = try await restored.vault.unlockSQRL()
```

Keep the recovery phrase outside the synced vault. Create derives the initial
SQRL Identity Unlock Key from the phrase. SQRL's normal rekeying generates a
new random identity. `rekeySQRL()` uploads the new S4 identity and its
retired-key history before it becomes available for login. A restore uses the
latest S4 identity in the backup. It fails if the encrypted backup is missing
or cannot be authenticated.

## Register or rotate a website password

```swift
let account = try PasswordAccount(domain: "example.com", login: "my-account")
let pending = try await vault.preparePasswordRotation(for: account)
// Change the password on the website to pending.value, then verify a fresh login.
try await vault.confirmPasswordRotation(for: account, version: pending.version.number)
let confirmed = try await vault.currentPassword(for: account)
```

The password generator uses its own versioned derivation format. Each password
depends on the hostname, account name, version number, and saved password
rules. Hostnames are case-insensitive, subdomains are separate, and login
names preserve case. Defaults are 24 characters with lowercase, uppercase,
digits, and symbols. Custom rules support a site-specific length and alphabet.

The vault backs up pending drafts before exposing them. If an attempted
password change is interrupted, a new device can fetch both the confirmed
password and the pending draft. Call `discardPasswordRotation` only after
verifying that the site did not accept the draft. The metadata reflects the
last confirmed and synchronized state. The host completes website password
changes through each site's existing flow.

## Backup and security model

BIP-39 seed derivation uses CommonCrypto. CryptoKit HKDF-SHA256 separates the
initial SQRL secret, S4 working password, password generator, backup lookup
identifier, and AES-256-GCM backup key. Anyone who obtains the recovery phrase
can derive all of these. The package uses a service-specific root, so generate
a new phrase for credential recovery.

The backup contains the S4 identity, its SQRL rescue code, and the password
profiles. Website passwords are regenerated locally. A CloudKit backup record
contains only the opaque lookup ID and an authenticated encrypted payload.
CloudKit change tags make version commits conditional on the last fetched
record. The host can provide another store implementing the same atomic
compare-and-save contract.

The English word list is the [BIP-39 English word list](https://github.com/bitcoin/bips/blob/master/bip-0039/english.txt)
with SHA-256 `2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda`.
The bundled `BIP39-LICENSE.txt` gives its upstream MIT license.

Run `swift test --package-path Libraries/CredentialRecovery` from Synomancer.
The tests use public BIP-39 vectors and an in-memory backup store. They exercise
fresh-device restore, confirmed and pending password versions, stale-write
recovery, authenticated encryption, and restoration after SQRL rekeying.
