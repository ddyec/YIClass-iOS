import Foundation
import Testing
@testable import YIClassCore

@Test func pdfGridLayoutRejectsCollinearHeaders() {
    let boxes = Array(repeating: PDFGridHeaderBox(midX: 120, maxY: 40), count: 7)
    #expect(PDFGridLayout(headerBoxes: boxes) == nil)
}

@Test func pdfGridLayoutRejectsSubPointAndMinimumBoundarySpacing() {
    let tinySpacingBoxes = (0..<7).map { index in
        PDFGridHeaderBox(midX: 100 + Double(index) * 1e-20, maxY: 40)
    }
    #expect(PDFGridLayout(headerBoxes: tinySpacingBoxes) == nil)

    let halfPointBoxes = (0..<7).map { index in
        PDFGridHeaderBox(midX: 100 + Double(index) * 0.5, maxY: 40)
    }
    #expect(PDFGridLayout(headerBoxes: halfPointBoxes) == nil)

    let exactOnePointBoxes = (0..<7).map { index in
        PDFGridHeaderBox(midX: 100 + Double(index) * 1.0, maxY: 40)
    }
    #expect(PDFGridLayout(headerBoxes: exactOnePointBoxes) == nil)
}

@Test func pdfGridLayoutRejectsNonFiniteAndOverflowingHeaderCoordinates() {
    var nanMidX = (0..<7).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    nanMidX[3] = PDFGridHeaderBox(midX: .nan, maxY: 40)
    #expect(PDFGridLayout(headerBoxes: nanMidX) == nil)

    var infMidX = (0..<7).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    infMidX[6] = PDFGridHeaderBox(midX: .infinity, maxY: 40)
    #expect(PDFGridLayout(headerBoxes: infMidX) == nil)

    var negInfMidX = (0..<7).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    negInfMidX[0] = PDFGridHeaderBox(midX: -.infinity, maxY: 40)
    #expect(PDFGridLayout(headerBoxes: negInfMidX) == nil)

    var nanMaxY = (0..<7).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    nanMaxY[2] = PDFGridHeaderBox(midX: 160, maxY: .nan)
    #expect(PDFGridLayout(headerBoxes: nanMaxY) == nil)

    var infMaxY = (0..<7).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    infMaxY[5] = PDFGridHeaderBox(midX: 400, maxY: .infinity)
    #expect(PDFGridLayout(headerBoxes: infMaxY) == nil)

    let overflowSpacingBoxes = [
        PDFGridHeaderBox(midX: -Double.greatestFiniteMagnitude, maxY: 40),
        PDFGridHeaderBox(midX: -100, maxY: 40),
        PDFGridHeaderBox(midX: -50, maxY: 40),
        PDFGridHeaderBox(midX: 0, maxY: 40),
        PDFGridHeaderBox(midX: 50, maxY: 40),
        PDFGridHeaderBox(midX: 100, maxY: 40),
        PDFGridHeaderBox(midX: Double.greatestFiniteMagnitude, maxY: 40)
    ]
    #expect(PDFGridLayout(headerBoxes: overflowSpacingBoxes) == nil)
}

@Test func pdfGridLayoutRejectsWrongHeaderCount() {
    let sixBoxes = (0..<6).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    let eightBoxes = (0..<8).map { PDFGridHeaderBox(midX: Double($0) * 80, maxY: 40) }
    #expect(PDFGridLayout(headerBoxes: []) == nil)
    #expect(PDFGridLayout(headerBoxes: sixBoxes) == nil)
    #expect(PDFGridLayout(headerBoxes: eightBoxes) == nil)
}

@Test func pdfGridLayoutAssignsColumnsForValidAndUnsortedHeaders() throws {
    let unsortedBoxes = [
        PDFGridHeaderBox(midX: 340, maxY: 42),
        PDFGridHeaderBox(midX: 100, maxY: 38),
        PDFGridHeaderBox(midX: 580, maxY: 45),
        PDFGridHeaderBox(midX: 260, maxY: 41),
        PDFGridHeaderBox(midX: 500, maxY: 44),
        PDFGridHeaderBox(midX: 180, maxY: 39),
        PDFGridHeaderBox(midX: 420, maxY: 43)
    ]
    let layout = try #require(PDFGridLayout(headerBoxes: unsortedBoxes))
    #expect(layout.spacing == 80)
    #expect(layout.left == 60)
    #expect(layout.headerMaxY == 45)

    for column in 0..<7 {
        let center = 100 + Double(column) * 80
        #expect(layout.columnIndex(forMidX: center) == column)
        #expect(layout.columnIndex(forMidX: center - 39.9) == column)
        #expect(layout.columnIndex(forMidX: center + 39.9) == column)
    }

    // Out-of-range coordinates return nil instead of trapping or mapping into 0..<7.
    #expect(layout.columnIndex(forMidX: 59.9) == nil)
    #expect(layout.columnIndex(forMidX: 620.0) == nil)
    #expect(layout.columnIndex(forMidX: -1e300) == nil)
    #expect(layout.columnIndex(forMidX: 1e300) == nil)
    #expect(layout.columnIndex(forMidX: Double.greatestFiniteMagnitude) == nil)
    #expect(layout.columnIndex(forMidX: -Double.greatestFiniteMagnitude) == nil)
    #expect(layout.columnIndex(forMidX: .nan) == nil)
    #expect(layout.columnIndex(forMidX: .infinity) == nil)
    #expect(layout.columnIndex(forMidX: -.infinity) == nil)
}

@Test func pdfGridLayoutAcceptsNarrowValidTimetableSpacing() throws {
    let narrowBoxes = (0..<7).map { index in
        PDFGridHeaderBox(midX: 10 + Double(index) * 1.5, maxY: 20)
    }
    let layout = try #require(PDFGridLayout(headerBoxes: narrowBoxes))
    #expect(layout.spacing == 1.5)
    #expect(layout.columnIndex(forMidX: 10) == 0)
    #expect(layout.columnIndex(forMidX: 19) == 6)
}
