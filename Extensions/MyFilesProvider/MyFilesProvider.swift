import FileProvider
import Foundation
import UniformTypeIdentifiers

private final class ProviderItem: NSObject, NSFileProviderItem {
    let entry: MyFilesEntry?

    init(_ entry: MyFilesEntry? = nil) { self.entry = entry }

    var itemIdentifier: NSFileProviderItemIdentifier {
        entry.map { NSFileProviderItemIdentifier($0.id) } ?? .rootContainer
    }

    var parentItemIdentifier: NSFileProviderItemIdentifier {
        entry.map { NSFileProviderItemIdentifier($0.parent) } ?? .rootContainer
    }

    var filename: String { entry?.name ?? "Synomancer" }
    var contentType: UTType {
        guard let entry, !entry.isFolder else { return .folder }
        return UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
    }
    var documentSize: NSNumber? { entry.flatMap { $0.isFolder ? nil : NSNumber(value: $0.size) } }
    var contentModificationDate: Date? { entry?.modified }

    var capabilities: NSFileProviderItemCapabilities {
        guard let entry else { return [.allowsContentEnumerating, .allowsAddingSubItems] }
        let common: NSFileProviderItemCapabilities = [.allowsReading, .allowsRenaming, .allowsReparenting, .allowsDeleting]
        return entry.isFolder
            ? common.union([.allowsContentEnumerating, .allowsAddingSubItems])
            : common.union(.allowsWriting)
    }

    var itemVersion: NSFileProviderItemVersion {
        let version = Data(String(entry?.revision ?? 0).utf8)
        return NSFileProviderItemVersion(contentVersion: version, metadataVersion: version)
    }

    static func revision(_ version: NSFileProviderItemVersion) throws -> Int {
        guard let value = Int(String(decoding: version.metadataVersion, as: UTF8.self)) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return value
    }
}

private final class ProviderEnumerator: NSObject, NSFileProviderEnumerator {
    let container: NSFileProviderItemIdentifier
    let store: MyFilesStore

    init(container: NSFileProviderItemIdentifier, store: MyFilesStore) {
        self.container = container
        self.store = store
    }

    func invalidate() {}

    func enumerateItems(for observer: any NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        do {
            let state = try store.snapshot()
            if container != .rootContainer && container != .workingSet {
                guard try state.entry(container.rawValue).isFolder else { throw NSFileProviderError(.noSuchItem) }
            }
            observer.didEnumerate(state.entries.values.filter {
                container == .workingSet || $0.parent == container.rawValue
            }.map { ProviderItem($0) })
            observer.finishEnumerating(upTo: nil)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        completionHandler((try? store.snapshot()).map { anchor($0.revision) })
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        do {
            let state = try store.snapshot()
            guard let revision = Int(String(decoding: syncAnchor.rawValue, as: UTF8.self)),
                  (0...state.revision).contains(revision) else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            guard container == .workingSet || revision == state.revision else {
                // Re-enumerate a changed folder so moved-out children disappear from its listing.
                throw NSFileProviderError(.syncAnchorExpired)
            }
            if container == .workingSet {
                observer.didUpdate(state.entries.values.filter { $0.revision > revision }.map { ProviderItem($0) })
                observer.didDeleteItems(withIdentifiers: state.deleted.compactMap { id, deletedAt in
                    deletedAt > revision ? NSFileProviderItemIdentifier(id) : nil
                })
            }
            observer.finishEnumeratingChanges(upTo: anchor(state.revision), moreComing: false)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    private func anchor(_ revision: Int) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data(String(revision).utf8))
    }
}

final class MyFilesProvider: NSObject, NSFileProviderReplicatedExtension {
    private let domain: NSFileProviderDomain

    required init(domain: NSFileProviderDomain) { self.domain = domain }

    func invalidate() {}

    func enumerator(for container: NSFileProviderItemIdentifier,
                    request: NSFileProviderRequest) throws -> any NSFileProviderEnumerator {
        ProviderEnumerator(container: container, store: try MyFilesStore())
    }

    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest,
              completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        do {
            let item = identifier == .rootContainer
                ? ProviderItem()
                : ProviderItem(try MyFilesStore().snapshot().entry(identifier.rawValue))
            completionHandler(item, nil)
        } catch { completionHandler(nil, error) }
        return Progress(totalUnitCount: 0)
    }

    func fetchContents(for identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        do {
            guard let manager = NSFileProviderManager(for: domain) else { throw NSFileProviderError(.providerNotFound) }
            let url = try manager.temporaryDirectoryURL().appending(path: UUID().uuidString)
            let entry = try MyFilesStore().copyContents(identifier.rawValue, to: url)
            completionHandler(url, ProviderItem(entry), nil)
        } catch { completionHandler(nil, nil, error) }
        return Progress(totalUnitCount: 0)
    }

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields, contents: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        do {
            let entry = try MyFilesStore().put(parent: template.parentItemIdentifier.rawValue,
                                               name: template.filename, folder: template.contentType == .folder,
                                               contents: contents, reuseFolder: options.contains(.mayAlreadyExist),
                                               creationRequest: template.itemIdentifier.rawValue)
            completionHandler(ProviderItem(entry), [], false, nil)
        } catch MyFilesStore.Conflict.name(let existing) {
            completionHandler(nil, [], false, NSError.fileProviderErrorForCollision(with: ProviderItem(existing)))
        } catch { completionHandler(nil, [], false, error) }
        return Progress(totalUnitCount: 0)
    }

    func modifyItem(_ item: NSFileProviderItem, baseVersion: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields, contents: URL?, options: NSFileProviderModifyItemOptions,
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        do {
            let store = try MyFilesStore()
            let old = try store.snapshot().entry(item.itemIdentifier.rawValue)
            if changedFields.contains(.contents), contents == nil { throw CocoaError(.fileReadNoSuchFile) }
            let entry = try store.put(id: old.id,
                                      parent: changedFields.contains(.parentItemIdentifier) ? item.parentItemIdentifier.rawValue : old.parent,
                                      name: changedFields.contains(.filename) ? item.filename : old.name,
                                      folder: old.isFolder, contents: changedFields.contains(.contents) ? contents : nil,
                                      expectedRevision: try ProviderItem.revision(baseVersion))
            completionHandler(ProviderItem(entry), [], false, nil)
        } catch MyFilesStore.Conflict.name(let existing) {
            completionHandler(nil, [], false, NSError.fileProviderErrorForCollision(with: ProviderItem(existing)))
        } catch MyFilesStore.Conflict.revision(let current) {
            completionHandler(ProviderItem(current), changedFields, false, CocoaError(.fileWriteUnknown))
        } catch { completionHandler(nil, [], false, error) }
        return Progress(totalUnitCount: 0)
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier, baseVersion: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        do {
            try MyFilesStore().delete(identifier.rawValue, expectedRevision: try ProviderItem.revision(baseVersion))
            completionHandler(nil)
        } catch MyFilesStore.Conflict.revision(let current) {
            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: ProviderItem(current)))
        } catch { completionHandler(error) }
        return Progress(totalUnitCount: 0)
    }
}
