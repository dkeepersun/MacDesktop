import ControllerCore
import CoreGraphics
import Testing

// MARK: - Where the main window puts its host cards (DKS-544)

@Test func hostCardGridFitsAsManyColumnsAsTheWidthHolds() {
    // The default window: two columns of the scroll view's 628 pt.
    let window = HostCardGrid(width: 628, cardCount: 8)
    #expect(window.columns == 2)
    #expect(window.columnWidth == 308)
    #expect(window.leading == 0)

    // The smallest window: one column, as wide as it is.
    let narrow = HostCardGrid(width: 328, cardCount: 8)
    #expect(narrow.columns == 1)
    #expect(narrow.columnWidth == 328)

    // Narrower than a card: still one column, squeezed rather than overflowing.
    let squeezed = HostCardGrid(width: 200, cardCount: 3)
    #expect(squeezed.columns == 1)
    #expect(squeezed.columnWidth == 200)

    // A wide window: more columns, none narrower than the minimum.
    let wide = HostCardGrid(width: 1900, cardCount: 20)
    #expect(wide.columns == 6)
    #expect(wide.columnWidth >= HostCardGrid.minimumColumnWidth)
    #expect(wide.contentWidth <= 1900)
}

@Test func aShortHostListSitsInTheMiddleOfAWideWindow() {
    // Two hosts: two columns, no wider than the maximum, centred.
    let two = HostCardGrid(width: 1068, cardCount: 2)
    #expect(two.columns == 2)
    #expect(two.columnWidth == HostCardGrid.maximumColumnWidth)
    #expect(two.contentWidth == 812)
    #expect(two.leading == 128)

    // One host never gets more than one column.
    let one = HostCardGrid(width: 1068, cardCount: 1)
    #expect(one.columns == 1)
    #expect(one.leading == (1068 - HostCardGrid.maximumColumnWidth) / 2)

    // No hosts: the empty state shows instead, but the arithmetic stays sound.
    let none = HostCardGrid(width: 628, cardCount: 0)
    #expect(none.columns == 1)
    #expect(none.frames(heights: []).isEmpty)
    #expect(none.height(heights: []) == 0)
}

@Test func everyCardOfARowIsAsTallAsTheTallestAndStartsAtItsTop() {
    let grid = HostCardGrid(width: 628, cardCount: 5)
    let frames = grid.frames(heights: [300, 340, 320, 310, 290])
    #expect(frames.map(\.minY) == [0, 0, 352, 352, 684])
    #expect(frames.map(\.height) == [340, 340, 320, 320, 290])
    #expect(frames.map(\.minX) == [0, 320, 0, 320, 0])
    #expect(frames.allSatisfy { $0.width == 308 })
    #expect(grid.height(heights: [300, 340, 320, 310, 290]) == 974)
}

/// SwiftUI measures the largest size a view can take with an unbounded width; the grid must not trap on it.
@Test func hostCardGridSurvivesAnUnboundedWidth() {
    let unbounded = HostCardGrid(width: .infinity, cardCount: 3)
    #expect(unbounded.columns == 3)
    #expect(unbounded.columnWidth == HostCardGrid.maximumColumnWidth)
    #expect(unbounded.leading == 0)
    #expect(HostCardGrid(width: .nan, cardCount: 2).columns == 2)
    #expect(HostCardGrid(width: -10, cardCount: 2).columnWidth == 0)
}
