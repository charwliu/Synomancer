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
        if MyFilesBookInbox.contains(entry.id) {
            return entry.isFolder ? [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems] : [.allowsReading]
        }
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
    private static let anchorVersion = "2"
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
            let items: [MyFilesEntry]
            switch container {
            case .rootContainer:
                items = state.entries.values.filter { $0.parent == container.rawValue } + [MyFilesBookInbox.root(in: state)]
            case .workingSet:
                items = Array(state.entries.values) + [MyFilesBookInbox.root(in: state)] + (try MyFilesBookInbox.descendants())
            default:
                if MyFilesBookInbox.contains(container.rawValue) {
                    items = try MyFilesBookInbox.children(of: container.rawValue)
                } else {
                    guard try state.entry(container.rawValue).isFolder else { throw NSFileProviderError(.noSuchItem) }
                    items = state.entries.values.filter { $0.parent == container.rawValue }
                }
            }
            observer.didEnumerate(items.map { ProviderItem($0) })
            observer.finishEnumerating(upTo: nil)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        do { completionHandler(try anchor(store.snapshot().revision)) }
        catch { completionHandler(nil) }
    }

    func enumerateChanges(for observer: any NSFileProviderChangeObserver, from syncAnchor: NSFileProviderSyncAnchor) {
        do {
            let state = try store.snapshot()
            let parts = String(decoding: syncAnchor.rawValue, as: UTF8.self)
                .split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            let inboxVersion = try currentInboxVersion()
            let currentAnchor = parts.count == 3 && parts.first == Self.anchorVersion
            guard currentAnchor || (1...2).contains(parts.count),
                  let revision = Int(parts[currentAnchor ? 1 : 0]), (0...state.revision).contains(revision),
                  parts.count == 1 || parts.last == inboxVersion else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            guard container == .workingSet || revision == state.revision else {
                // Re-enumerate a changed folder so moved-out children disappear from its listing.
                throw NSFileProviderError(.syncAnchorExpired)
            }
            if container == .workingSet {
                var changes = state.entries.values.filter {
                    $0.revision > revision || (!currentAnchor && $0.creationRequest == "synomancer-welcome-guide")
                }
                if !currentAnchor || revision < state.revision { changes.append(MyFilesBookInbox.root(in: state)) }
                if !currentAnchor { changes.append(contentsOf: try MyFilesBookInbox.descendants()) }
                observer.didUpdate(changes.map { ProviderItem($0) })
                observer.didDeleteItems(withIdentifiers: state.deleted.compactMap { id, deletedAt in
                    deletedAt > revision ? NSFileProviderItemIdentifier(id) : nil
                })
            }
            observer.finishEnumeratingChanges(upTo: anchor(state.revision, inboxVersion: inboxVersion), moreComing: false)
        } catch {
            observer.finishEnumeratingWithError(error)
        }
    }

    private func currentInboxVersion() throws -> String {
        if container == .workingSet { return try MyFilesBookInbox.version(of: MyFilesBookInbox.descendants()) }
        if MyFilesBookInbox.contains(container.rawValue) {
            return try MyFilesBookInbox.version(of: MyFilesBookInbox.children(of: container.rawValue))
        }
        return ""
    }

    private func anchor(_ revision: Int, inboxVersion: String) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("\(Self.anchorVersion)|\(revision)|\(inboxVersion)".utf8))
    }

    private func anchor(_ revision: Int) throws -> NSFileProviderSyncAnchor {
        try anchor(revision, inboxVersion: currentInboxVersion())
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
            let item: ProviderItem
            if identifier == .rootContainer {
                item = ProviderItem()
            } else {
                let state = try MyFilesStore().snapshot()
                item = try ProviderItem(MyFilesBookInbox.contains(identifier.rawValue)
                    ? MyFilesBookInbox.item(identifier.rawValue, state: state) : state.entry(identifier.rawValue))
            }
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
            let store = try MyFilesStore()
            let entry = try MyFilesBookInbox.contains(identifier.rawValue)
                ? MyFilesBookInbox.copyContents(identifier.rawValue, to: url)
                : store.copyContents(identifier.rawValue, to: url)
            completionHandler(url, ProviderItem(entry), nil)
        } catch { completionHandler(nil, nil, error) }
        return Progress(totalUnitCount: 0)
    }

    func createItem(basedOn template: NSFileProviderItem, fields: NSFileProviderItemFields, contents: URL?,
                    options: NSFileProviderCreateItemOptions, request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        do {
            let parent = template.parentItemIdentifier.rawValue
            let folder = template.contentType == .folder
            let mayAlreadyExist = options.contains(.mayAlreadyExist)
            let entry = try MyFilesBookInbox.contains(parent)
                ? MyFilesBookInbox.create(parent: parent, name: template.filename, isFolder: folder, contents: contents,
                                          mayAlreadyExist: mayAlreadyExist)
                : MyFilesStore().put(parent: parent, name: template.filename, folder: folder, contents: contents,
                                     reuseFolder: mayAlreadyExist, creationRequest: template.itemIdentifier.rawValue)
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
            guard !MyFilesBookInbox.contains(item.itemIdentifier.rawValue),
                  !MyFilesBookInbox.contains(item.parentItemIdentifier.rawValue) else { throw CocoaError(.fileWriteNoPermission) }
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
            guard !MyFilesBookInbox.contains(identifier.rawValue) else { throw CocoaError(.fileWriteNoPermission) }
            try MyFilesStore().delete(identifier.rawValue, expectedRevision: try ProviderItem.revision(baseVersion))
            completionHandler(nil)
        } catch MyFilesStore.Conflict.revision(let current) {
            completionHandler(NSError.fileProviderErrorForRejectedDeletion(of: ProviderItem(current)))
        } catch { completionHandler(error) }
        return Progress(totalUnitCount: 0)
    }
}
