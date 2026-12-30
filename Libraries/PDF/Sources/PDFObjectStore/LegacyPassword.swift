import Foundation

/// Legacy credentials are byte strings. Bind the edit to the exact encoding
/// accepted by CGPDF, without retaining either password on the document.
package struct PDFCredential {
    let text: String
    package let bytes: Data

    package init(_ text: String) {
        self.text = text
        bytes = Data(text.utf8)
    }

    private init(_ text: String, encoded: Data) {
        self.text = text
        bytes = encoded
    }

    private static let table: [Unicode.Scalar?] = {
        var values = (0...255).map { Unicode.Scalar($0) }
        for (index, scalar) in "˘ˇˆ˙˝˛˚˜".unicodeScalars.enumerated() { values[24 + index] = scalar }
        for (index, scalar) in "•†‡…—–ƒ⁄‹›−‰„“”‘’‚™ﬁﬂŁŒŠŸŽıłœšž".unicodeScalars.enumerated() {
            values[128 + index] = scalar
        }
        values[160] = "€"
        for index in [127, 159, 173] { values[index] = nil }
        return values
    }()

    package func pdfDocEncoding(for data: Data) -> Self? {
        guard !text.utf8.allSatisfy({ $0 < 128 }), text.unicodeScalars.count <= 32,
              let store = try? PDFObjectStore(data, permissionsOnly: true),
              let encryption = store.trailer["Encrypt"], let fields = try? store.dictionary(encryption),
              fields["Filter"]?.name == "Standard", let revision = fields["R"]?.integer,
              (2...4).contains(revision) else { return nil }
        var result = Data()
        for scalar in text.unicodeScalars {
            guard let index = Self.table.firstIndex(of: scalar), index != 0 else { return nil }
            result.append(UInt8(index))
        }
        return Self(text, encoded: result)
    }

    func migratedUser(_ input: Data) throws -> String {
        // Some writers stored UTF-8 directly. Prefer the authenticated
        // owner's encoding, with a strict, lossless single-byte alternative.
        if bytes.elementsEqual(text.utf8), let value = String(data: input, encoding: .utf8),
           value.rangeOfCharacter(from: .controlCharacters) == nil { return value }
        var result = ""
        for byte in input {
            guard let scalar = Self.table[Int(byte)] else { throw PDFObjectError.unsupported }
            result.unicodeScalars.append(scalar)
        }
        return result
    }
}
