import Foundation

/// Decides when a surface-size write can be withheld during an interactive resize.
///
/// Ghostty's `set_size` drives both the renderer's pixel size and the PTY
/// geometry, so every forwarded pixel change can raise a SIGWINCH and make a
/// full-screen program repaint. While a window edge, split divider or sidebar
/// is being dragged, pixel changes that cannot move the terminal grid are
/// withheld; the exact final size is applied once the interaction ends.
enum TerminalResizeCoalescing {
    /// The surface's applied grid and pixel size, as reported by Ghostty.
    struct AppliedGrid: Equatable {
        var columns: UInt32
        var rows: UInt32
        var widthPx: UInt32
        var heightPx: UInt32
        var cellWidthPx: UInt32
        var cellHeightPx: UInt32
    }

    /// Whether size writes are currently held to cell boundaries.
    static func shouldCoalescePixelOnlyResize(
        windowLiveResizeActive: Bool,
        interactiveGeometryResizeActive: Bool,
        bypass: Bool
    ) -> Bool {
        (windowLiveResizeActive || interactiveGeometryResizeActive) && !bypass
    }

    /// Whether moving from `applied` to the target pixel size provably keeps the
    /// terminal on the same grid.
    ///
    /// Ghostty centers the grid inside the surface, so the padding left in the
    /// applied size is not known exactly. The check therefore holds only when
    /// every padding value compatible with the applied grid also keeps the
    /// target on the same grid, and answers `false` (apply) whenever it cannot
    /// be sure.
    static func isSameGridPixelChange(
        from applied: AppliedGrid,
        targetWidthPx: UInt32,
        targetHeightPx: UInt32
    ) -> Bool {
        guard applied.columns > 0, applied.rows > 0,
              applied.cellWidthPx > 0, applied.cellHeightPx > 0 else {
            return false
        }
        return !mayChangeGrid(
            currentCount: UInt64(applied.columns),
            currentPixels: UInt64(applied.widthPx),
            cellPixels: UInt64(applied.cellWidthPx),
            targetPixels: UInt64(targetWidthPx)
        ) && !mayChangeGrid(
            currentCount: UInt64(applied.rows),
            currentPixels: UInt64(applied.heightPx),
            cellPixels: UInt64(applied.cellHeightPx),
            targetPixels: UInt64(targetHeightPx)
        )
    }

    private static func mayChangeGrid(
        currentCount: UInt64,
        currentPixels: UInt64,
        cellPixels: UInt64,
        targetPixels: UInt64
    ) -> Bool {
        let currentGridPixels = currentCount * cellPixels
        guard targetPixels >= currentGridPixels else { return true }

        let nextGridPixels = currentGridPixels + cellPixels
        let paddingLower = currentPixels >= nextGridPixels ? currentPixels - nextGridPixels + 1 : 0
        let paddingUpper = currentPixels > currentGridPixels ? currentPixels - currentGridPixels : 0
        let unchangedLower = targetPixels >= nextGridPixels ? targetPixels - nextGridPixels + 1 : 0
        let unchangedUpper = targetPixels - currentGridPixels
        return unchangedLower > paddingLower || unchangedUpper < paddingUpper
    }
}
