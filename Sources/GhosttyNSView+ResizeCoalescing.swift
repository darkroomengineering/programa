import AppKit
import Bonsplit

// Pixel-only resize coalescing for the surface view.
//
// While a window edge, split divider or sidebar is dragged, a size write that
// cannot change the terminal grid is withheld from Ghostty so the PTY sees one
// SIGWINCH per cell change instead of one per pixel. Withheld writes keep the
// drawable size and Ghostty's size on the same value, and the exact final size
// is applied when the interaction ends.

extension GhosttyNSView {
    /// How long the layout must stay quiet before a withheld size is applied.
    ///
    /// SHORTCUT: Bonsplit divider drags and the native sidebar divider expose no
    /// end-of-drag callback to this target, so the final size is applied after a
    /// quiet period instead of on mouse-up. Ceiling: the exact size lands up to
    /// this long after the last drag tick. Upgrade: flush from a real drag-end
    /// edge once Bonsplit reports one.
    private static let coalescedSurfaceSizeSettleDelay: TimeInterval = 0.12

    private static let viewsWithWithheldSurfaceSize = NSHashTable<GhosttyNSView>.weakObjects()

    /// Returns `true` after scheduling the flush when the size write should be
    /// withheld. The cheap same-grid check runs first, so ordinary layout and
    /// typing never evaluate the interaction gate.
    func shouldWithholdPixelOnlyResize(
        terminalSurface: TerminalSurface,
        window: NSWindow,
        backingSize: CGSize,
        xScale: CGFloat,
        yScale: CGFloat,
        bypass: Bool
    ) -> Bool {
        guard !bypass,
              terminalSurface.isSameGridPixelResize(backingSize: backingSize, xScale: xScale, yScale: yScale),
              TerminalResizeCoalescing.shouldCoalescePixelOnlyResize(
                  windowLiveResizeActive: inLiveResize || window.inLiveResize,
                  interactiveGeometryResizeActive: TerminalWindowPortalRegistry.isInteractiveGeometryResizeActive,
                  bypass: false
              ) else { return false }

        coalescedSurfaceSizeFlush?.cancel()
        let flush = DispatchWorkItem { [weak self] in self?.flushWithheldSurfaceSize() }
        coalescedSurfaceSizeFlush = flush
        Self.viewsWithWithheldSurfaceSize.add(self)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.coalescedSurfaceSizeSettleDelay, execute: flush)
#if DEBUG
        dlog(
            "surface.size.coalesce surface=\(terminalSurface.id.uuidString.prefix(5)) " +
            "backing=\(String(format: "%.0fx%.0f", backingSize.width, backingSize.height))"
        )
#endif
        return true
    }

    /// Applies the exact size that coalescing withheld. No-op when nothing was withheld.
    func flushWithheldSurfaceSize() {
        guard let flush = coalescedSurfaceSizeFlush else { return }
        flush.cancel()
        coalescedSurfaceSizeFlush = nil
        Self.viewsWithWithheldSurfaceSize.remove(self)
        _ = updateSurfaceSize(bypassCoalescing: true)
        invalidateTextInputCoordinates()
    }

    /// Applies every withheld size now. Called when an interactive geometry
    /// transaction ends.
    static func flushAllWithheldSurfaceSizes() {
        for view in viewsWithWithheldSurfaceSize.allObjects {
            view.flushWithheldSurfaceSize()
        }
    }
}
