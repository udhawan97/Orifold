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

struct PDFFormValueOverride: Equatable {
    var pageIndex: Int
    var fieldName: String?
    var fieldType: String
    var bounds: CGRect
    var stringValue: String?
    var buttonIsOn: Bool
}

enum PDFFormSupport {
    enum FormError: LocalizedError, Equatable {
        case invalidPDF
        case pageOrderMismatch

        var errorDescription: String? {
            switch self {
            case .invalidPDF:
                return L10n.string("error.form.invalidPDF")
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

    static func valueOverrides(in document: PDFDocument) -> [PDFFormValueOverride] {
        var overrides: [PDFFormValueOverride] = []
        var exportPageIndex = 0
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
                    buttonIsOn: annotation.buttonWidgetState == .onState
                )
            }
            exportPageIndex += 1
        }
        return overrides
    }

    static func textAnswers(in document: PDFDocument) -> [PDFFormValueOverride] {
        valueOverrides(in: document).filter { $0.fieldType == PDFAnnotationWidgetSubtype.text.rawValue }
    }

    /// Once a member page is shared with the canvas, PDFKit can serialize the
    /// original AcroForm value even though the live widget reports the edit.
    /// Repair only mismatches, on a private document that owns its pages.
    static func serializedMemberData(from member: PDFDocument) -> Data? {
        let answers = textAnswers(in: member)
        guard let data = PDFSerializer.data(from: member) else { return nil }
        guard !answers.isEmpty else { return data }
        guard let copy = PDFDocument(data: data), copy.pageCount == member.pageCount,
              let changed = try? applyTextAnswers(answers, to: copy) else { return nil }
        guard changed else { return data }
        guard let repaired = PDFSerializer.data(from: copy),
              let reopened = PDFDocument(data: repaired), reopened.pageCount == member.pageCount,
              (try? applyTextAnswers(answers, to: reopened)) == false else { return nil }
        return repaired
    }

    /// For detached copies only. Never transfer an answer by field name alone.
    @discardableResult
    static func applyTextAnswers(_ answers: [PDFFormValueOverride], to copy: PDFDocument) throws -> Bool {
        var changed = false
        for (pageIndex, fields) in Dictionary(grouping: answers, by: \.pageIndex) {
            guard let page = copy.page(at: pageIndex) else { throw FormError.pageOrderMismatch }
            let widgets = BakeStamp.userAnnotations(on: page).filter { $0.isPDFWidget && $0.widgetFieldType == .text }
            guard widgets.count == fields.count else { throw FormError.invalidPDF }
            for (field, widget) in zip(fields, widgets) {
                guard overrideMatches(field, annotation: widget) else { throw FormError.invalidPDF }
                if (widget.widgetStringValue ?? "") != (field.stringValue ?? "") {
                    apply(field, to: widget)
                    changed = true
                }
            }
        }
        return changed
    }

    static func flattenedData(from pdfData: Data,
                              pageOrder: [PageRef],
                              valueOverrides: [PDFFormValueOverride] = []) throws -> Data {
        guard let document = PDFDocument(data: pdfData), document.pageCount > 0 else {
            throw FormError.invalidPDF
        }
        guard document.pageCount == pageOrder.count else {
            throw FormError.pageOrderMismatch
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
            var unmatchedOverrideIndices = IndexSet(
                valueOverrides.indices.filter { valueOverrides[$0].pageIndex == pageIndex }
            )
            for (widgetIndex, annotation) in widgets.enumerated() {
                let matchingOverrideIndex = unmatchedOverrideIndices.first { overrideIndex in
                    overrideMatches(valueOverrides[overrideIndex], annotation: annotation)
                } ?? (unmatchedOverrideIndices.contains(widgetIndex) ? widgetIndex : unmatchedOverrideIndices.first)
                if let matchingOverrideIndex {
                    apply(valueOverrides[matchingOverrideIndex], to: annotation)
                    unmatchedOverrideIndices.remove(matchingOverrideIndex)
                }
            }
            // PDFKit paints text widgets along with the page. Resolve the answer
            // first and paint it just once, including when a prefill was cleared.
            context.saveGState()
            page.draw(with: .mediaBox, to: context)
            context.restoreGState()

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
        try copyNonWidgetAnnotations(from: document, to: flattenedDocument)
        guard let flattenedData = PDFSerializer.data(from: flattenedDocument) else {
            throw FormError.invalidPDF
        }
        return flattenedData
    }

    private static func apply(_ override: PDFFormValueOverride, to annotation: PDFAnnotation) {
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
        guard override.fieldName == annotation.fieldName,
              override.fieldType == annotation.widgetFieldType.rawValue else { return false }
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

    private static func copyNonWidgetAnnotations(from source: PDFDocument, to destination: PDFDocument) throws {
        guard source.pageCount == destination.pageCount else {
            throw FormError.invalidPDF
        }
        for pageIndex in 0..<source.pageCount {
            guard let sourcePage = source.page(at: pageIndex),
                  let destinationPage = destination.page(at: pageIndex) else {
                throw FormError.invalidPDF
            }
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
    var isPDFWidget: Bool {
        type == "Widget" || !widgetFieldType.rawValue.isEmpty
    }
}
