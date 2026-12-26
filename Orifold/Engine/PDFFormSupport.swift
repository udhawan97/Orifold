import AppKit
import Foundation
import PDFKit

struct PDFFormField: Identifiable, Equatable {
    var id: String
    var pageRefID: UUID
    var fieldName: String
    var fieldType: String
    var value: String
    var bounds: CGRect
}

struct PDFFormSummary: Equatable {
    var fields: [PDFFormField] = []
    var hasUnsupportedDynamicFeatures: Bool = false

    var fieldCount: Int { fields.count }
    var containsForm: Bool { !fields.isEmpty }
}

struct PDFFormFieldNavigationTarget {
    var pageIndex: Int
    var bounds: CGRect
    var fieldType: String
}

struct PDFFormValueOverride: Equatable, Sendable {
    var pageIndex: Int
    var fieldName: String?
    var fieldType: String
    var bounds: CGRect
    var stringValue: String?
    var buttonType: PDFWidgetControlType?
    var onState: String?
    var buttonIsOn: Bool
    var choiceLabels: [String]?
    var choiceValues: [String]?
    var isProtected: Bool

    var isRadio: Bool { buttonType == .radioButtonControl }
    var isChoice: Bool { fieldType == PDFAnnotationWidgetSubtype.choice.rawValue }

    var isSupportedAnswer: Bool {
        fieldType == PDFAnnotationWidgetSubtype.text.rawValue || buttonType == .checkBoxControl
            || isRadio || choiceValues != nil
    }
}

enum PDFFormSupport {
    enum FormError: LocalizedError, Equatable {
        case invalidPDF
        case pageOrderMismatch
        case unmatchedAnswers

        var errorDescription: String? {
            switch self {
            case .invalidPDF:
                return L10n.string("error.form.invalidPDF")
            case .unmatchedAnswers:
                return L10n.string("error.form.unmatchedAnswers")
            case .pageOrderMismatch:
                return L10n.string("error.form.pageOrderMismatch")
            }
        }
    }

    static func scan(documents: [(MemberDocument, PDFDocument)], pageOrder: [PageRef],
                     memberData: [UUID: Data] = [:]) -> PDFFormSummary {
        var fields: [PDFFormField] = []
        var hasUnsupportedDynamicFeatures = false
        for (member, pdf) in documents {
            // Serializing a member to scan for scripts can clear a live radio selection.
            if !hasUnsupportedDynamicFeatures, let data = memberData[member.id] {
                hasUnsupportedDynamicFeatures = containsUnsupportedDynamicFeatures(in: data)
            }
            for pageIndex in 0..<pdf.pageCount {
                guard member.pageRefs.indices.contains(pageIndex),
                      let page = pdf.page(at: pageIndex),
                      let pageRef = pageOrder.first(where: { $0.id == member.pageRefs[pageIndex] }) else {
                    continue
                }
                for (annotationIndex, annotation) in page.annotations.enumerated()
                    where annotation.isPDFWidget && annotation.isVisibleFormField {
                    fields.append(PDFFormField(
                        id: "\(pageRef.id.uuidString)-\(annotationIndex)",
                        pageRefID: pageRef.id,
                        fieldName: annotation.fieldName ?? "Field \(fields.count + 1)",
                        fieldType: annotation.widgetFieldType.rawValue,
                        value: displayValue(for: annotation),
                        bounds: annotation.bounds
                    ))
                }
            }
        }
        return PDFFormSummary(fields: fields, hasUnsupportedDynamicFeatures: hasUnsupportedDynamicFeatures)
    }

    static func containsUnsupportedDynamicFeatures(in data: Data) -> Bool {
        unsupportedDynamicFormMarkers.contains { marker in
            data.range(of: marker) != nil
        }
    }

    static func valueOverrides(in document: PDFDocument, startingAt offset: Int = 0) -> [PDFFormValueOverride] {
        var overrides: [PDFFormValueOverride] = []
        var exportPageIndex = offset
        for displayPageIndex in 0..<document.pageCount {
            guard let page = document.page(at: displayPageIndex),
                  !(page is BoundaryPage) else { continue }
            overrides += BakeStamp.userAnnotations(on: page).filter(\.isPDFWidget).map { annotation in
                PDFFormValueOverride(
                    pageIndex: exportPageIndex,
                    fieldName: annotation.fieldName,
                    fieldType: annotation.widgetFieldType.rawValue,
                    bounds: annotation.bounds,
                    stringValue: annotation.formAnswer,
                    buttonType: annotation.widgetFieldType == .button ? annotation.widgetControlType : nil,
                    onState: annotation.widgetFieldType == .button ? annotation.buttonWidgetStateString : nil,
                    buttonIsOn: annotation.buttonWidgetState == .onState,
                    choiceLabels: annotation.widgetFieldType == .choice ? annotation.choices : nil,
                    choiceValues: annotation.singleChoiceValues,
                    isProtected: annotation.isReadOnly || !annotation.isVisibleFormField
                )
            }
            exportPageIndex += 1
        }
        return overrides
    }

    static func supportedAnswers(in document: PDFDocument) -> [PDFFormValueOverride] {
        valueOverrides(in: document).filter(\.isSupportedAnswer)
    }

    /// PDFKit links equal field names as soon as pages share a document. Preserve
    /// intentional groups within a member and reserve names already used by the user.
    static func separateMemberFields(_ documents: inout [(MemberDocument, PDFDocument)]) throws {
        guard documents.count > 1 else { return }
        let groups = documents.map { valueOverrides(in: $0.1) }
        var reserved = Set(groups.joined().compactMap(\.fieldName))
        var seen = Set<String>()
        var replacements = documents
        for (index, widgets) in groups.enumerated() {
            var names: [String: String] = [:]
            for (name, fields) in Dictionary(grouping: widgets, by: \.fieldName) {
                guard let name, !name.isEmpty, !seen.insert(name).inserted,
                      fields.allSatisfy(\.isSupportedAnswer) else { continue }
                var suffix = 2
                while !reserved.insert("\(name) (\(suffix))").inserted { suffix += 1 }
                names[name] = "\(name) (\(suffix))"
            }
            guard !names.isEmpty else { continue }
            // Changing a live annotation's name leaves PDFKit's field registry stale.
            let original = documents[index].1
            guard let data = serializedMemberData(from: original),
                  let renamed = QPDFService.indexingFormWidgets(in: data, answers: widgets, renaming: names),
                  let updated = PDFDocument(data: renamed), updated.pageCount == original.pageCount
            else { throw FormError.unmatchedAnswers }
            let expected = widgets.map { field in
                var result = field
                if let name = field.fieldName { result.fieldName = names[name] ?? name }
                return result
            }
            guard try !applyAnswers(expected, to: updated, includingOtherWidgets: true) else {
                throw FormError.unmatchedAnswers
            }
            replacements[index].1 = updated
        }
        documents = replacements
    }

    static func verifiedEditableData(_ data: Data, expected: [PDFFormValueOverride]) throws -> Data {
        let answers = expected.filter(\.isSupportedAnswer)
        guard !answers.isEmpty else { return data }
        var result = data
        // Reuse actual field owners. PDFKit can leave only a subset of them in /Fields.
        if answers.contains(where: { $0.isChoice || $0.isRadio })
            || (answers.count == expected.count && answers.allSatisfy({ $0.fieldName?.isEmpty == false })) {
            guard let indexed = QPDFService.indexingFormWidgets(in: data, answers: expected) else {
                throw FormError.unmatchedAnswers
            }
            result = indexed
        }
        guard let reopened = PDFDocument(data: result), try !applyAnswers(answers, to: reopened) else {
            throw FormError.unmatchedAnswers
        }
        return result
    }

    /// Once a member page is shared with the canvas, PDFKit can serialize the
    /// original AcroForm value even though the live widget reports the edit.
    /// Repair only mismatches, on a private document that owns its pages.
    static func serializedMemberData(from member: PDFDocument) -> Data? {
        let fields = valueOverrides(in: member)
        let answers = fields.filter(\.isSupportedAnswer)
        let serialized = PDFSerializer.data(from: member)
        // PDFKit can reset a later radio widget on the shared canvas during the write.
        if answers.contains(where: \.isRadio), (try? applyAnswers(answers, to: member)) == nil { return nil }
        guard let data = serialized else { return nil }
        guard !answers.isEmpty else { return data }
        guard let copy = PDFDocument(data: data), copy.pageCount == member.pageCount,
              let changed = try? applyAnswers(answers, to: copy) else { return nil }
        guard let result = changed ? PDFSerializer.data(from: copy) : data else { return nil }
        if !changed && !answers.contains(where: { $0.isRadio || $0.isChoice }) { return data }
        return try? verifiedEditableData(result, expected: fields)
    }

    @discardableResult
    static func applyAnswers(_ answers: [PDFFormValueOverride], to copy: PDFDocument,
                             includingOtherWidgets: Bool = false) throws -> Bool {
        let changes = try answerChanges(answers, in: copy, scope: includingOtherWidgets ? .all : .supported)
        apply(changes)
        return !changes.isEmpty
    }

    enum AnswerScope { case supported, all, edit }

    /// Validate the entire change before writing. Only editing addresses a subset of fields.
    /// PDFKit can reorder annotations, so a positional fallback can disclose another answer.
    static func answerChanges(_ answers: [PDFFormValueOverride], in copy: PDFDocument,
                              scope: AnswerScope) throws -> [(PDFFormValueOverride, PDFAnnotation)] {
        let byPage = Dictionary(grouping: answers, by: \.pageIndex)
        guard byPage.keys.allSatisfy((0..<copy.pageCount).contains) else { throw FormError.unmatchedAnswers }
        var changes: [(PDFFormValueOverride, PDFAnnotation)] = []
        for index in 0..<copy.pageCount {
            guard let page = copy.page(at: index) else { throw FormError.pageOrderMismatch }
            let widgets = BakeStamp.userAnnotations(on: page).filter {
                $0.isPDFWidget && (scope != .supported || $0.isSupportedFormAnswer)
            }
            let fields = byPage[index] ?? []
            guard scope == .edit || widgets.count == fields.count else { throw FormError.unmatchedAnswers }
            let byName = Dictionary(grouping: widgets, by: \.fieldName)
            var matched = Set<ObjectIdentifier>()
            for field in fields {
                let candidates = byName[field.fieldName, default: []].filter { overrideMatches(field, annotation: $0) }
                guard candidates.count == 1, let widget = candidates.first,
                      matched.insert(ObjectIdentifier(widget)).inserted else { throw FormError.unmatchedAnswers }
                let differs = field.buttonType != nil
                    ? (widget.buttonWidgetState == .onState) != field.buttonIsOn
                    : (widget.formAnswer ?? "") != (field.stringValue ?? "")
                if differs { changes.append((field, widget)) }
            }
        }
        return changes
    }

    static func flattenedData(from pdfData: Data,
                              pageOrder: [PageRef],
                              valueOverrides: [PDFFormValueOverride]? = nil) throws -> Data {
        guard let document = PDFDocument(data: pdfData), document.pageCount > 0 else {
            throw FormError.invalidPDF
        }
        guard document.pageCount == pageOrder.count else {
            throw FormError.pageOrderMismatch
        }

        if let valueOverrides {
            try applyAnswers(valueOverrides, to: document, includingOtherWidgets: true)
        }
        let output = NSMutableData()
        guard let consumer = CGDataConsumer(data: output as CFMutableData),
              var defaultMediaBox = document.page(at: 0)?.bounds(for: .mediaBox),
              let context = CGContext(consumer: consumer, mediaBox: &defaultMediaBox, nil) else {
            throw FormError.invalidPDF
        }

        for pageIndex in 0..<document.pageCount {
            guard let page = document.page(at: pageIndex) else {
                throw FormError.invalidPDF
            }
            let mediaBox = page.bounds(for: .mediaBox)
            context.beginPDFPage(pageInfo(mediaBox: mediaBox))
            let widgets = BakeStamp.userAnnotations(on: page).filter(\.isPDFWidget)
            // Never paint a stored prefill underneath the current selection.
            let selections = widgets.filter { $0.isSelectionButton || $0.singleChoiceValues != nil }
            let visible = selections.filter(\.isVisibleFormField)
            for widget in widgets where !widget.isVisibleFormField || widget.isSelectionButton
                || widget.singleChoiceValues != nil {
                page.removeAnnotation(widget)
            }
            // PDFKit paints text widgets along with the page. Resolve the answer
            // first and paint it just once, including when a prefill was cleared.
            // Draw in the widgets' unrotated coordinates. Restore rotation on the output page.
            let rotation = page.rotation
            if rotation != 0 { page.rotation = 0 }
            context.saveGState()
            page.draw(with: .mediaBox, to: context)
            context.restoreGState()
            if rotation != 0 { page.rotation = rotation }

            var drawnRadioGroups = Set<String>()
            for annotation in visible {
                guard shouldDraw(annotation, drawnRadioGroups: &drawnRadioGroups) else { continue }
                drawFlattenedValue(for: annotation, in: context)
            }
            context.endPDFPage()
        }
        context.closePDF()

        guard output.length > 0,
              let flattenedDocument = PDFDocument(data: output as Data),
              flattenedDocument.pageCount == document.pageCount else {
            throw FormError.invalidPDF
        }
        try restorePageDetails(from: document, to: flattenedDocument)
        // PDFKit may leave an in-use xref entry at byte zero after removing widgets.
        guard let serialized = PDFSerializer.data(from: flattenedDocument),
              let flattenedData = QPDFService.repaired(serialized) else {
            throw FormError.invalidPDF
        }
        return flattenedData
    }

    static func apply(_ changes: [(PDFFormValueOverride, PDFAnnotation)]) {
        // Clearing a sibling after selecting a radio button clears the parent's /V too.
        for (field, widget) in changes {
            if field.buttonType != nil {
                if !field.buttonIsOn { widget.buttonWidgetState = .offState }
            } else {
                widget.removeValue(forAnnotationKey: .appearanceDictionary)
                widget.widgetStringValue = field.stringValue
            }
        }
        for (field, widget) in changes where field.buttonType != nil && field.buttonIsOn {
            widget.buttonWidgetState = .onState
        }
    }

    private static func overrideMatches(_ override: PDFFormValueOverride,
                                        annotation: PDFAnnotation) -> Bool {
        guard override.fieldType == annotation.widgetFieldType.rawValue else { return false }
        if annotation.widgetFieldType == .button {
            guard override.buttonType == annotation.widgetControlType,
                  override.onState == annotation.buttonWidgetStateString else { return false }
        }
        if override.isChoice {
            guard override.choiceLabels == annotation.choices,
                  override.choiceValues == annotation.singleChoiceValues else { return false }
        }
        let lhs = override.bounds.standardized
        let rhs = annotation.bounds.standardized
        let tolerance: CGFloat = 0.5
        return abs(lhs.minX - rhs.minX) <= tolerance
            && abs(lhs.minY - rhs.minY) <= tolerance
            && abs(lhs.width - rhs.width) <= tolerance
            && abs(lhs.height - rhs.height) <= tolerance
    }

    static func displayValue(for annotation: PDFAnnotation) -> String {
        if annotation.widgetFieldType == .button {
            return annotation.buttonWidgetState == .onState ? "On" : "Off"
        }
        if annotation.widgetFieldType == .choice,
           let value = annotation.formAnswer, let index = annotation.singleChoiceValues?.firstIndex(of: value),
           let labels = annotation.choices { return labels[index] }
        return annotation.widgetStringValue ?? annotation.contents ?? ""
    }

    private static func drawFlattenedValue(for annotation: PDFAnnotation, in context: CGContext) {
        let rect = annotation.bounds.standardized
        guard rect.width > 2, rect.height > 2 else { return }
        if annotation.widgetFieldType == .button {
            drawButtonValue(annotation, in: rect, context: context)
            return
        }
        let value = displayValue(for: annotation).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        let fontSize = min(max(rect.height * 0.45, 9), 14)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize),
            .foregroundColor: NSColor.black
        ]
        let textRect = rect.insetBy(dx: 4, dy: max(2, (rect.height - fontSize) / 3))
        drawString(value, in: textRect, attributes: attributes, context: context)
    }

    private static func shouldDraw(_ annotation: PDFAnnotation, drawnRadioGroups: inout Set<String>) -> Bool {
        guard annotation.widgetFieldType == .button,
              annotation.widgetControlType == .radioButtonControl,
              annotation.buttonWidgetState == .onState else {
            return true
        }
        let group = annotation.fieldName ?? UUID().uuidString
        guard !drawnRadioGroups.contains(group) else { return false }
        drawnRadioGroups.insert(group)
        return true
    }

    private static func drawButtonValue(_ annotation: PDFAnnotation, in rect: CGRect, context: CGContext) {
        context.saveGState()
        context.setStrokeColor(NSColor.black.cgColor)
        context.setLineWidth(1)
        context.stroke(rect.insetBy(dx: 1, dy: 1))
        if annotation.buttonWidgetState == .onState {
            let mark = "✓"
            let attributes: [NSAttributedString.Key: Any] = [
                .font: NSFont.boldSystemFont(ofSize: min(rect.height * 0.72, 18)),
                .foregroundColor: NSColor.black
            ]
            drawString(mark, in: rect.insetBy(dx: 2, dy: 1), attributes: attributes, context: context)
        }
        context.restoreGState()
    }

    private static func restorePageDetails(from source: PDFDocument, to destination: PDFDocument) throws {
        guard source.pageCount == destination.pageCount else {
            throw FormError.invalidPDF
        }
        for pageIndex in 0..<source.pageCount {
            guard let sourcePage = source.page(at: pageIndex),
                  let destinationPage = destination.page(at: pageIndex) else {
                throw FormError.invalidPDF
            }
            for box in [PDFDisplayBox.cropBox, .bleedBox, .trimBox, .artBox] {
                destinationPage.setBounds(sourcePage.bounds(for: box), for: box)
            }
            destinationPage.rotation = sourcePage.rotation
            for annotation in sourcePage.annotations where !annotation.isPDFWidget {
                guard let copied = annotation.copy() as? PDFAnnotation else {
                    throw FormError.invalidPDF
                }
                destinationPage.addAnnotation(copied)
            }
        }
    }

    private static func drawString(_ value: String,
                                   in rect: CGRect,
                                   attributes: [NSAttributedString.Key: Any],
                                   context: CGContext) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        NSString(string: value).draw(in: rect, withAttributes: attributes)
        NSGraphicsContext.restoreGraphicsState()
    }

    private static func pageInfo(mediaBox: CGRect) -> CFDictionary {
        var box = mediaBox
        let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size) as CFData
        return [kCGPDFContextMediaBox as String: boxData] as CFDictionary
    }

    private static let unsupportedDynamicFormMarkers = [
        Data("/XFA".utf8),
        Data("/JavaScript".utf8),
        Data("/JS".utf8)
    ]
}

extension PDFAnnotation {
    /// PDFKit's shouldDisplay can still be true for /Hidden and /NoView annotations.
    var isVisibleFormField: Bool {
        let flags = (value(forAnnotationKey: .flags) as? NSNumber)?.intValue ?? 0
        return shouldDisplay && flags & (1 | 2 | 32) == 0
    }

    var isSelectionButton: Bool {
        widgetFieldType == .button
            && (widgetControlType == .checkBoxControl || widgetControlType == .radioButtonControl)
    }

    var singleChoiceValues: [String]? {
        guard widgetFieldType == .choice, let choices, !choices.isEmpty else { return nil }
        let flags = (value(forAnnotationKey: .widgetFieldFlags) as? NSNumber)?.intValue ?? 0
        guard flags & (1 << 21) == 0 else { return nil } // MultiSelect uses an array of values.
        let tokens = values.flatMap { $0.isEmpty ? nil : $0 } ?? choices
        guard choices.count == tokens.count, Set(tokens).count == tokens.count else { return nil }
        return tokens
    }

    var formAnswer: String? {
        guard let values = singleChoiceValues, let labels = choices else { return widgetStringValue }
        let token = value(forAnnotationKey: .widgetValue) as? String ?? widgetStringValue ?? ""
        if values.contains(token) || token.isEmpty { return token }
        guard let index = labels.firstIndex(of: token), labels.lastIndex(of: token) == index else { return token }
        return values[index]
    }

    var isSupportedFormAnswer: Bool {
        widgetFieldType == .text || isSelectionButton || singleChoiceValues != nil
    }

    var isPDFWidget: Bool {
        type == "Widget" || !widgetFieldType.rawValue.isEmpty
    }
}
