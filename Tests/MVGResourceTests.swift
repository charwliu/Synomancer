import GraphicsCore
import MVG

private func record(_ context: any MVGContext, text: TextSnapshot, layer: MVGLayer,
                    list: DisplayList, image: ImageID, paint: GraphicsCore.Paint, matrix: Affine2D) throws {
    try context.beginLayer(layer)
    try context.draw(text: text, paint: paint)
    try context.draw(image: image, in: list.bounds)
    try context.draw(list: list, transform: matrix, opacity: 1)
    try context.endLayer()
}

private func renderPage(_ list: DisplayList, options: RenderOptions) async throws -> RenderedTile {
    let renderer: any MVGRendering = try MVGRenderer()
    _ = try await renderer.compile(list)
    return try await renderer.render(list, options: options)
}

@main
enum ResourceChecks {
    static func main() throws {
        let scope = SIMD2<UInt64>(1, 2)
        let id = try ImageID(scope: scope, key: "page", revision: 1)
        var bytes: [UInt8] = [255, 0, 0, 255]
        let image = try ImageResource(id: id, width: 1, height: 1, rowBytes: 4,
            format: .premultipliedRGBA8, space: .sRGB, orientation: .up, bytes: bytes)
        let frozen = try ResourceSnapshot(scope: scope, images: [image, image], fonts: nil, maxImageBytes: 4)
        bytes[0] = 0
        let page = Rect2D(origin: .init(x: 0, y: 0), size: .init(width: 10, height: 10))
        let recorder = try MVGRecorder(bounds: page, resources: frozen)
        try recorder.draw(image: id, in: page)
        try recorder.draw(path: [.move(.init(x: 0, y: 0)), .line(.init(x: 5, y: 0)),
                                 .line(.init(x: 5, y: 5)), .close],
                          paint: .init(fill: .solid(.init(0, 0, 0))))
        let list = try recorder.finish()
        precondition(list.bounds == page && list.commandCount == 2)
        let stored = try list.resources.image(id)
        precondition(stored.bytes[0] == 255 && list.resources.imageBytes == 4)
        let stale = try ImageID(scope: scope, key: id.key, revision: 2)
        let foreign = try ImageID(scope: .zero, key: id.key, revision: 1)
        for (key, expected) in [(stale, MVGError.staleResource), (foreign, .invalidResource)] {
            let r = try MVGRecorder(bounds: page, resources: frozen)
            try r.draw(image: key, in: page)
            do {
                _ = try r.finish()
                fatalError("Unexpected image version accepted")
            } catch let error as MVGError {
                precondition(error == expected)
            }
        }

        let budget = ResourceBudget(residentBytes: 100, maxInFlight: 2, maxRetries: 1)
        func expect(_ result: MVGAdmission, _ required: Int, pinned: Int = 0, transient: Int = 0,
                    active: Int = 0, submitted: Int = 0, external: Bool = false) throws {
            let actual = try budget.admission(requiredBytes: required, pinnedBytes: pinned,
                                              transientBytes: transient, inFlight: active,
                                              submitted: submitted, external: external)
            precondition(actual == result)
        }
        try expect(.capacityExceeded, Int.max)
        try expect(.resourceBusy, 40, pinned: 70)
        try expect(.resourceBusy, 40, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.wait, 30, pinned: 70, transient: 30, active: 1, submitted: 1)
        try expect(.admit, 30, pinned: 70)
        try expect(.admit, 40)
        try expect(.wait, 40, transient: 70, active: 1, submitted: 1)
        try expect(.resourceBusy, 40, transient: 70, active: 1, submitted: 1, external: true)
        try expect(.resourceBusy, 1, active: 2)
        try expect(.wait, 1, active: 2, submitted: 1)
        try expect(.resourceBusy, 1, active: 2, submitted: 1, external: true)
        do {
            try expect(.admit, 1, pinned: 1, transient: Int.max, active: 1, submitted: 1)
            fatalError("Invalid accounting accepted")
        } catch MVGError.invalidState {}
        print("Resource snapshot and budget admission checks passed")
    }
}
