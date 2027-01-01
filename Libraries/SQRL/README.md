# SQRL

A Swift implementation of the SQRL v1 **client** for macOS 14 and iOS 17 or later.
It implements site keys, signed HTTPS transactions, client-provided and existing
browser sessions, initial associations, identity migration, account controls,
and SQRL Secure Storage (S4) identity and rescue backups.

## Use the library

Add this package's `SQRL` product to your target. Restore an encrypted S4 identity
and give each approved login link its own transaction.

```swift
import Foundation
import SQRL

let identity = try SQRLIdentity(data: encryptedIdentity)
let keys = try identity.unlock(password: password)
let link = try SQRLLink(loginLink)
// Display and confirm link.authenticationDomain before sending a signed query.
let transaction = try SQRLTransaction(link: link, identity: keys)
let status = try await transaction.prepare()
// Ask the user to approve sign-in. If status.prompt is present, obtain their answer first.
if status.flags.contains(.currentIdentity), status.prompt == nil {
    let result = try await transaction.finish(.signIn)
    // Hand result.browserURL back to the browser handling this login.
}
```

Use `SQRLIdentity.create` for a new identity. Save a rescue backup with
`serialized()` or `paperIdentity()` and keep the rescue code separately.
`serialized(includePasswordBlock: true)` produces the encrypted working
identity with its local password block. Recovery restores that block from a
rescue backup. Rekeying creates a new backup and rescue code. A sign-in with
the new identity can then update a site that recognizes a retained old key.

Use `prepare()` to inspect the state and `finish(.associate)` when the user
explicitly requests a new association. The host handles consent, QR scanning,
browser handoff, and file or Keychain storage. Use the prompt fields as plain
text. Run S4 password and rescue-code work off the main thread because it
intentionally takes several seconds.

Signed POSTs use the link's HTTPS origin and do not follow HTTP redirects.
A host that trusts different web and authentication origins can explicitly
allow browser destinations using `additionalBrowserOrigins`.

The library uses CryptoKit for SHA-256, HMAC, Ed25519, X25519, and AES-GCM.
Its EnScrypt implementation calls the same pinned OpenSSL framework used by
Synomancer's PDF package. The framework license accompanies the library.

This package covers the primary SQRL identity. It leaves Alt-ID, browser URL
registration, the local CPS listener, and server-side SQRL to the host or a
future integration. It has no dependency on a password generator or backup
sync service.

## Validation

Run `swift test --package-path Libraries/SQRL` from Synomancer. The tests use
the public GRC identity and EnScrypt vectors and scripted HTTP exchanges that
validate the signed wire messages.

- [SQRL On the Wire](https://www.grc.com/sqrl/SQRL_On_The_Wire.pdf)
- [SQRL Cryptography and S4](https://www.grc.com/sqrl/sqrl_cryptography.pdf)
- [SQRL Operating Details](https://www.grc.com/sqrl/sqrl_operating_details.pdf)
- [EnScrypt test vectors](https://www.grc.com/sqrl/scrypt.htm)
