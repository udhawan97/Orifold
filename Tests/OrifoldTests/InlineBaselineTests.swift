import PDFKit
import XCTest
@testable import Orifold

final class InlineBaselineTests: XCTestCase {
    private func workspace() throws -> WorkspaceViewModel {
        let data = EditingFixturePDFBuilder.makePDF(runs: [
            .init(string: "One PAGE 1", origin: CGPoint(x: 65, y: 690), fontSize: 22),
            .init(string: "Cedar river runs east.", origin: CGPoint(x: 65, y: 640), fontSize: 22),
            .init(string: "Fictional review", origin: CGPoint(x: 65, y: 540), fontSize: 22)
        ])
        let file = FileWrapper(regularFileWithContents: data)
        file.preferredFilename = "Placement.pdf"
        let document = try WorkspaceDocument(testingFile: file, contentType: .pdf, filename: "Placement.pdf")
        return WorkspaceViewModel(document: document, processingEngine: PDFiumProcessingEngine())
    }

    /// Inspect the ink, since the original text is still extractable behind a visual replacement.
    private func ink(_ page: PDFPage, at baseline: Int, left: Int = 65, width: Int = 60) throws -> CGRect {
        let region = CGRect(x: left - 6, y: baseline - 12, width: width + 6, height: 40)
        let pixels = Int(region.width) * 2
        let ctx = try XCTUnwrap(CGContext(data: nil, width: pixels, height: 80, bitsPerComponent: 8,
                                          bytesPerRow: pixels, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0))
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: pixels, height: 80))
        ctx.scaleBy(x: 2, y: 2)
        ctx.translateBy(x: -region.minX, y: -region.minY)
        page.draw(with: .mediaBox, to: ctx)
        let bytes = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var bounds = CGRect.null
        for row in 0..<80 {
            for col in 0..<pixels where bytes[row * pixels + col] < 128 {
                bounds = bounds.union(CGRect(x: col, y: row, width: 1, height: 1))
            }
        }
        XCTAssertFalse(bounds.isNull)
        return bounds
    }

    @discardableResult
    private func edit(_ model: WorkspaceViewModel, to text: String) throws -> PDFTextEditOperation {
        let page = try XCTUnwrap(model.loadedPDFs.first?.1.page(at: 0))
        let target = try XCTUnwrap(model.editableTextBlock(
            at: CGPoint(x: 85, y: 648), on: page, in: model.combinedPDF))
        let block = target.block
        XCTAssertTrue(model.applyInlineTextEdit(
            pageRef: target.pageRef, sourceBlock: block, replacementText: text,
            editedBounds: block.bounds, fontName: block.fontName, fontSize: block.fontSize,
            textColor: block.textColor.nsColor, alignment: .left))
        let operations = try XCTUnwrap(model.document.workspace.pageEditStates.first?.operations)
        XCTAssertEqual(operations.count, 1)
        return try XCTUnwrap(operations.first)
    }

    func testAutomaticOriginSurvivesCodingAndWrapWithoutMovingEraseArea() throws {
        let model = try workspace()
        let first = try edit(model, to: "Maple river runs east.")
        let anchor = try XCTUnwrap(first.sourceGlyphOrigin)
        XCTAssertEqual(anchor.x, 65, accuracy: 0.01)
        XCTAssertEqual(anchor.y, 640, accuracy: 0.01)
        let restored = try JSONDecoder().decode(PDFTextEditOperation.self, from: JSONEncoder().encode(first))
        XCTAssertEqual(restored.sourceGlyphOrigin, anchor)
        let wrapped = try edit(model, to: "Maple river runs east. The trail continues along the river.")
        XCTAssertGreaterThan(wrapped.editedBounds.height, first.editedBounds.height)
        XCTAssertEqual(wrapped.editedBounds.minX, first.editedBounds.minX, accuracy: 0.01)
        XCTAssertEqual(wrapped.editedBounds.maxY, first.editedBounds.maxY, accuracy: 0.01)
        XCTAssertEqual(wrapped.sourceLineBounds, first.sourceLineBounds)
        let live = try XCTUnwrap(model.loadedPDFs.first?.1)
        let data = try XCTUnwrap(PDFSerializer.data(from: live))
        let words = PDFTextAnalysisEngine.readingOrderText(data: data, pageIndex: 0)
        XCTAssertTrue(words.contains("The trail continues along the river."), words)
        XCTAssertTrue(words.contains("Fictional review"), words)
    }

    func testExplicitPlacementAndMissingOrOutlyingOriginsKeepBox() throws {
        let model = try workspace()
        let page = try XCTUnwrap(model.loadedPDFs.first?.1.page(at: 0))
        let original = try edit(model, to: "Cedar river runs west.")
        func measure(_ edit: PDFTextEditOperation) -> CGRect {
            PDFEditedPageRenderer.measuredBounds(for: edit, pageBounds: page.bounds(for: .cropBox), sourcePage: page)
        }
        var shifted = original
        shifted.editedBounds = shifted.editedBounds.offsetBy(dx: 4, dy: -5)
        for key in [\PDFTextEditOperation.didManuallyReposition, \.didManuallyResizeHeight,
                    \.didManuallyResizeWidth, \.didManuallyChangeStyle, \.didApplyMatchedGeometry, \.isInsertion] {
            var operation = shifted
            operation[keyPath: key] = true
            XCTAssertEqual(measure(operation), shifted.editedBounds)
        }
        var legacy = shifted
        legacy.sourceGlyphOrigin = nil
        let decoded = try JSONDecoder().decode(PDFTextEditOperation.self, from: JSONEncoder().encode(legacy))
        XCTAssertEqual(measure(decoded), shifted.editedBounds)
        legacy.sourceGlyphOrigin = .zero
        XCTAssertEqual(measure(legacy), shifted.editedBounds)
        page.rotation = 90
        XCTAssertEqual(measure(shifted), shifted.editedBounds)
    }

    func testLeadingSpacesRemainAnIntentionalIndent() throws {
        let model = try workspace()
        let first = try edit(model, to: "Cedar river runs west.")
        let shifted = try edit(model, to: "  Cedar river runs west.")
        XCTAssertEqual(shifted.editedBounds.minX, first.editedBounds.minX, accuracy: 0.01)
        let page = try XCTUnwrap(model.loadedPDFs.first?.1.page(at: 0))
        XCTAssertGreaterThan(try ink(page, at: 640).minX, 24)
    }

    func testEditAndReeditPreserveVisiblePrefixAndNeighborsAfterExport() throws {
        let model = try workspace()
        let source = try XCTUnwrap(model.loadedPDFs.first?.1.page(at: 0))
        let baselines = [690, 640, 540]
        let before = try baselines.map { try ink(source, at: $0) }
        for replacement in ["Cedar river runs west.", "Cedar river runs north."] {
            let operation = try edit(model, to: replacement)
            XCTAssertEqual(operation.sourceText, "Cedar river runs east.")
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).pdf")
            defer { try? FileManager.default.removeItem(at: url) }
            XCTAssertTrue(model.saveFlattenedPDF(to: url))
            let data = try Data(contentsOf: url)
            let pdf = try XCTUnwrap(PDFDocument(data: data))
            let page = try XCTUnwrap(pdf.page(at: 0))
            let words = PDFTextAnalysisEngine.readingOrderText(data: data, pageIndex: 0)
            XCTAssertTrue(words.contains(replacement), words)
            for (baseline, reference) in zip(baselines, before) {
                let after = try ink(page, at: baseline)
                XCTAssertEqual(after.minX, reference.minX, accuracy: 1)
                XCTAssertEqual(after.minY, reference.minY, accuracy: 1)
                XCTAssertEqual(after.maxY, reference.maxY, accuracy: 1)
            }
        }
    }
}
