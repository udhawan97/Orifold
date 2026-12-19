import Foundation
@testable import Orifold

enum PDFTextTestSupport {
    /// Returns PDFium-backed reading-order text instead of PDFKit's unstable
    /// `PDFPage.string` / `PDFPage.attributedString` extraction.
    static func readingOrderText(in data: Data, pageIndex: Int) -> String {
        PDFTextAnalysisEngine.readingOrderText(data: data, pageIndex: pageIndex)
    }
}
