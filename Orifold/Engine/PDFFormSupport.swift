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

    var isSupportedAnswer: Bool {
        fieldType == PDFAnnotationWidgetSubtype.text.rawValue || buttonType == .checkBoxControl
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

    static func scan(documents: [(MemberDocument, PDFDocument)], pageOrder: [PageRef]) -> PDFFormSummary {
        var fields: [PDFFormField] = []
        var hasUnsupportedDynamicFeatures = false
        for (member, pdf) in documents {
            hasUnsupportedDynamicFeatures = hasUnsupportedDynamicFeatures || containsUnsupportedDynamicFeatures(in: pdf)
            for pageIndex in 0..<pdf.pageCount {
                guard member.pageRefs.indices.contains(pageIndex),
                      let page = pdf.page(at: pageIndex),
                      let pageRef = pageOrder.first(where: { $0.id == member.pageRefs[pageIndex] }) else {
                    continue
                }
                for (annotationIndex, annotation) in page.annotations.enumerated() where annotation.isPDFWidget {
                    fields.append(PDFFormField(
                        id: "\(pageRef.id.uuidString)-\(annotation.fieldName ?? "\(annotationIndex)")",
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
                    stringValue: annotation.widgetStringValue,
                    buttonType: annotation.widgetFieldType == .button ? annotation.widgetControlType : nil,
                    onState: annotation.widgetFieldType == .button ? annotation.buttonWidgetStateString : nil,
                    buttonIsOn: annotation.buttonWidgetState == .onState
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
    static func separateMemberFields(_ documents: [(MemberDocument, PDFDocument)]) {
        guard documents.count > 1 else { return }
        let groups = documents.map { _, pdf in
            (0..<pdf.pageCount).compactMap { pdf.page(at: $0) }
                .flatMap { BakeStamp.userAnnotations(on: $0) }.filter(\.isPDFWidget)
        }
        var reserved = Set(groups.joined().compactMap(\.fieldName))
        var seen = Set<String>()
        for widgets in groups {
            for (name, fields) in Dictionary(grouping: widgets, by: \.fieldName) {
                guard let name, !name.isEmpty, !seen.insert(name).inserted,
                      fields.allSatisfy(\.isSupportedFormAnswer) else { continue }
                var suffix = 2
                while !reserved.insert("\(name) (\(suffix))").inserted { suffix += 1 }
                for widget in fields { widget.fieldName = "\(name) (\(suffix))" }
            }
        }
    }

    static func verifiedEditableData(_ data: Data, expected: [PDFFormValueOverride]) throws -> Data {
        let answers = expected.filter(\.isSupportedAnswer)
        guard !answers.isEmpty else { return data }
        var result = data
        // Never synthesize a hierarchy for repeated names, signatures or group controls.
        if answers.count == expected.count,
           Set(answers.compactMap(\.fieldName).filter { !$0.isEmpty }).count == answers.count {
            guard let indexed = QPDFService.indexingFormWidgets(in: data, count: answers.count) else {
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
        let answers = supportedAnswers(in: member)
        guard let data = PDFSerializer.data(from: member) else { return nil }
        guard !answers.isEmpty else { return data }
        guard let copy = PDFDocument(data: data), copy.pageCount == member.pageCount,
              let changed = try? applyAnswers(answers, to: copy) else { return nil }
        guard changed else { return data }
        guard let repaired = PDFSerializer.data(from: copy),
              let reopened = PDFDocument(data: repaired), reopened.pageCount == member.pageCount,
              (try? applyAnswers(answers, to: reopened)) == false else { return nil }
        return repaired
    }

    @discardableResult
    static func applyAnswers(_ answers: [PDFFormValueOverride], to copy: PDFDocument,
                             includingOtherWidgets: Bool = false) throws -> Bool {
        let changes = try answerChanges(answers, in: copy, scope: includingOtherWidgets ? .all : .supported)
        for (field, widget) in changes { apply(field, to: widget) }
        return !changes.isEmpty
    }

    enum AnswerScope { case supported, all, reset }

    /// Validate the entire change before writing. Only Reset addresses a subset of fields.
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
            guard scope == .reset || widgets.count == fields.count else { throw FormError.unmatchedAnswers }
            let byName = Dictionary(grouping: widgets, by: \.fieldName)
            var matched = Set<ObjectIdentifier>()
            for field in fields {
                let candidates = byName[field.fieldName, default: []].filter { overrideMatches(field, annotation: $0) }
                guard candidates.count == 1, let widget = candidates.first,
                      matched.insert(ObjectIdentifier(widget)).inserted else { throw FormError.unmatchedAnswers }
                let differs = field.buttonType != nil
                    ? (widget.buttonWidgetState == .onState) != field.buttonIsOn
                    : (widget.widgetStringValue ?? "") != (field.stringValue ?? "")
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
            // The checkmark below replaces the original appearance, which may still show a prefill.
            for widget in widgets where widget.widgetFieldType == .button
                && widget.widgetControlType == .checkBoxControl {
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
            for annotation in widgets where annotation.widgetFieldType != .text {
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
        guard let flattenedData = PDFSerializer.data(from: flattenedDocument) else {
            throw FormError.invalidPDF
        }
        return flattenedData
    }

    static func apply(_ override: PDFFormValueOverride, to annotation: PDFAnnotation) {
        if annotation.widgetFieldType == .button {
            annotation.buttonWidgetState = override.buttonIsOn ? .onState : .offState
        } else {
            if annotation.widgetFieldType == .text, annotation.widgetStringValue != override.stringValue {
                annotation.removeValue(forAnnotationKey: .appearanceDictionary)
            }
            annotation.widgetStringValue = override.stringValue
        }
    }

    private static func overrideMatches(_ override: PDFFormValueOverride,
                                        annotation: PDFAnnotation) -> Bool {
        guard override.fieldType == annotation.widgetFieldType.rawValue else { return false }
        if annotation.widgetFieldType == .button {
            guard override.buttonType == annotation.widgetControlType,
                  override.onState == annotation.buttonWidgetStateString else { return false }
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

    private static func containsUnsupportedDynamicFeatures(in document: PDFDocument) -> Bool {
        guard let data = document.dataRepresentation() else { return false }
        return containsUnsupportedDynamicFeatures(in: data)
    }

    private static let unsupportedDynamicFormMarkers = [
        Data("/XFA".utf8),
        Data("/JavaScript".utf8),
        Data("/JS".utf8)
    ]
}

extension PDFAnnotation {
    var isSupportedFormAnswer: Bool {
        widgetFieldType == .text || (widgetFieldType == .button && widgetControlType == .checkBoxControl)
    }

    var isPDFWidget: Bool {
        type == "Widget" || !widgetFieldType.rawValue.isEmpty
    }
}
