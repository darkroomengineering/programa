import CoreGraphics

// Scrollback viewport rules for the terminal scroll wrapper.
//
// The wrapper's document view is not flipped: the live bottom is clip origin
// y == 0 and the origin grows toward older scrollback. Ghostty reports its
// scrollbar from the top (offset 0 is the oldest row). Every "is this the live
// bottom" decision goes through the bottom-relative helpers below so the two
// coordinate systems are never mixed.

extension GhosttyScrollbar {
    init(total: UInt64, offset: UInt64, len: UInt64) {
        self.total = total
        self.offset = offset
        self.len = len
    }

    /// Rows between the viewport's bottom edge and the live bottom.
    var rowsBelowViewport: UInt64 {
        let visibleRows = min(total, len)
        let lastTopRow = total - visibleRows
        return lastTopRow - min(offset, lastTopRow)
    }

    /// Whether the viewport reaches the live bottom of scrollback.
    var isAtBottom: Bool {
        rowsBelowViewport == 0
    }
}

enum TerminalScrollbackViewport {
    /// Whether a scrollbar packet may move the AppKit viewport.
    ///
    /// While the user reviews scrollback a packet that reports the live bottom
    /// is passive churn and must not pull the viewport away. A packet that
    /// reports a non-bottom position is Ghostty's authoritative answer (for
    /// example after a pane resize reflowed the history), so the viewport
    /// follows it.
    static func shouldSynchronizeViewport(
        isReviewingScrollback: Bool,
        isExplicitScrollbarSync: Bool,
        scrollbarIsAtBottom: Bool
    ) -> Bool {
        isExplicitScrollbarSync || !isReviewingScrollback || !scrollbarIsAtBottom
    }

    /// Clamps a clip origin captured before layout into the range the document
    /// allows after layout, so a pane resize cannot leave the viewport past an
    /// edge.
    static func clampedOriginY(
        _ originY: CGFloat,
        documentHeight: CGFloat,
        viewportHeight: CGFloat
    ) -> CGFloat {
        min(max(originY, 0), max(0, documentHeight - viewportHeight))
    }

    /// Distance from the live bottom of a non-flipped clip view, in points.
    static func distanceFromBottom(clipOriginY: CGFloat) -> CGFloat {
        max(clipOriginY, 0)
    }
}
