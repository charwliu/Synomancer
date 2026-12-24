import Foundation

/// Nominal OpenType BASE coordinates in font design units. Horizontal
/// coordinates increase upward, and vertical coordinates increase rightward.
@_spi(FontTables) public struct OpenTypeBaselines: Sendable {
    public enum Tag: UInt32, Sendable {
        case roman = 0x726F6D6E // romn
        case ideographicUnder = 0x6964656F // ideo
        case ideographicOver = 0x69647470 // idtp
        case inkUnder = 0x69636662 // icfb
        case inkOver = 0x69636674 // icft
        case hanging = 0x68616E67 // hang
        case mathematical = 0x6D617468 // math
    }

    public struct Coordinates: Sendable {
        fileprivate let values: [Tag: Int16]
        public let defaultTag: Tag?

        public subscript(_ tag: Tag) -> Int16? { values[tag] }
    }

    private let horizontal: [UInt32: Coordinates]
    private let vertical: [UInt32: Coordinates]

    public init?(_ data: Data) {
        guard let tables = data.withUnsafeBytes({ Reader(bytes: $0).tables() }) else { return nil }
        horizontal = tables.horizontal
        vertical = tables.vertical
    }

    public func coordinates(script: String?, vertical: Bool) -> Coordinates? {
        let records = vertical ? self.vertical : horizontal
        if let script {
            let tag = script.utf8.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            if let exact = records[tag] { return exact }
            switch script {
            case "deva": if let modern = records[0x64657632] { return modern } // dev2
            case "beng": if let modern = records[0x626E6732] { return modern } // bng2
            case "guru": if let modern = records[0x67757232] { return modern } // gur2
            default: break
            }
        }
        return records[0x44464C54] // DFLT
    }

    private struct Reader {
        let bytes: UnsafeRawBufferPointer

        func tables() -> (horizontal: [UInt32: Coordinates], vertical: [UInt32: Coordinates])? {
            guard u16(0) == 1, let minor = u16(2), minor <= 1 else { return nil }
            let headerSize = minor == 0 ? 8 : 12
            guard contains(0, headerSize) else { return nil }
            let horizontal = axis(Int(u16(4) ?? 0), headerSize: headerSize)
            let vertical = axis(Int(u16(6) ?? 0), headerSize: headerSize)
            return horizontal.isEmpty && vertical.isEmpty ? nil : (horizontal, vertical)
        }

        private func contains(_ offset: Int, _ length: Int) -> Bool {
            offset >= 0 && offset <= bytes.count && length <= bytes.count - offset
        }

        private func u16(_ offset: Int) -> UInt16? {
            guard contains(offset, 2) else { return nil }
            return UInt16(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))
        }

        private func u32(_ offset: Int) -> UInt32? {
            guard contains(offset, 4) else { return nil }
            return UInt32(bigEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
        }

        private func axis(_ offset: Int, headerSize: Int) -> [UInt32: Coordinates] {
            guard offset >= headerSize,
                  let tagsOffset = u16(offset), tagsOffset >= 4,
                  let scriptsOffset = u16(offset + 2), scriptsOffset >= 4 else { return [:] }
            let tags = offset + Int(tagsOffset)
            let scripts = offset + Int(scriptsOffset)
            guard let tagCount = u16(tags), tagCount > 0, contains(tags + 2, 4 * Int(tagCount)),
                  let scriptCount = u16(scripts), contains(scripts + 2, 6 * Int(scriptCount)) else { return [:] }
            var recognized: [Tag: Int] = [:]
            for i in 0..<Int(tagCount) {
                if let raw = u32(tags + 2 + 4 * i), let tag = Tag(rawValue: raw) { recognized[tag] = i }
            }
            guard !recognized.isEmpty else { return [:] }

            // Multiple scripts can reference the same BaseValues table.
            var parsed: [Int: Coordinates] = [:]
            var result: [UInt32: Coordinates] = [:]
            for i in 0..<Int(scriptCount) {
                let record = scripts + 2 + 6 * i
                guard let script = u32(record), result[script] == nil,
                      let relative = u16(record + 4), Int(relative) >= 2 + 6 * Int(scriptCount) else { continue }
                let table = scripts + Int(relative)
                guard let valuesOffset = u16(table), let languageCount = u16(table + 4),
                      Int(valuesOffset) >= 6 + 6 * Int(languageCount) else { continue }
                let values = table + Int(valuesOffset)
                if let coordinates = parsed[values] {
                    if !coordinates.values.isEmpty { result[script] = coordinates }
                    continue
                }
                guard let defaultIndex = u16(values), defaultIndex < tagCount,
                      u16(values + 2) == tagCount, contains(values + 4, 2 * Int(tagCount)) else { continue }
                var coordinates: [Tag: Int16] = [:]
                for (tag, index) in recognized {
                    guard let relative = u16(values + 4 + 2 * index),
                          Int(relative) >= 4 + 2 * Int(tagCount),
                          let value = coordinate(at: values + Int(relative)) else { continue }
                    coordinates[tag] = value
                }
                let defaultTag = u32(tags + 2 + 4 * Int(defaultIndex)).flatMap(Tag.init(rawValue:))
                let row = Coordinates(values: coordinates, defaultTag: defaultTag)
                parsed[values] = row
                if !coordinates.isEmpty { result[script] = row }
            }
            return result
        }

        private func coordinate(at offset: Int) -> Int16? {
            guard let format = u16(offset) else { return nil }
            let size: Int
            switch format {
            case 1: size = 4
            case 2: size = 8
            case 3: size = 6
            default: return nil
            }
            // Contour-point, Device and VariationIndex adjustments do not
            // enter the nominal, resolution-independent layout coordinates.
            guard contains(offset, size), let value = u16(offset + 2) else { return nil }
            return Int16(bitPattern: value)
        }
    }
}
