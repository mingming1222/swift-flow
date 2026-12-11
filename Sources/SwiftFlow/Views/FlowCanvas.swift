import Foundation
import SwiftUI

import UniformTypeIdentifiers

/// Paint for one composite in logical points relative to its bounds' top-left.
/// Symbol IDs must be unique across the Canvas (use a client-owned key type).
/// Resolve member symbols with the same `AnyHashable` ID used to register them.
public struct FlowDirectCompositeDrawing {
    public struct Symbol: Identifiable {
        public let id: AnyHashable
        let content: AnyView

        public init<Content: View>(id: AnyHashable, content: Content) {
            self.id = id
            self.content = AnyView(content)
        }
    }

    let symbols: [Symbol]
    let draw: (inout GraphicsContext) -> Void

    public init(symbols: [Symbol] = [], draw: @escaping (inout GraphicsContext) -> Void) {
        self.symbols = symbols
        self.draw = draw
    }
}

public struct FlowCanvas<
    NodeData: Sendable & Hashable,
    NodeView: View
>: View {

    @Bindable var store: FlowStore<NodeData>
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale
    @Environment(\.undoManager) private var undoManager

    private let nodeContentBuilder: (FlowNode<NodeData>, NodeRenderContext) -> NodeView
    private let edgeContentBuilder: ((FlowEdge, EdgeGeometry) -> AnyView)?
    private var nodeAccessoryBuilder: ((FlowNode<NodeData>) -> AnyView)?
    private var edgeAccessoryBuilder: ((FlowEdge) -> AnyView)?
    private var nodeAccessoryPlacement: (FlowNode<NodeData>) -> AccessoryPlacement = { _ in .top }
    private var edgeAccessoryPlacement: AccessoryPlacement = .top
    private var accessoryAnimation: Animation? = .easeOut(duration: 0.16)
    private var selectionDecorationDrawers: [SelectionDecorationDrawer<NodeData>] = []
    private var selectionAccessoryBuilders: [SelectionAccessoryBuilder<NodeData>] = []
    private var liveNodeSupport: LiveNodeSupport = .enabled
    private var knownLiveNodeCandidates: Set<String>?
    private var liveNodeInteractionPredicate: (FlowNode<NodeData>, FlowStore<NodeData>) -> Bool = { node, store in
        store.hoveredNodeID == node.id
    }
    private var hoverExclusionSource: CanvasHoverRegionSource?
    private var acceptsPointerInput = true

    /// Keep a mounted canvas drawable without handling mouse or trackpad input.
    /// On macOS, restoring input reconciles hover at the current pointer location.
    public func pointerInputEnabled(_ enabled: Bool) -> Self {
        var copy = self
        copy.acceptsPointerInput = enabled
        return copy
    }

    private var compositedRoots: Set<String> = []
    private var compositeContentVersion: UInt64?
    private var compositeContentVersionForMembers: ((String, [FlowNode<NodeData>]) -> UInt64)?
    private var preparedCompositeIDsObserver: ((Set<String>) -> Void)?
    private var directCompositeContent: (([FlowNode<NodeData>], CGRect) -> AnyView?)?
    private var prepareDirectCompositeDrawing: (([FlowNode<NodeData>], CGRect) -> FlowDirectCompositeDrawing?)?
    private typealias NodeDrawer = (inout GraphicsContext) -> Void
    private var prepareDirectNodeDrawing: ((FlowNode<NodeData>) -> NodeDrawer?)?
    private var suppressedStandaloneNodeIDs: Set<String> = []
    private var atomicCompositeGroups = false
    private var viewportCullingConfiguration: ViewportCullingConfiguration<NodeData>?
    private var rendersEdges = true
    private var leftDrawingOverflow: CGFloat = 0
    private var frameDrawn: (@MainActor (CGSize) -> Void)?

    /// Draws past the physical left edge without expanding the layout, gesture
    /// coordinates, or native input surface. The ancestor must allow that ink.
    public func drawingOverflowOnLeft(_ width: CGFloat) -> Self {
        var copy = self
        copy.leftDrawingOverflow = width.isFinite ? max(0, width) : 0
        return copy
    }

    /// Observes completion of the synchronous Canvas drawing pass, including an empty canvas.
    /// This is not a compositor presentation acknowledgment. Defer SwiftUI state changes
    /// until the callback has returned.
    public func onCanvasFrameDrawn(_ observer: (@MainActor (CGSize) -> Void)?) -> Self {
        var copy = self
        copy.frameDrawn = observer
        return copy
    }

    /// Suppress the built-in edge layer when a caller draws edges separately.
    /// Connection drafts, selection and Store edge semantics remain intact.
    public func rendersEdges(_ enabled: Bool) -> Self {
        var copy = self
        copy.rendersEdges = enabled
        return copy
    }

    /// Opt in only when the caller can provide conservative visual coverage.
    /// Unknown bounds and explicitly retained IDs are never dropped.
    /// Change `coverageRevision` when external ink inputs change. Node changes
    /// invalidate preparation automatically; nil uses uncached preparation.
    /// `coarseVisualOutset` optionally supplies a conservative expansion of
    /// a standalone node's layout frame. Disjoint nodes skip `visualBounds`;
    /// nil uses that detailed resolver. Both callbacks share the revision.
    public func viewportCulling(preloadMargin: CGFloat = 100, retainedNodeIDs: Set<String> = [],
                                coverageRevision: @escaping () -> UInt64? = { nil },
                                coarseVisualOutset: ((FlowNode<NodeData>) -> CGFloat?)? = nil,
                                visualBounds: @escaping (FlowNode<NodeData>) -> FlowVisualBounds) -> Self {
        var copy = self
        copy.viewportCullingConfiguration = .init(preloadMargin: preloadMargin,
            retainedNodeIDs: retainedNodeIDs, coverageRevision: coverageRevision,
            coarseVisualOutset: coarseVisualOutset, visualBounds: visualBounds)
        return copy
    }

    /// Restrict live-node discovery to a caller's complete set of candidates.
    /// Omit to keep the generic all-node discovery behavior.
    public func liveNodeCandidates(_ ids: Set<String>) -> Self {
        var copy = self
        copy.knownLiveNodeCandidates = ids
        return copy
    }

    /// Inform a caller-owned, non-observable presentation cache which complete
    /// batches are prepared. The callback must not update SwiftUI state.
    public func onPreparedCompositeIDs(_ observer: @escaping (Set<String>) -> Void) -> Self {
        var copy = self
        copy.preparedCompositeIDsObserver = observer
        return copy
    }

    /// Combines each requested subtree into one Canvas symbol while keeping
    /// every node available for hit testing, accessibility and document updates.
    /// Live-node mode and unsafe painter-order overlaps retain separate symbols.
    public func compositedNodeRoots(_ roots: Set<String>) -> Self {
        var copy = self
        copy.compositedRoots = roots
        return copy
    }

    /// Render store.atomicCompositeRootIDs as atomic units and reuse their
    /// symbol content across translations. Increment contentVersion for inputs
    /// captured by nodeContent that are not represented in FlowNode or its context.
    /// Opt-in builders must render translation-invariant local content.
    public func atomicCompositedNodes(contentVersion: UInt64) -> Self {
        var copy = self
        copy.compositeContentVersion = contentVersion
        copy.compositeContentVersionForMembers = nil
        copy.atomicCompositeGroups = true
        return copy
    }

    /// A caller that can describe captured inputs per complete batch can keep
    /// unrelated symbols stable. The callback must include every non-node
    /// input affecting that batch, including any live callback context.
    public func atomicCompositedNodes(contentVersionForMembers: @escaping (String, [FlowNode<NodeData>]) -> UInt64) -> Self {
        var copy = self
        copy.compositeContentVersion = nil
        copy.compositeContentVersionForMembers = contentVersionForMembers
        copy.atomicCompositeGroups = true
        return copy
    }

    private var deleteActionHandler: ((FlowStore<NodeData>) -> Bool)?
    private var registeredDropTypes: [String] = []
    private var dropHandler: (@MainActor @Sendable (_ event: CanvasDropEvent) -> Bool)? = nil

    /// Excludes visible editor controls from hover and cursor resolution.
    /// Moving controls update the source without invalidating Canvas paint.
    public func hoverExclusionRegions(_ source: CanvasHoverRegionSource?) -> Self {
        var copy = self
        copy.hoverExclusionSource = source
        return copy
    }

    /// Disable automatic pointer hover when the embedding editor resolves its
    /// own node hover. Cursor resolution, gestures and explicit Store hover
    /// (including drag-and-drop feedback) remain available.
    public func automaticNodeHover(_ enabled: Bool) -> Self {
        var copy = self
        copy.tracksAutomaticNodeHover = enabled
        return copy
    }

    private var tracksAutomaticNodeHover = true

    func updatePointerHover(at location: CGPoint?, source: String) {
        guard tracksAutomaticNodeHover else { return }
        let nodeID = location.flatMap { point in
            hoverExclusionSource?.contains(point) == true
                ? nil : store.hitTestNode(at: store.viewport.screenToCanvas(point))
        }
        store.setHoveredNode(nodeID, source: source)
    }

    /// Versioned composites (atomicCompositedNodes) invoke this builder after
    /// viewport preparation. Returning nil keeps
    /// the standard member renderer; Store identities and interactions are unchanged.
    public func directCompositedContent(
        _ builder: @escaping ([FlowNode<NodeData>], CGRect) -> AnyView?
    ) -> Self {
        var copy = self
        copy.directCompositeContent = builder
        return copy
    }

    /// Draws a viewport-prepared composite in its original painter slot, without
    /// a View for the whole batch. The drawer can resolve the supplied symbols
    /// in that same context and interleave them with direct paint.
    /// Returning nil retains the standard composite renderer.
    public func directCompositeDrawing(
        _ prepare: @escaping ([FlowNode<NodeData>], CGRect) -> FlowDirectCompositeDrawing?
    ) -> Self {
        var copy = self
        copy.prepareDirectCompositeDrawing = prepare
        return copy
    }

    /// Prepares direct drawing for viewport-prepared nodes and singleton atomic batches.
    /// Returning nil keeps the normal symbol, as do live candidates, nodes with
    /// snapshots, and multi-node batches. With live-node support enabled, supply
    /// a complete `liveNodeCandidates` set to opt in.
    ///
    /// Each draw runs in node painter order with a local origin at the node
    /// frame's top-left and units in logical canvas points, without handle inset.
    /// This replaces the node's symbol visuals only; Store interactions remain.
    public func directNodeDrawing(
        _ prepare: @escaping (FlowNode<NodeData>) -> ((inout GraphicsContext) -> Void)?
    ) -> Self {
        var copy = self
        copy.prepareDirectNodeDrawing = prepare
        return copy
    }

    /// Omits Canvas content for the given nodes when drawn individually,
    /// including singleton batches. Store geometry, selection, hit testing,
    /// live overlays, and multi-member batch drawing are unchanged.
    public func suppressStandaloneNodeDrawing(for ids: Set<String>) -> Self {
        var copy = self
        copy.suppressedStandaloneNodeIDs = ids
        return copy
    }

    // MARK: - Init: Default

    public init(store: FlowStore<NodeData>) where NodeView == DefaultNodeContent<NodeData> {
        self.store = store
        self.nodeContentBuilder = { node, context in
            DefaultNodeContent(node: node, context: context)
        }
        self.edgeContentBuilder = nil
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Custom nodes

    public init(
        store: FlowStore<NodeData>,
        @ViewBuilder nodeContent: @escaping (FlowNode<NodeData>, NodeRenderContext) -> NodeView
    ) {
        self.store = store
        self.nodeContentBuilder = nodeContent
        self.edgeContentBuilder = nil
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Custom nodes + custom edges

    public init<EdgeView: View>(
        store: FlowStore<NodeData>,
        @ViewBuilder nodeContent: @escaping (FlowNode<NodeData>, NodeRenderContext) -> NodeView,
        @ViewBuilder edgeContent: @escaping (FlowEdge, EdgeGeometry) -> EdgeView
    ) {
        self.store = store
        self.nodeContentBuilder = nodeContent
        self.edgeContentBuilder = { edge, geometry in AnyView(edgeContent(edge, geometry)) }
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Init: Default nodes + custom edges

    public init<EdgeView: View>(
        store: FlowStore<NodeData>,
        @ViewBuilder edgeContent: @escaping (FlowEdge, EdgeGeometry) -> EdgeView
    ) where NodeView == DefaultNodeContent<NodeData> {
        self.store = store
        self.nodeContentBuilder = { node, context in
            DefaultNodeContent(node: node, context: context)
        }
        self.edgeContentBuilder = { edge, geometry in AnyView(edgeContent(edge, geometry)) }
        self.nodeAccessoryBuilder = nil
        self.edgeAccessoryBuilder = nil
    }

    // MARK: - Accessory Modifiers

    /// Attaches a view that appears near a selected node.
    ///
    /// The view is shown only when exactly one node is selected and
    /// dismissed automatically when selection clears.
    /// - Parameters:
    ///   - placement: Direction relative to the node center. Flips if clipped.
    ///   - animation: Appear/disappear animation. Pass `nil` to disable.
    ///   - content: A view builder receiving the selected node.
    public func nodeAccessory<A: View>(
        placement: AccessoryPlacement = .top,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowNode<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.nodeAccessoryBuilder = { node in AnyView(content(node)) }
        copy.nodeAccessoryPlacement = { _ in placement }
        copy.accessoryAnimation = animation
        return copy
    }

    /// Attaches a view that appears near a selected node, with per-node
    /// placement determined by the `placement` closure.
    public func nodeAccessory<A: View>(
        placement: @escaping (FlowNode<NodeData>) -> AccessoryPlacement,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowNode<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.nodeAccessoryBuilder = { node in AnyView(content(node)) }
        copy.nodeAccessoryPlacement = placement
        copy.accessoryAnimation = animation
        return copy
    }

    /// Attaches a view that appears near a selected edge.
    ///
    /// The view is shown only when exactly one edge is selected and
    /// dismissed automatically when selection clears.
    /// - Parameters:
    ///   - placement: Direction relative to the edge midpoint. Flips if clipped.
    ///   - animation: Appear/disappear animation. Pass `nil` to disable.
    ///   - content: A view builder receiving the selected edge.
    public func edgeAccessory<A: View>(
        placement: AccessoryPlacement = .top,
        animation: Animation? = .easeOut(duration: 0.16),
        @ViewBuilder content: @escaping (FlowEdge) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.edgeAccessoryBuilder = { edge in AnyView(content(edge)) }
        copy.edgeAccessoryPlacement = placement
        copy.accessoryAnimation = animation
        return copy
    }

    /// Adds a Canvas-synchronized decoration for the current selection.
    ///
    /// Use this for selection bounds, grouping backgrounds, halos, guides,
    /// or other visuals that must move in the same render pass as nodes and
    /// edges during pan and zoom.
    public func selectionDecoration(
        layer: SelectionDecorationLayer = .overlay,
        _ draw: @escaping (inout GraphicsContext, FlowSelectionContext<NodeData>) -> Void
    ) -> FlowCanvas {
        var copy = self
        copy.selectionDecorationDrawers.append(
            SelectionDecorationDrawer(layer: layer, draw: draw)
        )
        return copy
    }

    /// Adds a SwiftUI view layer that receives the current selection context.
    ///
    /// The builder owns its own positioning. Use `boundsInScreen`,
    /// `nodeFramesInScreen`, and `edgeFramesInScreen` from the context to
    /// place controls or richer overlays.
    public func selectionAccessory<A: View>(
        layer: SelectionAccessoryLayer = .overlay,
        @ViewBuilder content: @escaping (FlowSelectionContext<NodeData>) -> A
    ) -> FlowCanvas {
        var copy = self
        copy.selectionAccessoryBuilders.append(
            SelectionAccessoryBuilder(layer: layer) { context in
                AnyView(content(context))
            }
        )
        return copy
    }

    /// Overrides how the canvas handles Delete / Forward Delete while it
    /// has keyboard focus. Return `true` when the key was handled.
    public func deleteAction(_ action: @escaping (FlowStore<NodeData>) -> Bool) -> FlowCanvas {
        var copy = self
        copy.deleteActionHandler = action
        return copy
    }

    // MARK: - Live Node Interaction

    /// Configures whether this canvas can contain ``LiveNode`` content.
    ///
    /// Live-node support is enabled by default for source compatibility. When
    /// disabled, the canvas omits the live overlay and its all-node registrar
    /// pass. Use `.disabled` when the node builder is known to contain only
    /// regular SwiftUI content rendered through Canvas symbols.
    public func liveNodeSupport(_ support: LiveNodeSupport) -> FlowCanvas {
        var copy = self
        copy.liveNodeSupport = support
        return copy
    }

    /// Overrides the predicate that decides which nodes are interactive in
    /// the live overlay layer.
    ///
    /// The default predicate returns `true` only while the node is hovered.
    /// Selection and keyboard focus are exposed separately through
    /// `\.isFlowNodeSelected` and `\.isFlowNodeFocused`, and do not by
    /// themselves promote a node into the live overlay layer. This keeps
    /// large multi-selections cheap.
    ///
    /// Apps that want a different policy (for example, keep a media node
    /// live while it is playing, or suspend live rendering during a
    /// connection draft) should supply their own.
    public func liveNodeInteraction(
        _ isInteractive: @escaping (FlowNode<NodeData>, FlowStore<NodeData>) -> Bool
    ) -> FlowCanvas {
        var copy = self
        copy.liveNodeInteractionPredicate = isInteractive
        return copy
    }

    // MARK: - Drop Destination

    /// Configures the canvas as a drop destination.
    ///
    /// - Parameters:
    ///   - types: The UTType identifiers the canvas should accept. On macOS these are
    ///     passed to `registerForDraggedTypes`. Custom UTTypes (declared with `exportedAs`)
    ///     must be listed here explicitly.
    ///   - action: Called for each drag phase. Return `true` to accept the drop target
    ///     (the library highlights the node/edge with `isDropTarget = true`), `false` to reject.
    ///     For `.exited`, the return value is ignored.
    @discardableResult
    public func dropDestination(
        for types: [UTType],
        action: @escaping (_ phase: DropPhase) -> Bool
    ) -> FlowCanvas {
        var copy = self
        copy.registeredDropTypes = types.map(\.identifier)
        let storeRef = self.store
        copy.dropHandler = { event in
            switch event {
            case .updated(let providers, let screenLocation):
                let canvasPoint = storeRef.viewport.screenToCanvas(screenLocation)
                let nodeID = storeRef.hitTestNode(at: canvasPoint)
                let edgeID = nodeID == nil ? storeRef.hitTestEdge(at: canvasPoint) : nil

                let target: DropTarget
                if let nodeID {
                    target = .node(nodeID)
                } else if let edgeID {
                    target = .edge(edgeID)
                } else {
                    target = .canvas
                }

                storeRef.setHoveredNode(nodeID, source: "drop.updated")

                let accepted = action(.updated(providers, canvasPoint, target))
                storeRef.setDropTargetNode(accepted ? nodeID : nil)
                storeRef.setDropTargetEdge(accepted ? edgeID : nil)
                return accepted

            case .exited:
                storeRef.setHoveredNode(nil, source: "drop.exited")
                storeRef.setDropTargetNode(nil)
                storeRef.setDropTargetEdge(nil)
                _ = action(.exited)
                return false

            case .performed(let providers, let screenLocation):
                let canvasPoint = storeRef.viewport.screenToCanvas(screenLocation)
                let nodeID = storeRef.hitTestNode(at: canvasPoint)
                let edgeID = nodeID == nil ? storeRef.hitTestEdge(at: canvasPoint) : nil

                let target: DropTarget
                if let nodeID {
                    target = .node(nodeID)
                } else if let edgeID {
                    target = .edge(edgeID)
                } else {
                    target = .canvas
                }

                storeRef.setDropTargetNode(nil)
                storeRef.setDropTargetEdge(nil)
                return action(.performed(providers, canvasPoint, target))
            }
        }
        return copy
    }

    // MARK: - Drag State

    @State private var dragMode: CanvasDragMode = .none
    #if os(macOS)
    @State private var pushedDragCursor: DragCursorKind?
    #endif

    // MARK: - Magnify State

    @State private var lastMagnification: CGFloat = 1.0

    // MARK: - Double-Tap Detection

    @State private var doubleTapDetector = DoubleTapDetector()

    // MARK: - Live Node Interaction Coordinator

    /// Owns the two-phase deinteraction state shared by `LiveNode`
    /// (registers snapshot providers), `LiveNodeOverlay` (reads
    /// `renderedInteractive` for opacity/hit testing), and `drawNodes` (skips
    /// drawing nodes whose live overlay is covering them).
    @State private var liveNodeInteractionCoordinator = LiveNodeInteractionCoordinator()

    // MARK: - Viewport Interaction

    /// Latches `true` while the user is actively panning or zooming the
    /// canvas. While set, `LiveNodeOverlay` unmounts its live rows and
    /// the Canvas's `drawNodes` keeps drawing every node from its
    /// rasterized poster — native representables (`MKMapView`,
    /// `WKWebView`) are spared a tile / re-layout pass per gesture
    /// frame, which is otherwise the dominant cost during pan / zoom.
    @State private var isViewportInteracting = false

    /// Trailing-edge timer that flips `isViewportInteracting` back to
    /// `false` once the gesture stream goes quiet. macOS scroll wheel
    /// and trackpad magnify deliver discrete events with no end signal,
    /// so we drop interaction state after a short idle window.
    @State private var viewportInteractionResetTask: Task<Void, Never>?
    @State private var viewportCoverage = FlowViewportCoverageCache<NodeData>()

    public var body: some View {
        GeometryReader { geometry in
            canvasBody(in: geometry.size)
        }
        .environment(\.flowPerformanceScope, store.performanceScope)
        .allowsHitTesting(acceptsPointerInput)
    }

    @ViewBuilder
    private func canvasBody(in size: CGSize) -> some View {
        let overflow = leftDrawingOverflow
        let drawingBounds = CGRect(x: -overflow, y: 0, width: size.width + overflow, height: size.height)
        let viewport = store.viewport
        let drawingViewport = Viewport(offset: CGPoint(x: viewport.offset.x + overflow, y: viewport.offset.y), zoom: viewport.zoom)
        let preparationTiming = FlowPerformance.begin(scope: store.performanceScope)
        let usesLiveOverlay = isLiveNodeOverlayEnabled
        let liveIDs: Set<String> = usesLiveOverlay
            ? liveNodeInteractionCoordinator.liveNodeIDs.union(store.nodes.compactMap {
                (knownLiveNodeCandidates?.contains($0.id) ?? true) && liveNodeInteractionPredicate($0, store) ? $0.id : nil
            }) : []
        let compositeRoots = NodeCompositePlan.rootsExcludingLiveNodes(
            atomicCompositeGroups ? store.atomicCompositeRootIDs : compositedRoots, nodes: store.nodes, liveIDs: liveIDs
        )
        let viewportPreparation = viewportCullingConfiguration.map { configuration in
            viewportCoverage.prepare(store: store, roots: compositeRoots, atomic: atomicCompositeGroups,
                                     revision: configuration.coverageRevision(),
                                     coarseVisualOutset: configuration.coarseVisualOutset,
                                     visualBounds: configuration.visualBounds)
        }
        let compositePlan = viewportPreparation?.composite
            ?? store.compositeNodePlan(roots: compositeRoots, atomic: atomicCompositeGroups)
        let viewportPlan = viewportCullingConfiguration.flatMap { configuration in
            viewportPreparation.map {
                FlowViewportRenderPlan(coverage: $0.coverage, viewport: drawingViewport, canvasSize: drawingBounds.size,
                    preloadMargin: configuration.preloadMargin, retainedIDs: configuration.retainedNodeIDs,
                    performanceScope: store.performanceScope) { index in
                    let node = store.nodes[index]
                    guard case let .bounded(rect) = configuration.visualBounds(node) else { return nil }
                    return FlowViewportCoverage.normalizedBounds(rect, frame: node.frame)
                }
            }
        }
        let prepared = prepareNodeDrawing(viewportPlan: viewportPlan, compositePlan: compositePlan)
        let composites = prepareCompositeDrawings(prepared.batches)
        let _ = preparedCompositeIDsObserver?(Set(prepared.batches.map(\.id)))
        let _ = preparationTiming?.count("flow.render.prepared_nodes", prepared.symbols.count + prepared.direct.count)
        let _ = preparationTiming?.count("flow.render.prepared_batches", prepared.batches.count)
        let _ = preparationTiming?.count("flow.render.live_nodes", liveIDs.count)
        let _ = preparationTiming?.count("flow.render.live_overlay.skipped", liveNodeSupport == .enabled && !usesLiveOverlay ? 1 : 0)
        let _ = preparationTiming?.end("flow.render.prepare")
        let canvasView = Canvas(opaque: false, colorMode: .nonLinear, rendersAsynchronously: false) { context, _ in
            let timing = FlowPerformance.begin(scope: store.performanceScope)
            defer { timing?.end("flow.render.draw_callback") }
            if overflow > 0 { context.translateBy(x: overflow, y: 0) }
            var chrome = context
            if overflow > 0 { chrome.clip(to: Path(CGRect(origin: .zero, size: size))) }
            let selectionContext = SelectionContextResolver.resolve(
                store: store,
                canvasSize: size
            )
            drawBackground(context: &context, bounds: drawingBounds)
            drawSelectionDecorations(layer: .background, context: &chrome, selection: selectionContext)
            if rendersEdges {
                if edgeContentBuilder != nil {
                    drawEdgesViaSymbols(context: &context, bounds: drawingBounds)
                } else {
                    drawEdgesViaGraphicsContext(context: &context, bounds: drawingBounds)
                }
            }
            drawConnectionDraft(context: &chrome, canvasSize: size)
            drawNodes(context: &context, bounds: drawingBounds, compositePlan: compositePlan,
                      viewportPlan: viewportPlan, directNodeDrawers: prepared.direct, directBatches: composites.direct)
            drawSelectionDecorations(layer: .overlay, context: &chrome, selection: selectionContext)
            drawSelectionRect(context: &chrome)
            frameDrawn?(size)
        } symbols: {
            ForEach(prepared.symbols) { node in
                nodeSymbolContent(node).tag(node.id)
            }
            ForEach(composites.symbols) { symbol in
                symbol.content.tag(symbol.id)
            }
            ForEach(composites.fallback) { entry in
                let batch = entry.batch
                if let contentVersion = entry.localVersion ?? compositeContentVersion {
                    let interaction = CompositeInteractionIdentity.resolve(
                        members: Set(batch.members), hover: store.hoveredNodeID,
                        focus: store.focusedTarget, scoped: entry.localVersion != nil)
                    CompositeNodeContent(
                        nodes: entry.members,
                        contexts: entry.members.map(nodeRenderContext),
                        bounds: batch.bounds,
                        contentVersion: contentVersion,
                        hoveredID: interaction.hover,
                        focusedTarget: interaction.focus,
                        directContent: directCompositeContent,
                        content: nodeSymbolContent
                    )
                    .equatable()
                    .tag(CompositeNodeSymbolID(rootID: batch.id))
                } else {
                    ZStack(alignment: .topLeading) {
                        ForEach(batch.members, id: \.self) { nodeID in
                            if let node = store.nodeLookup[nodeID] {
                                let inset = FlowHandle.diameter / 2
                                nodeSymbolContent(node)
                                    .frame(width: node.size.width + inset * 2, height: node.size.height + inset * 2)
                                    .position(x: node.frame.midX - batch.bounds.minX,
                                              y: node.frame.midY - batch.bounds.minY)
                            }
                        }
                    }
                    .frame(width: batch.bounds.width, height: batch.bounds.height)
                    .tag(CompositeNodeSymbolID(rootID: batch.id))
                }
            }
            if rendersEdges, let edgeContentBuilder {
                ForEach(store.edges) { edge in
                    edgeSymbolView(edge: edge, builder: edgeContentBuilder)
                }
            }
        }
        .frame(width: drawingBounds.width, height: drawingBounds.height)
        .offset(x: -overflow / 2)
        .allowsHitTesting(false)

        // Keep event delivery on the unextended canvas, including when the
        // drawn surface extends beyond its native hosting view.
        let inputView = Color.clear
        .contentShape(Rectangle())
        .gesture(primaryDragGesture)
        #if os(iOS)
        .gesture(magnifyGesture)
        #endif
        #if os(macOS)
        .gesture(
            SpatialTapGesture()
                .modifiers(.command)
                .onEnded { value in
                    handleTap(at: value.location, isAdditive: true)
                }
        )
        #endif
        .onTapGesture { location in
            handleTap(at: location, isAdditive: false)
        }
        .onDisappear {
            viewportInteractionResetTask?.cancel()
            viewportInteractionResetTask = nil
            isViewportInteracting = false
            store.cancelNodeDrag()

            #if os(macOS)
            releaseDragCursorIfNeeded()
            #endif
        }
        .focusable()
        .onAppear {
            store.undoManager = undoManager
        }
        .onChange(of: undoManager) { _, newValue in
            store.undoManager = newValue
        }
        .onChange(of: displayScale) { oldScale, newScale in
            guard oldScale != newScale else { return }
            store.clearAllNodeSnapshots()
        }
        // Preference collection lives inside `LiveNodeOverlay`'s
        // hidden registrar pass — Canvas's `symbols:` block does not
        // reliably propagate PreferenceKey values to this outer
        // scope, and it lazy-skips evaluating symbols that
        // `drawNodes` doesn't resolve, so attaching the listener
        // here would deadlock the bootstrap gate.

        let hasAccessory = nodeAccessoryBuilder != nil || edgeAccessoryBuilder != nil
        let snapshotGeneration = store.currentSnapshotGeneration()
        let snapshotWriter: @MainActor (String, FlowNodeSnapshot) -> Void = { [store] id, snap in
            store.setNodeSnapshot(snap, for: id, generation: snapshotGeneration)
        }
        #if os(macOS)
        let hostView = CanvasHostView(
            onScroll: { delta, location in
                let timing = FlowPerformance.begin(scope: store.performanceScope)
                defer { timing?.end("flow.viewport.input.scroll") }
                let wasViewportInteracting = isViewportInteracting
                guard store.configuration.panEnabled else {
                    timing?.count("flow.viewport.input.scroll.disabled")
                    logCanvasScrollIgnored(delta: delta, location: location, canvasSize: size, reason: "panDisabled")
                    return
                }
                if !wasViewportInteracting {
                    logCanvasScrollPanStart(delta: delta, location: location, canvasSize: size)
                }
                beginViewportInteraction()
                store.pan(by: delta)
                scheduleEndViewportInteraction()
            },
            onMagnify: { magnification, location in
                let timing = FlowPerformance.begin(scope: store.performanceScope)
                defer { timing?.end("flow.viewport.input.magnify.host") }
                beginViewportInteraction()
                store.zoom(by: 1 + magnification, anchor: location)
                scheduleEndViewportInteraction()
            },
            cursorAt: { location in
                cursor(at: location)
            },
            onMouseExited: {
                updatePointerHover(at: nil, source: "canvas.mouseExited")
            },
            registeredDropTypes: acceptsPointerInput ? registeredDropTypes : [],
            onDrop: acceptsPointerInput ? dropHandler : nil,
            onKeyDown: { keyCode in
                handleKeyDown(keyCode)
            },
            acceptsPointerInput: acceptsPointerInput
        ) {
            inputView
        }
        .background { canvasView }

        ZStack {
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .background,
                builders: selectionAccessoryBuilders
            )
            hostView
            if isLiveNodeOverlayEnabled {
                LiveNodeOverlay(
                    store: store,
                    canvasSize: size,
                    knownCandidates: knownLiveNodeCandidates,
                    retainedNodeIDs: viewportCullingConfiguration?.retainedNodeIDs ?? [],
                    nodeContent: nodeContentBuilder,
                    renderContext: { node in nodeRenderContext(for: node) },
                    interaction: liveNodeInteractionPredicate,
                    coordinator: liveNodeInteractionCoordinator,
                    isViewportInteracting: isViewportInteracting
                )
            }
            if hasAccessory {
                AccessoryOverlay(
                    store: store,
                    canvasSize: size,
                    nodeAccessoryBuilder: nodeAccessoryBuilder,
                    edgeAccessoryBuilder: edgeAccessoryBuilder,
                    nodeAccessoryPlacement: nodeAccessoryPlacement,
                    edgeAccessoryPlacement: edgeAccessoryPlacement,
                    animation: accessoryAnimation
                )
            }
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .overlay,
                builders: selectionAccessoryBuilders
            )
            CanvasHoverTrackingView(
                exclusionSource: hoverExclusionSource,
                acceptsPointerInput: acceptsPointerInput,
                onHover: { location in
                    updatePointerHover(at: location, source: "canvas.hoverTracking")
                },
                onExit: {
                    updatePointerHover(at: nil, source: "canvas.hoverTracking.ended")
                },
                cursorAt: { location in
                    cursor(at: location)
                },
                onMagnify: { magnification, location in
                    let timing = FlowPerformance.begin(scope: store.performanceScope)
                    defer { timing?.end("flow.viewport.input.magnify.hover") }
                    beginViewportInteraction()
                    store.zoom(by: 1 + magnification, anchor: location)
                    scheduleEndViewportInteraction()
                },
                shouldHandleViewportMagnify: { location in
                    let canvasPoint = store.viewport.screenToCanvas(location)
                    return store.hitTestNode(at: canvasPoint) == nil
                        && store.hitTestHandle(at: canvasPoint) == nil
                }
            )
            .frame(width: size.width, height: size.height)
        }
        .environment(\.flowLiveNodeSnapshotWriter, snapshotWriter)
        #else
        let hostView = CanvasHostView(
            onPan: { delta in
                let timing = FlowPerformance.begin(scope: store.performanceScope)
                defer { timing?.end("flow.viewport.input.pan") }
                guard store.configuration.panEnabled else { return }
                guard acceptsPointerInput else { return }
                beginViewportInteraction()
                store.pan(by: delta)
                scheduleEndViewportInteraction()
            },
            registeredDropTypes: registeredDropTypes,
            onDrop: dropHandler
        ) {
            inputView
        }
        .background { canvasView }
        .onContinuousHover { phase in
            guard acceptsPointerInput else { return }
            switch phase {
            case .active(let location):
                updatePointerHover(at: location, source: "canvas.hover.active")
            case .ended:
                updatePointerHover(at: nil, source: "canvas.hover.ended")
            @unknown default:
                break
            }
        }

        ZStack {
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .background,
                builders: selectionAccessoryBuilders
            )
            hostView
            if isLiveNodeOverlayEnabled {
                LiveNodeOverlay(
                    store: store,
                    canvasSize: size,
                    knownCandidates: knownLiveNodeCandidates,
                    retainedNodeIDs: viewportCullingConfiguration?.retainedNodeIDs ?? [],
                    nodeContent: nodeContentBuilder,
                    renderContext: { node in nodeRenderContext(for: node) },
                    interaction: liveNodeInteractionPredicate,
                    coordinator: liveNodeInteractionCoordinator,
                    isViewportInteracting: isViewportInteracting
                )
            }
            if hasAccessory {
                AccessoryOverlay(
                    store: store,
                    canvasSize: size,
                    nodeAccessoryBuilder: nodeAccessoryBuilder,
                    edgeAccessoryBuilder: edgeAccessoryBuilder,
                    nodeAccessoryPlacement: nodeAccessoryPlacement,
                    edgeAccessoryPlacement: edgeAccessoryPlacement,
                    animation: accessoryAnimation
                )
            }
            SelectionAccessoryLayerView(
                store: store,
                canvasSize: size,
                layer: .overlay,
                builders: selectionAccessoryBuilders
            )
        }
        .environment(\.flowLiveNodeSnapshotWriter, snapshotWriter)
        #endif
    }

    private func handleKeyDown(_ keyCode: UInt16) -> Bool {
        guard keyCode == 51 || keyCode == 117 else { return false }
        if let deleteActionHandler {
            return deleteActionHandler(store)
        }
        let hasSelection = !store.selectedNodeIDs.isEmpty || !store.selectedEdgeIDs.isEmpty
        guard hasSelection else { return false }
        store.deleteSelection()
        return true
    }

    private func drawSelectionDecorations(
        layer: SelectionDecorationLayer,
        context: inout GraphicsContext,
        selection: FlowSelectionContext<NodeData>?
    ) {
        guard let selection else { return }
        for drawer in selectionDecorationDrawers where drawer.layer == layer {
            drawer.draw(&context, selection)
        }
    }

    // MARK: - Drawing: Background

    private func drawBackground(context: inout GraphicsContext, bounds: CGRect) {
        let style = store.configuration.backgroundStyle
        guard style.pattern != .none else { return }

        let viewport = store.viewport

        // Multi-scale background: when zoomed out, step up to a coarser spacing
        // so the pattern stays visible at every zoom level.
        let minScreenSpacing: CGFloat = 10
        let scaleStep: CGFloat = 5

        // Find the coarsest level whose screen spacing >= minScreenSpacing
        var levelSpacing = style.spacing
        while levelSpacing * viewport.zoom < minScreenSpacing {
            levelSpacing *= scaleStep
        }

        // Draw two levels: coarse (major) then fine, with crossfade.
        // The coarse level is always fully opaque when visible.
        let coarseSpacing = levelSpacing * scaleStep
        let coarseScreenSpacing = coarseSpacing * viewport.zoom
        if coarseScreenSpacing >= minScreenSpacing {
            drawBackgroundPattern(
                context: &context, bounds: bounds,
                style: style, viewport: viewport,
                spacing: coarseSpacing, alpha: 1.0
            )
        }

        // Fine level fades in as its screen spacing grows away from the threshold
        let fineScreenSpacing = levelSpacing * viewport.zoom
        let fadeMin: CGFloat = minScreenSpacing
        let fadeMax: CGFloat = minScreenSpacing * 1.5
        let t = min(1.0, max(0.0, (fineScreenSpacing - fadeMin) / (fadeMax - fadeMin)))
        let fineAlpha = 0.4 + 0.6 * t
        if fineAlpha > 0.01 {
            drawBackgroundPattern(
                context: &context, bounds: bounds,
                style: style, viewport: viewport,
                spacing: levelSpacing, alpha: fineAlpha
            )
        }
    }

    private func drawBackgroundPattern(
        context: inout GraphicsContext,
        bounds: CGRect,
        style: BackgroundStyle,
        viewport: Viewport,
        spacing: CGFloat,
        alpha: CGFloat
    ) {
        let topLeft = viewport.screenToCanvas(bounds.origin)
        let bottomRight = viewport.screenToCanvas(CGPoint(x: bounds.maxX, y: bounds.maxY))

        let startX = (topLeft.x / spacing).rounded(.down) * spacing
        let startY = (topLeft.y / spacing).rounded(.down) * spacing
        let endX = (bottomRight.x / spacing).rounded(.up) * spacing
        let endY = (bottomRight.y / spacing).rounded(.up) * spacing

        let color = style.color.opacity(alpha)

        switch style.pattern {
        case .none:
            break

        case .grid:
            var gridPath = Path()

            var x = startX
            while x <= endX {
                let screenX = x * viewport.zoom + viewport.offset.x
                gridPath.move(to: CGPoint(x: screenX, y: bounds.minY))
                gridPath.addLine(to: CGPoint(x: screenX, y: bounds.maxY))
                x += spacing
            }

            var y = startY
            while y <= endY {
                let screenY = y * viewport.zoom + viewport.offset.y
                gridPath.move(to: CGPoint(x: bounds.minX, y: screenY))
                gridPath.addLine(to: CGPoint(x: bounds.maxX, y: screenY))
                y += spacing
            }

            context.stroke(
                gridPath,
                with: .color(color),
                style: StrokeStyle(lineWidth: style.lineWidth)
            )

        case .dot:
            var dotPath = Path()
            let radius = style.dotRadius

            var x = startX
            while x <= endX {
                var y = startY
                while y <= endY {
                    let screenX = x * viewport.zoom + viewport.offset.x
                    let screenY = y * viewport.zoom + viewport.offset.y
                    dotPath.addEllipse(in: CGRect(
                        x: screenX - radius,
                        y: screenY - radius,
                        width: radius * 2,
                        height: radius * 2
                    ))
                    y += spacing
                }
                x += spacing
            }

            context.fill(dotPath, with: .color(color))
        }
    }

    // MARK: - Drawing: Edges (GraphicsContext batch)

    private func drawEdgesViaGraphicsContext(context: inout GraphicsContext, bounds: CGRect) {
        let style = store.configuration.edgeStyle
        let viewport = store.viewport

        var normalPath = Path()
        var selectedPath = Path()
        var animatedPath = Path()
        var dropTargetPath = Path()
        var labelsToDraw: [(String, CGPoint)] = []

        for edge in store.edges {
            let sourceInfo = store.handleInfo(nodeID: edge.sourceNodeID, handleID: edge.sourceHandleID)
            let targetInfo = store.handleInfo(nodeID: edge.targetNodeID, handleID: edge.targetHandleID)
            guard let source = sourceInfo, let target = targetInfo else { continue }

            // Viewport culling (screen space)
            let screenSource = viewport.canvasToScreen(source.point)
            let screenTarget = viewport.canvasToScreen(target.point)
            let margin: CGFloat = 100
            if (screenSource.x < bounds.minX - margin && screenTarget.x < bounds.minX - margin) ||
               (screenSource.x > bounds.maxX + margin && screenTarget.x > bounds.maxX + margin) ||
               (screenSource.y < bounds.minY - margin && screenTarget.y < bounds.minY - margin) ||
               (screenSource.y > bounds.maxY + margin && screenTarget.y > bounds.maxY + margin) {
                continue
            }

            let calculator = FlowStore<NodeData>.pathCalculator(for: edge.pathType)
            let edgePath = calculator.path(
                from: source.point, sourcePosition: source.position,
                to: target.point, targetPosition: target.position
            )

            let transformed = transformedPath(edgePath.path, viewport: viewport)

            if edge.isDropTarget {
                dropTargetPath.addPath(transformed)
            } else if edge.isSelected {
                selectedPath.addPath(transformed)
            } else if store.animatedEdgeIDs.contains(edge.id) {
                animatedPath.addPath(transformed)
            } else {
                normalPath.addPath(transformed)
            }

            if let label = edge.label {
                let screenPos = viewport.canvasToScreen(edgePath.labelPosition)
                labelsToDraw.append((label, screenPos))
            }
        }

        // Batch stroke
        if !normalPath.isEmpty {
            let strokeStyle = StrokeStyle(lineWidth: style.lineWidth, dash: style.dashPattern)
            context.stroke(normalPath, with: .color(style.strokeColor), style: strokeStyle)
        }
        if !animatedPath.isEmpty {
            let strokeStyle = StrokeStyle(lineWidth: style.lineWidth, dash: style.animatedDashPattern, dashPhase: -store.edgeDashPhase)
            context.stroke(animatedPath, with: .color(style.strokeColor), style: strokeStyle)
        }
        if !selectedPath.isEmpty {
            let strokeStyle = StrokeStyle(lineWidth: style.selectedLineWidth)
            context.stroke(selectedPath, with: .color(style.selectedStrokeColor), style: strokeStyle)
        }
        if !dropTargetPath.isEmpty {
            let strokeStyle = StrokeStyle(lineWidth: style.selectedLineWidth + 1)
            context.stroke(dropTargetPath, with: .color(.accentColor), style: strokeStyle)
        }

        // Edge labels (with background for readability)
        for (label, position) in labelsToDraw {
            let resolved = context.resolve(Text(label).font(.caption2).foregroundStyle(.secondary))
            let textSize = resolved.measure(in: CGSize(width: 200, height: 50))
            let padding: CGFloat = 4
            let bgRect = CGRect(
                x: position.x - textSize.width / 2 - padding,
                y: position.y - textSize.height / 2 - padding,
                width: textSize.width + padding * 2,
                height: textSize.height + padding * 2
            )
            let bgPath = Path(roundedRect: bgRect, cornerRadius: 4)
            let bgColor: Color = colorScheme == .dark ? Color(white: 0.2, opacity: 0.95) : Color(white: 1.0, opacity: 0.95)
            context.fill(bgPath, with: .color(bgColor))
            context.draw(resolved, at: position)
        }
    }

    // MARK: - Drawing: Nodes

    private func suppressesStandaloneDrawing(_ batch: NodeCompositePlan.Batch) -> Bool {
        batch.members.count == 1 && suppressedStandaloneNodeIDs.contains(batch.drawAtID)
    }

    private func prepareNodeDrawing(
        viewportPlan: FlowViewportRenderPlan?, compositePlan: NodeCompositePlan
    ) -> (symbols: [FlowNode<NodeData>], batches: [NodeCompositePlan.Batch], direct: [String: NodeDrawer]) {
        let nodes = store.nodes
        guard let viewportPlan else {
            return (nodes.filter { !compositePlan.memberIDs.contains($0.id)
                       && !suppressedStandaloneNodeIDs.contains($0.id) },
                    compositePlan.batches.filter { !suppressesStandaloneDrawing($0) }, [:])
        }
        // Without authoritative candidate IDs, any node could host LiveNode
        // content that the registrar hasn't discovered yet.
        guard let prepare = prepareDirectNodeDrawing, knownLiveNodeCandidates != nil || !isLiveNodeOverlayEnabled else {
            return (viewportPlan.preparedNodeIndices.compactMap {
                let node = nodes[$0]
                return suppressedStandaloneNodeIDs.contains(node.id) ? nil : node
            }, viewportPlan.preparedBatches.filter { !suppressesStandaloneDrawing($0) }, [:])
        }
        let snapshots = store.nodeSnapshots
        func drawer(for node: FlowNode<NodeData>) -> NodeDrawer? {
            guard knownLiveNodeCandidates?.contains(node.id) != true, snapshots[node.id] == nil,
                  !liveNodeInteractionCoordinator.hasLiveDrawingState(for: node.id) else { return nil }
            return prepare(node)
        }
        var symbols: [FlowNode<NodeData>] = []
        var direct: [String: NodeDrawer] = [:]
        for index in viewportPlan.preparedNodeIndices {
            let node = nodes[index]
            guard !suppressedStandaloneNodeIDs.contains(node.id) else { continue }
            if let draw = drawer(for: node) { direct[node.id] = draw }
            else { symbols.append(node) }
        }
        let batches = viewportPlan.preparedBatches.filter { batch in
            if suppressesStandaloneDrawing(batch) { return false }
            guard batch.members.count == 1, let node = store.nodeLookup[batch.drawAtID],
                  let draw = drawer(for: node) else { return true }
            direct[node.id] = draw
            return false
        }
        return (symbols, batches, direct)
    }

    private struct CompositeFallback: Identifiable {
        let batch: NodeCompositePlan.Batch
        let members: [FlowNode<NodeData>]
        let localVersion: UInt64?
        var id: String { batch.id }
    }

    private func prepareCompositeDrawings(_ batches: [NodeCompositePlan.Batch])
        -> (fallback: [CompositeFallback], direct: [String: NodeDrawer], symbols: [FlowDirectCompositeDrawing.Symbol]) {
        var fallback: [CompositeFallback] = []
        var direct: [String: NodeDrawer] = [:]
        var symbols: [FlowDirectCompositeDrawing.Symbol] = []
        let prepare = knownLiveNodeCandidates != nil || !isLiveNodeOverlayEnabled ? prepareDirectCompositeDrawing : nil
        let snapshots = store.nodeSnapshots
        let checksMembers = knownLiveNodeCandidates?.isEmpty == false || !snapshots.isEmpty
            || liveNodeInteractionCoordinator.hasLiveDrawingState
        for batch in batches {
            let members = batch.members.compactMap { store.nodeLookup[$0] }
            // Clients use the version callback to cache layout inputs for both
            // rendering paths, so prepare it before asking for direct paint.
            let localVersion = compositeContentVersionForMembers?(batch.id, members)
            if let prepare,
               !checksMembers || !batch.members.contains(where: { knownLiveNodeCandidates?.contains($0) == true
                   || snapshots[$0] != nil || liveNodeInteractionCoordinator.hasLiveDrawingState(for: $0) }),
               let drawing = prepare(members, batch.bounds) {
                direct[batch.id] = drawing.draw
                symbols.append(contentsOf: drawing.symbols)
            } else {
                fallback.append(.init(batch: batch, members: members, localVersion: localVersion))
            }
        }
        return (fallback, direct, symbols)
    }

    private func drawNodes(context: inout GraphicsContext, bounds: CGRect, compositePlan: NodeCompositePlan,
                           viewportPlan: FlowViewportRenderPlan?, directNodeDrawers: [String: NodeDrawer],
                           directBatches: [String: NodeDrawer]) {
        let timing = FlowPerformance.begin(scope: store.performanceScope)
        var attempted = 0
        var resolvedCount = 0
        var suppressed = 0
        var directCount = 0
        var directBatchCount = 0
        defer {
            timing?.count("flow.render.symbol.attempted", attempted)
            timing?.count("flow.render.symbol.resolved", resolvedCount)
            timing?.count("flow.render.node.suppressed", suppressed)
            if !directNodeDrawers.isEmpty {
                timing?.count("flow.render.node.direct_drawn", directCount)
            }
            if !directBatches.isEmpty {
                timing?.count("flow.render.batch.direct_drawn", directBatchCount)
            }
            timing?.end("flow.render.draw_nodes")
        }
        let viewport = store.viewport
        let visibleRect = bounds.insetBy(dx: -100, dy: -100)
        let usesLiveOverlay = isLiveNodeOverlayEnabled

        // Handle protrusion: resolved symbols include extra space for handles
        // that sit on the node border (half in, half out).
        let handleInset = FlowHandle.diameter / 2

        let units: [FlowViewportRenderPlan.Unit]
        if let viewportPlan {
            units = viewportPlan.drawUnits
        } else {
            units = store.nodeIndicesFrontToBack.reversed().flatMap { index -> [FlowViewportRenderPlan.Unit] in
                let node = store.nodes[index]
                if let batch = compositePlan.batchAtNodeID[node.id] { return [.batch(batch)] }
                return compositePlan.memberIDs.contains(node.id) ? [] : [.node(index)]
            }
        }
        for unit in units {
            switch unit {
            case let .batch(batch):
                guard !suppressesStandaloneDrawing(batch) else { continue }
                let bounds = batch.bounds
                let rect = CGRect(origin: viewport.canvasToScreen(bounds.origin),
                                  size: CGSize(width: bounds.width * viewport.zoom, height: bounds.height * viewport.zoom))
                if viewportPlan != nil || visibleRect.intersects(rect) {
                    if !directNodeDrawers.isEmpty, let draw = directNodeDrawers[batch.drawAtID],
                       let node = store.nodeLookup[batch.drawAtID] {
                        drawDirectNode(draw, position: node.position, viewport: viewport, context: context)
                        if timing != nil { directCount += 1 }
                        continue
                    }
                    if let draw = directBatches[batch.id] {
                        drawDirectNode(draw, position: bounds.origin, viewport: viewport, context: context)
                        if timing != nil { directBatchCount += 1 }
                        continue
                    }
                    if timing != nil { attempted += 1 }
                    if let symbol = context.resolveSymbol(id: CompositeNodeSymbolID(rootID: batch.id)) {
                        if timing != nil { resolvedCount += 1 }
                        context.draw(symbol, in: rect)
                    }
                }
            case let .node(index):
                let node = store.nodes[index]
                guard !suppressedStandaloneNodeIDs.contains(node.id) else { continue }
                let geometry = LiveNodeScreenGeometry(
                    nodePosition: node.position,
                    nodeSize: node.size,
                    viewport: viewport,
                    handleInset: handleInset
                )

                guard viewportPlan != nil || visibleRect.intersects(geometry.drawRect) else { continue }

                if usesLiveOverlay {
                    // Canvas and overlay share drawing ownership through warmup,
                    // interaction, capture handoff, failure and viewport gestures.
                    let presentationState = LiveNodePresentationState(
                        isLiveNode: liveNodeInteractionCoordinator.liveNodeIDs.contains(node.id),
                        hasSnapshot: store.nodeSnapshots[node.id] != nil,
                        mountPolicy: liveNodeInteractionCoordinator.mountPolicy(for: node.id),
                        hasInteractionIntent: liveNodeInteractionPredicate(node, store),
                        keepsOverlayVisibleForHandoff: liveNodeInteractionCoordinator
                            .isRenderedInteractive(node.id),
                        isViewportInteracting: isViewportInteracting
                    )
                    if presentationState.suppressesCanvas {
                        if timing != nil { suppressed += 1 }
                        continue
                    }
                }

                if !directNodeDrawers.isEmpty, let draw = directNodeDrawers[node.id] {
                    drawDirectNode(draw, position: node.position, viewport: viewport, context: context)
                    if timing != nil { directCount += 1 }
                    continue
                }

                if timing != nil { attempted += 1 }
                if let resolved = context.resolveSymbol(id: node.id) {
                    if timing != nil { resolvedCount += 1 }
                    context.draw(resolved, in: geometry.drawRect)
                }
            }
        }
    }

    private func drawDirectNode(_ draw: NodeDrawer, position: CGPoint, viewport: Viewport, context: GraphicsContext) {
        var local = context
        let origin = viewport.canvasToScreen(position)
        local.translateBy(x: origin.x, y: origin.y)
        local.scaleBy(x: viewport.zoom, y: viewport.zoom)
        draw(&local)
    }

    var isLiveNodeOverlayEnabled: Bool {
        liveNodeSupport == .enabled
            && (knownLiveNodeCandidates?.isEmpty != true || liveNodeInteractionCoordinator.hasLiveDrawingState)
    }

    // MARK: - Drawing: Selection Rect

    private func drawSelectionRect(context: inout GraphicsContext) {
        guard let selectionRect = store.selectionRect else { return }
        let viewport = store.viewport

        let screenOrigin = viewport.canvasToScreen(selectionRect.rect.origin)
        let screenEnd = viewport.canvasToScreen(
            CGPoint(x: selectionRect.rect.maxX, y: selectionRect.rect.maxY)
        )
        let rect = CGRect(
            x: screenOrigin.x, y: screenOrigin.y,
            width: screenEnd.x - screenOrigin.x,
            height: screenEnd.y - screenOrigin.y
        ).standardized

        let path = Path(rect)
        context.fill(path, with: .color(.blue.opacity(0.1)))
        context.stroke(path, with: .color(.blue.opacity(0.5)), lineWidth: 1)
    }

    // MARK: - Drawing: Connection Draft

    private func drawConnectionDraft(context: inout GraphicsContext, canvasSize: CGSize) {
        guard let draft = store.connectionDraft else { return }
        let viewport = store.viewport

        let sourcePoint = store.handleInfo(nodeID: draft.sourceNodeID, handleID: draft.sourceHandleID)?.point
            ?? store.nodeLookup[draft.sourceNodeID].map {
                CGPoint(x: $0.position.x + $0.size.width / 2, y: $0.position.y + $0.size.height / 2)
            }
            ?? .zero

        let screenFrom = viewport.canvasToScreen(sourcePoint)
        let target = resolvedDraftTarget(for: draft)
        let screenTo = target?.screenPoint ?? draft.currentPoint
        let targetPosition = target?.position ?? inferTargetPosition(from: screenFrom, to: screenTo)
        let calculator = FlowStore<NodeData>.pathCalculator(for: store.configuration.defaultEdgePathType)
        let edgePath = calculator.path(
            from: screenFrom, sourcePosition: draft.sourceHandlePosition,
            to: screenTo, targetPosition: targetPosition
        )

        context.stroke(
            edgePath.path,
            with: .color(.blue.opacity(0.5)),
            style: StrokeStyle(lineWidth: 2, dash: [6, 3])
        )
    }

    // MARK: - Gestures

    private var primaryDragGesture: some Gesture {
        DragGesture(minimumDistance: 3)
            .onChanged { value in
                if case .none = dragMode {
                    let canvasPoint = store.viewport.screenToCanvas(value.startLocation)

                    if let handleHit = store.hitTestHandle(at: canvasPoint) {
                        dragMode = .connection(handleHit)
                        store.beginConnection(
                            nodeID: handleHit.nodeID,
                            handleID: handleHit.handleID,
                            handleType: handleHit.handleType,
                            handlePosition: handleHit.handlePosition
                        )
                    } else if let nodeID = store.hitTestNode(at: canvasPoint) {
                        guard store.beginNodeDragFromPointer(nodeID, mode: .replace) else {
                            dragMode = .none
                            return
                        }
                        dragMode = .nodeMove
                    } else if store.configuration.selectionEnabled,
                              store.configuration.multiSelectionEnabled {
                        let canvasStart = store.viewport.screenToCanvas(value.startLocation)
                        dragMode = .selection(origin: canvasStart)
                        store.beginSelectionRect()
                    }
                }

                switch dragMode {
                case .none:
                    break
                case .selection(let origin):
                    let canvasCurrent = store.viewport.screenToCanvas(value.location)
                    let rect = SelectionRect(
                        origin: origin,
                        size: CGSize(
                            width: canvasCurrent.x - origin.x,
                            height: canvasCurrent.y - origin.y
                        )
                    )
                    store.updateSelectionRect(rect)
                    store.selectInRect(rect)
                case .nodeMove:
                    store.updateNodeDrag(translation: value.translation)
                case .connection:
                    let canvasPoint = store.viewport.screenToCanvas(value.location)
                    let target = draftConnectionTarget(at: canvasPoint)
                    store.updateConnection(
                        to: value.location,
                        targetNodeID: target?.nodeID,
                        targetHandleID: target?.handleID
                    )
                }

                #if os(macOS)
                syncDragCursor(for: dragMode)
                #endif
            }
            .onEnded { value in
                switch dragMode {
                case .selection:
                    store.endSelectionRect()
                case .nodeMove:
                    store.endNodeDrag()
                case .connection(let handle):
                    let canvasPoint = store.viewport.screenToCanvas(value.location)
                    if let target = draftConnectionTarget(at: canvasPoint, from: handle) {
                        store.endConnection(targetNodeID: target.nodeID, targetHandleID: target.handleID)
                    } else {
                        store.cancelConnection()
                    }
                case .none:
                    break
                }
                dragMode = .none

                #if os(macOS)
                syncDragCursor(for: dragMode)
                #endif
            }
    }


    private var magnifyGesture: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let timing = FlowPerformance.begin(scope: store.performanceScope)
                defer { timing?.end("flow.viewport.input.magnify.gesture") }
                guard store.configuration.zoomEnabled else { return }
                beginViewportInteraction()
                let factor = value.magnification / lastMagnification
                lastMagnification = value.magnification
                store.zoom(by: factor, anchor: value.startLocation)
            }
            .onEnded { _ in
                lastMagnification = 1.0
                endViewportInteractionImmediately()
            }
    }

    // MARK: - Tap

    private func handleTap(at location: CGPoint, isAdditive: Bool = false) {
        let canvasPoint = store.viewport.screenToCanvas(location)

        // Determine tap target via hit testing
        let currentTarget: DoubleTapTarget
        if let nodeID = store.hitTestNode(at: canvasPoint) {
            currentTarget = .node(nodeID)
        } else if let edgeID = store.hitTestEdge(at: canvasPoint) {
            currentTarget = .edge(edgeID)
        } else {
            currentTarget = .canvas
        }

        // Perform single-tap action immediately (no delay)
        let selectionMode: FlowSelectionMode = isAdditive ? .toggle : .replace
        switch currentTarget {
        case .node(let nodeID):
            store.selectNodeFromPointer(nodeID, mode: selectionMode)
        case .edge(let edgeID):
            store.selectEdgeFromPointer(edgeID, mode: selectionMode)
        case .canvas, .none:
            store.selectCanvasFromPointer(mode: selectionMode)
        }

        // Double-tap detection
        if !isAdditive {
            if doubleTapDetector.recordTap(target: currentTarget) {
                switch currentTarget {
                case .node(let nodeID):
                    store.onNodeDoubleTap?(nodeID)
                case .edge(let edgeID):
                    store.onEdgeDoubleTap?(edgeID)
                case .canvas:
                    store.onCanvasDoubleTap?(canvasPoint)
                case .none:
                    break
                }
            }
        } else {
            doubleTapDetector.reset()
        }
    }

    // MARK: - Cursor (macOS)

    #if os(macOS)
    private func dragCursorKind(for mode: CanvasDragMode) -> DragCursorKind? {
        switch mode {
        case .nodeMove: .closedHand
        case .connection: .crosshair
        case .selection, .none: nil
        }
    }

    private func syncDragCursor(for mode: CanvasDragMode) {
        let desired = dragCursorKind(for: mode)
        if desired != pushedDragCursor {
            if pushedDragCursor != nil {
                NSCursor.pop()
            }
            if let desired {
                desired.cursor.push()
            }
            pushedDragCursor = desired
        }
        if let desired {
            desired.cursor.set()
        }
    }

    private func releaseDragCursorIfNeeded() {
        if pushedDragCursor != nil {
            NSCursor.pop()
            pushedDragCursor = nil
        }
    }

    #endif

    // MARK: - Viewport Interaction

    private func beginViewportInteraction() {
        isViewportInteracting = true
        viewportInteractionResetTask?.cancel()
    }

    private func scheduleEndViewportInteraction(after delay: UInt64 = 120_000_000) {
        viewportInteractionResetTask?.cancel()
        viewportInteractionResetTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: delay)
            if !Task.isCancelled {
                isViewportInteracting = false
            }
        }
    }

    private func endViewportInteractionImmediately() {
        viewportInteractionResetTask?.cancel()
        viewportInteractionResetTask = nil
        isViewportInteracting = false
    }

    #if os(macOS)
    private func logCanvasScrollPanStart(delta: CGSize, location: CGPoint, canvasSize: CGSize) {
        let canvasPoint = store.viewport.screenToCanvas(location)
        print(
            "[SwiftFlow][CanvasScroll] source=flow event=panStart "
                + "location=\(formatCanvasScrollPoint(location)) "
                + "canvas=\(formatCanvasScrollPoint(canvasPoint)) "
                + "delta=\(formatCanvasScrollSize(delta)) "
                + "viewportOffset=\(formatCanvasScrollPoint(store.viewport.offset)) "
                + "zoom=\(formatCanvasScrollNumber(store.viewport.zoom)) "
                + "canvasSize=\(formatCanvasScrollSize(canvasSize))"
        )
    }

    private func logCanvasScrollIgnored(delta: CGSize, location: CGPoint, canvasSize: CGSize, reason: String) {
        let canvasPoint = store.viewport.screenToCanvas(location)
        print(
            "[SwiftFlow][CanvasScroll] source=flow event=ignored reason=\(reason) "
                + "location=\(formatCanvasScrollPoint(location)) "
                + "canvas=\(formatCanvasScrollPoint(canvasPoint)) "
                + "delta=\(formatCanvasScrollSize(delta)) "
                + "canvasSize=\(formatCanvasScrollSize(canvasSize))"
        )
    }

    private func formatCanvasScrollPoint(_ point: CGPoint) -> String {
        "(\(formatCanvasScrollNumber(point.x)), \(formatCanvasScrollNumber(point.y)))"
    }

    private func formatCanvasScrollSize(_ size: CGSize) -> String {
        "(\(formatCanvasScrollNumber(size.width)), \(formatCanvasScrollNumber(size.height)))"
    }

    private func formatCanvasScrollNumber(_ value: CGFloat) -> String {
        String(format: "%.1f", Double(value))
    }

    // Both CanvasHostView and CanvasHoverTrackingView resolve cursors here.
    // Filtering only the hover tracker lets the host overwrite control cursors.
    func cursor(at location: CGPoint) -> NSCursor {
        guard hoverExclusionSource?.contains(location) != true else {
            return .arrow
        }
        switch dragMode {
        case .nodeMove:
            return .closedHand
        case .connection:
            return .crosshair
        case .selection, .none:
            break
        }

        let canvasPoint = store.viewport.screenToCanvas(location)
        if store.hitTestHandle(at: canvasPoint) != nil {
            return .crosshair
        }
        if let nodeID = store.hitTestNode(at: canvasPoint),
           let node = store.nodeLookup[nodeID],
           node.isDraggable {
            return .openHand
        }
        return .arrow
    }
    #endif

    // MARK: - Drawing: Edges (symbol-based)

    private func drawEdgesViaSymbols(context: inout GraphicsContext, bounds: CGRect) {
        let viewport = store.viewport
        let visibleRect = bounds.insetBy(dx: -50, dy: -50)

        for edge in store.edges {
            guard let geometry = computeEdgeGeometry(for: edge) else { continue }

            let screenMin = viewport.canvasToScreen(geometry.bounds.origin)
            let screenMax = viewport.canvasToScreen(
                CGPoint(x: geometry.bounds.maxX, y: geometry.bounds.maxY)
            )
            let screenBounds = CGRect(
                x: screenMin.x, y: screenMin.y,
                width: screenMax.x - screenMin.x,
                height: screenMax.y - screenMin.y
            ).standardized

            guard visibleRect.intersects(screenBounds) else { continue }

            if let resolved = context.resolveSymbol(id: EdgeSymbolID(edgeID: edge.id)) {
                context.draw(resolved, in: screenBounds)
            }
        }
    }

    private func computeEdgeGeometry(for edge: FlowEdge) -> EdgeGeometry? {
        store.edgeGeometry(for: edge)
    }

    @ViewBuilder
    private func edgeSymbolView(edge: FlowEdge, builder: @escaping (FlowEdge, EdgeGeometry) -> AnyView) -> some View {
        if let geometry = computeEdgeGeometry(for: edge) {
            builder(edge, geometry)
                .frame(width: geometry.bounds.width, height: geometry.bounds.height)
                .tag(EdgeSymbolID(edgeID: edge.id))
        }
    }

    // MARK: - Helpers

    private func transformedPath(_ path: Path, viewport: Viewport) -> Path {
        let transform = CGAffineTransform(scaleX: viewport.zoom, y: viewport.zoom)
            .concatenating(CGAffineTransform(translationX: viewport.offset.x, y: viewport.offset.y))
        return Path(path.cgPath.copy(using: [transform]) ?? path.cgPath)
    }

    private func nodeSymbolContent(_ node: FlowNode<NodeData>) -> some View {
        let context = nodeRenderContext(for: node)
        return nodeContentBuilder(node, context)
            .environment(\.flowNodeRenderPhase, .rasterize)
            .environment(\.flowNodeID, node.id)
            .environment(\.isFlowNodeSelected, store.selectedNodeIDs.contains(node.id))
            .environment(\.isFlowNodeHovered, store.hoveredNodeID == node.id)
            .environment(\.isFlowNodeFocused, store.focusedTarget == .node(node.id))
            .environment(\.liveNodeEnvironment, LiveNodeEnvironment(id: node.id, size: node.size, snapshot: context.snapshot))
    }

    private func nodeRenderContext(for node: FlowNode<NodeData>) -> NodeRenderContext {
        let connectedHandleID: String? = {
            guard let draft = store.connectionDraft,
                  draft.targetNodeID == node.id else { return nil }
            return draft.targetHandleID
        }()
        return NodeRenderContext(
            connectedHandleID: connectedHandleID,
            snapshot: store.nodeSnapshots[node.id]
        )
    }

    private func draftConnectionTarget(
        at canvasPoint: CGPoint,
        from handle: HandleHitResult? = nil
    ) -> (nodeID: String, handleID: String)? {
        let sourceHandle = handle ?? connectionSourceHandle()
        guard let sourceHandle else { return nil }
        let targetType: HandleType = sourceHandle.handleType == .source ? .target : .source
        return store.findNearestHandle(
            at: canvasPoint,
            excludingNodeID: sourceHandle.nodeID,
            targetType: targetType,
            threshold: 40
        )
    }

    private func connectionSourceHandle() -> HandleHitResult? {
        guard let draft = store.connectionDraft else { return nil }
        return HandleHitResult(
            nodeID: draft.sourceNodeID,
            handleID: draft.sourceHandleID,
            handleType: draft.sourceHandleType,
            handlePosition: draft.sourceHandlePosition
        )
    }

    private func resolvedDraftTarget(for draft: ConnectionDraft) -> (screenPoint: CGPoint, position: HandlePosition)? {
        guard let targetNodeID = draft.targetNodeID else { return nil }
        if let targetHandleID = draft.targetHandleID,
           let handleInfo = store.handleInfo(nodeID: targetNodeID, handleID: targetHandleID) {
            return (
                screenPoint: store.viewport.canvasToScreen(handleInfo.point),
                position: handleInfo.position
            )
        }
        guard let node = store.nodeLookup[targetNodeID] else { return nil }
        let center = CGPoint(x: node.position.x + node.size.width / 2, y: node.position.y + node.size.height / 2)
        let screenCenter = store.viewport.canvasToScreen(center)
        let sourceScreenPoint = store.viewport.canvasToScreen(
            store.handleInfo(nodeID: draft.sourceNodeID, handleID: draft.sourceHandleID)?.point ?? center
        )
        return (
            screenPoint: screenCenter,
            position: inferTargetPosition(from: sourceScreenPoint, to: screenCenter)
        )
    }


    private func inferTargetPosition(from source: CGPoint, to target: CGPoint) -> HandlePosition {
        let dx = target.x - source.x
        let dy = target.y - source.y
        if abs(dx) > abs(dy) {
            return dx > 0 ? .left : .right
        } else {
            return dy > 0 ? .top : .bottom
        }
    }
}

// MARK: - CanvasDragMode

private enum CanvasDragMode {
    case none
    case selection(origin: CGPoint)
    /// Active node-move drag. The session payload (start positions,
    /// multi-select expansion) lives on `FlowStore.nodeDragSession` so
    /// every drag site — Canvas-level and external `flowDragHandle`
    /// modifier alike — funnels through the same dispatch.
    case nodeMove
    case connection(HandleHitResult)
}

private struct EdgeSymbolID: Hashable {
    let edgeID: String
}

#if os(macOS)
private enum DragCursorKind: Equatable {
    case closedHand
    case crosshair

    var cursor: NSCursor {
        switch self {
        case .closedHand: .closedHand
        case .crosshair: .crosshair
        }
    }
}
#endif

struct CompositeInteractionIdentity {
    let hover: String?
    let focus: FlowFocusTarget?

    static func resolve(members: Set<String>, hover: String?, focus: FlowFocusTarget?, scoped: Bool) -> Self {
        guard scoped else { return .init(hover: hover, focus: focus) }
        let memberHover = hover.flatMap { members.contains($0) ? $0 : nil }
        let memberFocus: FlowFocusTarget?
        if case let .node(id) = focus, members.contains(id) { memberFocus = focus }
        else { memberFocus = nil }
        return .init(hover: memberHover, focus: memberFocus)
    }
}

/// The local signature deliberately excludes a common world translation.
/// Geometry is applied by drawNodes; content/style/state still invalidate pixels.
struct CompositeNodeContent<Data: Sendable & Hashable, Content: View>: View, Equatable {
    let nodes: [FlowNode<Data>]
    let contexts: [NodeRenderContext]
    let bounds: CGRect
    let contentVersion: UInt64
    let hoveredID: String?
    let focusedTarget: FlowFocusTarget?
    var directContent: (([FlowNode<Data>], CGRect) -> AnyView?)? = nil
    let content: (FlowNode<Data>) -> Content

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.contentVersion == rhs.contentVersion, lhs.bounds.size == rhs.bounds.size,
              lhs.contexts == rhs.contexts, lhs.hoveredID == rhs.hoveredID,
              lhs.focusedTarget == rhs.focusedTarget, lhs.nodes.count == rhs.nodes.count else { return false }
        return zip(lhs.nodes, rhs.nodes).allSatisfy { left, right in
            var a = left, b = right
            a.position = CGPoint(x: a.position.x - lhs.bounds.minX, y: a.position.y - lhs.bounds.minY)
            b.position = CGPoint(x: b.position.x - rhs.bounds.minX, y: b.position.y - rhs.bounds.minY)
            return a == b
        }
    }

    var body: some View {
        if let direct = directContent?(nodes, bounds) {
            direct.frame(width: bounds.width, height: bounds.height)
        } else {
            memberContent
        }
    }

    private var memberContent: some View {
        ZStack(alignment: .topLeading) {
            ForEach(nodes) { node in
                content(node)
                    .frame(width: node.size.width + FlowHandle.diameter,
                           height: node.size.height + FlowHandle.diameter)
                    .position(x: node.frame.midX - bounds.minX, y: node.frame.midY - bounds.minY)
            }
        }
        .frame(width: bounds.width, height: bounds.height)
    }
}
