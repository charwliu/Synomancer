import Foundation
import JavaScriptCore
import PDFKit

/// Runs user-invoked scripts off the UI actor. Each PDF gets a fresh context and a value-only snapshot.
actor ReaderPDFScriptRunner {
    struct Change: Equatable, Sendable {
        let name: String
        let before: String
        let after: String
    }

    struct Plan: Sendable {
        fileprivate let source: Data
        fileprivate let calculation: ReaderPDFEditing.FormCalculation?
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

    private struct FormSnapshot: Sendable {
        let values: [String: String]
        let writable: [String]
        let rotations: [Int]
        let canRotate: Bool
    }

    func preview(source: URL, title: String, script: String) async throws -> Plan {
        try Task.checkCancellation()
        guard !script.isEmpty, script.utf8.count <= 65_536 else { throw Failure.invalidScript }
        let data = try Data(contentsOf: source)
        let snapshot = try await MainActor.run { try Self.snapshot(from: data) }
        guard let context = JSContext() else { throw Failure.invalidScript }
        guard let run = context.evaluateScript(Self.runner), context.exception == nil,
              let output = run.call(withArguments: [script, title, snapshot.rotations, snapshot.values,
                                                    snapshot.writable, snapshot.canRotate]),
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
        let writable = Set(snapshot.writable)
        let changes = try proposed.sorted { $0.key < $1.key }.compactMap { name, value -> Change? in
            guard writable.contains(name), let before = snapshot.values[name], value.utf8.count <= 65_536 else {
                throw Failure.invalidField(name)
            }
            return before == value ? nil : Change(name: name, before: before, after: value)
        }
        return try await MainActor.run {
            try Self.makePlan(source: data, values: snapshot.values, changes: changes, rotations: rotatedPages)
        }
    }

    private static func snapshot(from data: Data) throws -> FormSnapshot {
        guard let document = PDFDocument(data: data),
              ReaderPDFEditing.allowsFormSaving(ReaderPDFEditing.protection(for: document)) else { throw Failure.unsupportedPDF }
        let canRotate = !ReaderPDFEditing.isProtected(document) && document.allowsDocumentAssembly
        let widgets = Self.textFields(in: document)
        let rule = ReaderPDFEditing.formCalculation(in: document)
        let calculatedFields = Set(rule?.steps.map(\.field) ?? [])
        let writable = document.allowsFormFieldEntry
            ? widgets.filter { !calculatedFields.contains($0.key) && $0.value.allSatisfy { !$0.isReadOnly } } : [:]
        let pageRotations = (0..<document.pageCount).map { document.page(at: $0)?.rotation ?? 0 }
        return FormSnapshot(values: widgets.mapValues { $0[0].widgetStringValue ?? "" },
                            writable: Array(writable.keys), rotations: pageRotations, canRotate: canRotate)
    }

    private static func makePlan(source data: Data, values: [String: String], changes: [Change],
                                 rotations: [Rotation]) throws -> Plan {
        guard let document = PDFDocument(data: data) else { throw Failure.unsupportedPDF }
        let widgets = Self.textFields(in: document)
        for change in changes {
            for field in widgets[change.name] ?? [] { field.widgetStringValue = change.after }
        }
        let rule = ReaderPDFEditing.formCalculation(in: document)
        if let rule {
            for change in changes where rule.numericInputs.contains(change.name) {
                guard rule.decimal(change.after) != nil else { throw Failure.invalidField(change.name) }
            }
            var previous = values
            _ = rule.update(rule.widgets(in: document), previous: &previous)
        }
        let displayedChanges = widgets.sorted { $0.key < $1.key }.compactMap { name, fields -> Change? in
            let before = values[name] ?? ""
            let after = fields[0].widgetStringValue ?? ""
            return before == after ? nil : Change(name: name, before: before, after: after)
        }
        return Plan(source: data, calculation: rule, changes: changes, displayedChanges: displayedChanges, rotations: rotations)
    }

    func export(_ plan: Plan) async throws -> Data {
        try Task.checkCancellation()
        return try await MainActor.run { try Self.makeCopy(plan) }
    }

    private static func makeCopy(_ plan: Plan) throws -> Data {
        guard let document = PDFDocument(data: plan.source) else { throw Failure.unsupportedPDF }
        for rotation in plan.rotations {
            guard let page = document.page(at: rotation.page - 1) else { throw Failure.invalidRotation }
            page.rotation = rotation.after
        }
        let fields = Self.textFields(in: document)
        for change in plan.changes {
            guard let widgets = fields[change.name] else { throw Failure.invalidField(change.name) }
            for widget in widgets { widget.widgetStringValue = change.after }
        }
        if let rule = plan.calculation {
            var previous: [String: String] = [:]
            _ = rule.update(rule.widgets(in: document), previous: &previous)
        }
        let result = try ReaderPDFExportData.representation(of: document)
        guard let reopened = PDFDocument(data: result),
              ReaderPDFEditing.formCalculation(in: reopened) == plan.calculation else { throw Failure.unsupportedPDF }
        for rotation in plan.rotations where reopened.page(at: rotation.page - 1)?.rotation != rotation.after {
            throw Failure.invalidRotation
        }
        let saved = Self.textFields(in: reopened)
        for change in plan.displayedChanges where saved[change.name]?.first?.widgetStringValue != change.after {
            throw Failure.invalidField(change.name)
        }
        return result
    }

    private static func textFields(in document: PDFDocument) -> [String: [PDFAnnotation]] {
        var fields: [String: [PDFAnnotation]] = [:]
        for index in 0..<document.pageCount {
            for widget in document.page(at: index)?.annotations ?? [] where widget.widgetFieldType == .text {
                if let name = widget.fieldName, !name.isEmpty { fields[name, default: []].append(widget) }
            }
        }
        return fields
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
