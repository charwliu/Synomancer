import Foundation

@main
struct BookCloudTests {
    static func main() async throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: folder) }
        let name = "Synomancer-1.zip"
        let kind = BookPublication.Kind.project(UUID())
        var files = ["main.tex": Data("中文".utf8), "unit-1.tex": Data("章".utf8),
                     "assets/figure-1.png": Data([0, 255, 1]), "review.txt": Data("核对".utf8),
                     "README.txt": Data("说明".utf8), "coverage.txt": Data("覆盖".utf8), "glossary.txt": Data()]
        let original = BookPublication(kind: kind, files: files)
        let first = try await BookCloudArchive.prepare(name: name, package: original)
        let repeatArchive = try await BookCloudArchive.prepare(name: name, package: original)
        precondition(first.archive == repeatArchive.archive && first.hash == repeatArchive.hash)
        files["unit-1.tex"] = Data("修改".utf8)
        let revised = BookPublication(kind: kind, files: files)
        let second = try await BookCloudArchive.prepare(name: name, package: revised)
        precondition(first.hash != second.hash)
        let remote = URL(string: "synomancer-cloud://private/")!.appendingPathComponent(name)
        let provider = BookVersionFixture()
        let preview = try await BookPublication.Preview.load(remote, kind: kind, provider: provider)!
        let approved = preview.confirmReplacement()
        let published = try await original.replace(in: remote.deletingLastPathComponent(), approval: approved)
        precondition(published == remote && provider.saved == original)
        do {
            _ = try await revised.replace(in: remote.deletingLastPathComponent(), approval: approved)
            fatalError("Stale approval replayed")
        } catch BookPublication.Failure.conflict {}
        print("PASS private target URL binding, simulated conditional write and conflict")
        let pdf = BookPublication(kind: .pdf(sourceSHA256: first.hash),
                                  files: ["main.pdf": Data("%PDF-".utf8), "compiler.log": Data(), "receipt.json": Data("{}".utf8)])
        let third = try await BookCloudArchive.prepare(name: name, package: pdf)
        async let a = BookCloudArchive.save(first.archive, name: name, in: folder)
        async let b = BookCloudArchive.save(second.archive, name: name, in: folder)
        let saved = try await [a, b]
        let c = try await BookCloudArchive.save(third.archive, name: name, in: folder)
        precondition(Set(saved + [c]).count == 3)
        for (file, archive) in zip(saved + [c], [first, second, third]) {
            let bytes = try Data(contentsOf: file)
            precondition(bytes == archive.archive)
            let reader = try ReaderEPUBArchive(file: file)
            for (path, expected) in archive.package.files {
                let decoded = try reader.data(for: path)
                precondition(decoded == expected)
            }
        }
        print("PASS deterministic ZIP, chapters, assets, empty glossary, PDF receipt, content change and coordinated concurrent save-as")
        for invalid in ["../unsafe.zip", "a/b.zip", ".zip", "other.pdf"] {
            do {
                _ = try await BookCloudArchive.prepare(name: invalid, package: original)
                fatalError("Bad name accepted")
            } catch BookCloudArchive.Failure.target {}
        }
        files["../escape"] = Data()
        do {
            _ = try await BookCloudArchive.prepare(name: name, package: .init(kind: kind, files: files))
            fatalError("Unsafe entry accepted")
        } catch BookPublication.Failure.incomplete {}
        let link = folder.appending(path: "link.zip")
        try fm.createSymbolicLink(at: link, withDestinationURL: c)
        let copy = try await BookCloudArchive.save(first.archive, name: "link.zip", in: folder)
        let retained = try Data(contentsOf: link)
        precondition(copy != link && retained == third.archive)
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await BookCloudArchive.save(first.archive, name: "cancel.zip", in: folder)
        }
        do { _ = try await operation.value; fatalError("Cancelled write") }
        catch is CancellationError {}
        let entries = try fm.contentsOfDirectory(atPath: folder.path)
        precondition(entries.count == 5 && !entries.contains(where: { $0.hasPrefix(".publish-") }))
        let longest = String(repeating: "a", count: 120) + ".zip"
        _ = try await BookCloudArchive.save(first.archive, name: longest, in: folder)
        let alternate = try await BookCloudArchive.save(second.archive, name: longest, in: folder)
        precondition(alternate.lastPathComponent != longest && alternate.lastPathComponent.count == 124)
        _ = try await BookCloudArchive.prepare(name: alternate.lastPathComponent, package: revised)
        print("PASS longest collision name remains valid for subsequent publication")
        print("PASS rejected invalid names, unsafe paths and cancellation, retained symlink and no staging leftovers")
    }
}
