import SwiftUI
import AppKit

/// Recursively renders a split node (pane or split)
struct SplitNodeView<Content: View, EmptyContent: View>: View {
    @Environment(SplitViewController.self) private var controller

    let node: SplitNode
    let contentBuilder: (TabItem, PaneID) -> Content
    let emptyPaneBuilder: (PaneID) -> EmptyContent
    let appearance: BonsplitConfiguration.Appearance
    var onGeometryChange: ((_ isDragging: Bool) -> Void)?

    var body: some View {
        switch node {
        case .pane(let paneState):
            // Wrap in NSHostingController for proper layout constraints
            SinglePaneWrapper(
                pane: paneState,
                contentBuilder: contentBuilder,
                emptyPaneBuilder: emptyPaneBuilder
            )

        case .split(let splitState):
            SplitContainerView(
                splitState: splitState,
                controller: controller,
                appearance: appearance,
                contentBuilder: contentBuilder,
                emptyPaneBuilder: emptyPaneBuilder,
                onGeometryChange: onGeometryChange
            )
        }
    }
}

/// Container NSView for a pane inside SinglePaneWrapper.
class PaneDragContainerView: NSView {
    override var isOpaque: Bool { false }
}

/// Gives a pane's own hosting view the controllers its views read from the
/// environment. A pane host is a separate `NSHostingView`, so it only inherits
/// `BonsplitView`'s environment while it sits under that view. A host that
/// updates while detached (a window closing, a pane turning into a split)
/// otherwise traps on `@Environment(BonsplitController.self)`.
struct PaneHostEnvironment: ViewModifier {
    let controller: SplitViewController

    func body(content: Content) -> some View {
        content
            .environment(controller)
            .environment(controller.publicController)
    }
}

extension View {
    func paneHostEnvironment(_ controller: SplitViewController) -> some View {
        modifier(PaneHostEnvironment(controller: controller))
    }
}

/// Wrapper that uses NSHostingController for proper AppKit layout constraints
struct SinglePaneWrapper<Content: View, EmptyContent: View>: NSViewRepresentable {
    @Environment(SplitViewController.self) private var controller
    
    let pane: PaneState
    let contentBuilder: (TabItem, PaneID) -> Content
    let emptyPaneBuilder: (PaneID) -> EmptyContent

    func makeNSView(context: Context) -> NSView {
        let paneView = PaneContainerView(
            pane: pane,
            controller: controller,
            contentBuilder: contentBuilder,
            emptyPaneBuilder: emptyPaneBuilder
        )
        let hostingController = NSHostingController(rootView: AnyView(paneView.paneHostEnvironment(controller)))
        hostingController.view.translatesAutoresizingMaskIntoConstraints = false
        // This hosting view lives inside the pane, not under the titlebar; the
        // window's titlebar safe area must not inset the tab strip (it read as
        // ~24pt of dead space above the tabs in full-size-content windows).
        hostingController.safeAreaRegions = []

        let containerView = PaneDragContainerView()
        containerView.wantsLayer = true
        containerView.layer?.backgroundColor = NSColor.clear.cgColor
        containerView.layer?.isOpaque = false
        containerView.layer?.masksToBounds = true
        containerView.addSubview(hostingController.view)

        NSLayoutConstraint.activate([
            hostingController.view.topAnchor.constraint(equalTo: containerView.topAnchor),
            hostingController.view.leadingAnchor.constraint(equalTo: containerView.leadingAnchor),
            hostingController.view.trailingAnchor.constraint(equalTo: containerView.trailingAnchor),
            hostingController.view.bottomAnchor.constraint(equalTo: containerView.bottomAnchor)
        ])

        // Store hosting controller to keep it alive
        context.coordinator.hostingController = hostingController

        return containerView
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        // Hide the container when inactive so AppKit's drag routing doesn't deliver
        // drag sessions to views belonging to background workspaces.
        nsView.isHidden = !controller.isInteractive
        nsView.wantsLayer = true
        nsView.layer?.backgroundColor = NSColor.clear.cgColor
        nsView.layer?.isOpaque = false
        nsView.layer?.masksToBounds = true

        let paneView = PaneContainerView(
            pane: pane,
            controller: controller,
            contentBuilder: contentBuilder,
            emptyPaneBuilder: emptyPaneBuilder
        )
        context.coordinator.hostingController?.rootView = AnyView(paneView.paneHostEnvironment(controller))
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    class Coordinator {
        var hostingController: NSHostingController<AnyView>?
    }
}
