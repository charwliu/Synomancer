import Foundation
import JavaScriptCore
import PDFPageProgram

/// Runs user-invoked scripts off the UI actor. Each PDF gets a fresh context and a value-only snapshot.
actor ReaderPDFScriptRunner {
    struct Change: Equatable, Sendable {
        let name: String
        let before: String
        let after: String
    }

    struct Plan: Sendable {
        fileprivate let verifiedCopy: Data
        let changes: [Change]
        let displayedChanges: [Change]
        let rotations: [Rotation]

        var isEmpty: Bool { displayedChanges.isEmpty && rotations.isEmpty }
    }

    struct Rotation: Equatable, Sendable {
        let page: Int
        let before: Int
        let after: Int
    }

    enum Failure: LocalizedError {
        case unsupportedPDF, invalidScript, invalidField(String), invalidRotation, javascript(String)

        var errorDescription: String? {
            switch self {
            case .unsupportedPDF: String(appLocalized: "This PDF does not support script-based form editing.")
            case .invalidScript: String(appLocalized: "The script must be UTF-8 and no larger than 64 KB.")
            case .invalidField(let name): String(appLocalized: "The script cannot change the field “\(name)”.")
            case .invalidRotation: String(appLocalized: "The script cannot rotate a page in this PDF.")
            case .javascript(let message): message
            }
        }
    }

    func preview(source: URL, title: String, script: String) async throws -> Plan {
        try Task.checkCancellation()
        guard !script.isEmpty, script.utf8.count <= 65_536 else { throw Failure.invalidScript }
        let data = try Data(contentsOf: source)
        let editor: PDFEditingDocument
        let snapshot: PDFFormSnapshot
        do {
            editor = try PDFEditingDocument(data: data)
            snapshot = try await editor.formSnapshot()
        } catch is CancellationError { throw CancellationError() }
        catch { throw Failure.unsupportedPDF }
        let proposal = try Self.propose(script: script, title: title, snapshot: snapshot)
        var edits = try proposal.changes.flatMap { change -> [PDFEdit] in
            do { return try snapshot.edits([change.name: change.after]) }
            catch { throw Failure.invalidField(change.name) }
        }
        edits += proposal.rotations.map {
            PDFEdit(page: $0.page, action: .rotate(quarterTurns: ($0.after - $0.before) / 90))
        }
        if !edits.isEmpty {
            try await editor.apply(edits, expected: editor.revision)
        }
        let saved = try await editor.formSnapshot()
        for rotation in proposal.rotations where saved.rotations[rotation.page - 1] != rotation.after {
            throw Failure.invalidRotation
        }
        for change in proposal.changes where saved.values[change.name] != change.after {
            throw Failure.invalidField(change.name)
        }
        let displayed = snapshot.values.keys.sorted().compactMap { key -> Change? in
            guard let before = snapshot.values[key], let after = saved.values[key], before != after else { return nil }
            return Change(name: key, before: before, after: after)
        }
        return Plan(verifiedCopy: await editor.data, changes: proposal.changes, displayedChanges: displayed,
                    rotations: proposal.rotations)
    }

    private static func propose(script: String, title: String, snapshot: PDFFormSnapshot) throws
        -> (changes: [Change], rotations: [Rotation]) {
        guard let context = JSContext() else { throw Failure.invalidScript }
        guard let run = context.evaluateScript(Self.runner), context.exception == nil,
              let output = run.call(withArguments: [script, title, snapshot.rotations, snapshot.values,
                                                    snapshot.writable.sorted(), snapshot.canRotate]),
              context.exception == nil, let proposed = output.forProperty("changes")?.toDictionary() as? [String: String],
              let rotations = output.forProperty("rotations")?.toArray() as? [Int], rotations.count == snapshot.rotations.count else {
            throw Failure.javascript(context.exception?.toString() ?? String(appLocalized: "The script could not run."))
        }
        try Task.checkCancellation()
        let rotatedPages = zip(snapshot.rotations, rotations).enumerated().compactMap { index, angles -> Rotation? in
            angles.0 == angles.1 ? nil : Rotation(page: index + 1, before: angles.0, after: angles.1)
        }
        guard rotatedPages.isEmpty || snapshot.canRotate && rotatedPages.allSatisfy({ [0, 90, 180, 270].contains($0.after) })
        else { throw Failure.invalidRotation }
        let writable = snapshot.writable
        let changes = try proposed.sorted { $0.key < $1.key }.compactMap { name, value -> Change? in
            guard writable.contains(name), let before = snapshot.values[name], value.utf8.count <= 65_536 else {
                throw Failure.invalidField(name)
            }
            return before == value ? nil : Change(name: name, before: before, after: value)
        }
        return (changes, rotatedPages)
    }

    func export(_ plan: Plan) async throws -> Data {
        try Task.checkCancellation()
        return plan.verifiedCopy
    }

    private static let runner = #"""
    (function(source, title, angles, fields, writable, canRotate) {
        "use strict";
        const changes = Object.create(null);
        const editable = new Set(writable);
        const api = Object.freeze({
            title, pageCount: angles.length,
            fieldNames: Object.freeze(Object.keys(fields).sort()),
            getField(name) {
                if (typeof name !== "string" || !Object.hasOwn(fields, name)) return null;
                return Object.freeze({ value: Object.hasOwn(changes, name) ? changes[name] : fields[name] });
            },
            setField(name, value) {
                if (!editable.has(name)) throw new Error("Field is missing or read-only: " + name);
                if (typeof value !== "string" && !(typeof value === "number" && Number.isFinite(value)))
                    throw new Error("Expected text or a finite number for " + name);
                changes[name] = String(value);
            },
            rotatePage(page, degrees) {
                if (!canRotate) throw new Error("This PDF does not allow page rotation");
                if (!Number.isInteger(page) || page < 1 || page > angles.length ||
                    !Number.isSafeInteger(degrees) || degrees % 90 !== 0)
                    throw new Error("Expected a valid page number and a multiple of 90 degrees");
                angles[page - 1] = ((angles[page - 1] + degrees % 360) % 360 + 360) % 360;
            }
        });
        Function("pdf", '"use strict";\n' + source)(api);
        return { changes, rotations: angles };
    })
    """#
}
