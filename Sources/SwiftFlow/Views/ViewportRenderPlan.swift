import CoreGraphics
import Observation

/// Conservative visual coverage in canvas coordinates. Unknown coverage is
/// always retained; callers must not infer it from a layout frame alone.
public enum FlowVisualBounds: Sendable {
    case bounded(CGRect)
    case unknown
}

struct ViewportCullingConfiguration<Data: Sendable & Hashable> {
    let preloadMargin: CGFloat
    let retainedNodeIDs: Set<String>
    let coverageRevision: () -> UInt64?
    let coarseVisualOutset: ((FlowNode<Data>) -> CGFloat?)?
    let visualBounds: (FlowNode<Data>) -> FlowVisualBounds
}

/// Stable document-space bounds in painter order, separate from the camera.
struct FlowViewportCoverage {
    enum Bounds {
        case detailed(CGRect?)
        case coarse(CGRect)
    }

    struct Entry {
        let unit: FlowViewportRenderPlan.Unit
        let nodeID: String
        let bounds: Bounds
    }

    let entries: [Entry]
    let nodeCount: Int
    let unknownUnitCount: Int
    // Empty until the first promising coarse candidate. The cache belongs to
    // this coverage revision, never to a particular camera position.
    @MainActor
    private final class Refinements {
        var byIndex: [Int: FlowVisualBounds] = [:]
    }
    private let refinements: Refinements?

    @MainActor
    func detailedBounds(at index: Int, resolve: (Int) -> CGRect?) -> (CGRect?, computed: Bool) {
        guard let refinements else { return (resolve(index), true) }
        if let cached = refinements.byIndex[index] {
            if case let .bounded(bounds) = cached { return (bounds, false) }
            return (nil, false)
        }
        let bounds = resolve(index)
        refinements.byIndex[index] = bounds.map(FlowVisualBounds.bounded) ?? .unknown
        return (bounds, true)
    }

    private static func valid(_ rect: CGRect) -> Bool {
        !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite && rect.width.isFinite && rect.height.isFinite
            && (rect.origin.x + rect.width).isFinite && (rect.origin.y + rect.height).isFinite
    }

    static func normalizedBounds(_ rect: CGRect, frame: CGRect) -> CGRect? {
        guard valid(rect), valid(frame) else { return nil }
        let inset = FlowHandle.diameter / 2
        let bounds = rect.standardized.union(frame.insetBy(dx: -inset, dy: -inset))
        return valid(bounds) ? bounds : nil
    }

    @MainActor
    init<Data: Sendable & Hashable>(store: FlowStore<Data>, composite: NodeCompositePlan,
                                    coarseVisualOutset: ((FlowNode<Data>) -> CGFloat?)? = nil,
                                    visualBounds: (FlowNode<Data>) -> FlowVisualBounds) {
        let timing = FlowPerformance.begin(scope: store.performanceScope)
        defer { timing?.end("flow.render.viewport_coverage") }
        let nodes = store.nodes
        let lookup = store.nodeLookup
        let order = store.nodeIndicesFrontToBack.reversed()
        var detailed = 0
        func bounds(of node: FlowNode<Data>) -> CGRect? {
            detailed += 1
            guard case let .bounded(rect) = visualBounds(node) else { return nil }
            return Self.normalizedBounds(rect, frame: node.frame)
        }
        func bounds(of batch: NodeCompositePlan.Batch) -> CGRect? {
            var result = CGRect.null
            for id in batch.members {
                guard let node = lookup[id], let bounds = bounds(of: node) else { return nil }
                result = result.union(bounds)
            }
            return result.isNull ? nil : result
        }
        var entries: [Entry] = []
        entries.reserveCapacity(nodes.count - composite.memberIDs.count + composite.batches.count)
        var unknown = 0
        var coarse = 0
        for index in order {
            let node = nodes[index]
            if let batch = composite.batchAtNodeID[node.id] {
                let rect = bounds(of: batch)
                if rect == nil { unknown += 1 }
                entries.append(.init(unit: .batch(batch), nodeID: node.id, bounds: .detailed(rect)))
            }
            guard !composite.memberIDs.contains(node.id) else { continue }
            if let outset = coarseVisualOutset?(node), outset.isFinite, outset >= 0 {
                let margin = max(outset, FlowHandle.diameter / 2)
                let rect = node.frame.insetBy(dx: -margin, dy: -margin)
                if Self.valid(rect) {
                    coarse += 1
                    entries.append(.init(unit: .node(index), nodeID: node.id, bounds: .coarse(rect)))
                    continue
                }
            }
            let rect = bounds(of: node)
            if rect == nil { unknown += 1 }
            entries.append(.init(unit: .node(index), nodeID: node.id, bounds: .detailed(rect)))
        }
        self.entries = entries
        nodeCount = order.count
        unknownUnitCount = unknown
        refinements = coarse == 0 ? nil : Refinements()
        timing?.count("flow.render.viewport.coarse_candidates", coarse)
        timing?.count("flow.render.viewport.detailed_eager", detailed)
    }
}

/// One mounted canvas caches one preparation. Neither the camera nor
/// transient retention are inputs; callers version their external ink.
@MainActor
final class FlowViewportCoverageCache<Data: Sendable & Hashable> {
    struct Preparation {
        let composite: NodeCompositePlan
        let coverage: FlowViewportCoverage
    }
    private struct Key: Equatable {
        let roots: Set<String>
        let atomic: Bool
        let revision: UInt64
    }
    @MainActor private final class Invalidation { var changed = false }
    private weak var store: FlowStore<Data>?
    private var entry: (key: Key, value: Preparation, invalidation: Invalidation)?

    func prepare(store: FlowStore<Data>, roots: Set<String>, atomic: Bool, revision: UInt64?,
                 coarseVisualOutset: ((FlowNode<Data>) -> CGFloat?)? = nil,
                 visualBounds: (FlowNode<Data>) -> FlowVisualBounds) -> Preparation {
        func build() -> Preparation {
            let composite = store.compositeNodePlan(roots: roots, atomic: atomic)
            return .init(composite: composite, coverage: .init(store: store, composite: composite,
                coarseVisualOutset: coarseVisualOutset, visualBounds: visualBounds))
        }
        guard let revision else {
            entry = nil
            return build()
        }
        func readStoreInputs() {
            _ = store.nodes
            _ = store.nodeLookup
            _ = store.nodeIndicesFrontToBack
        }
        // Preserve the surrounding SwiftUI dependencies even on a cache hit.
        readStoreInputs()
        let key = Key(roots: roots, atomic: atomic, revision: revision)
        if self.store === store, let entry, entry.key == key, !entry.invalidation.changed {
            FlowPerformance.count("flow.render.viewport_coverage.reused", scope: store.performanceScope)
            return entry.value
        }
        let invalidation = Invalidation()
        withObservationTracking(readStoreInputs) { [weak invalidation] in
            MainActor.assumeIsolated { invalidation?.changed = true }
        }
        let value = build()
        self.store = store
        entry = (key, value, invalidation)
        return value
    }
}

struct FlowViewportRenderPlan {
    enum Unit {
        case node(Int)
        case batch(NodeCompositePlan.Batch)
    }
    let preparedNodeIndices: [Int]
    let preparedBatches: [NodeCompositePlan.Batch]
    let drawUnits: [Unit]
    let unknownUnitCount: Int

    @MainActor
    init(coverage: FlowViewportCoverage, viewport: Viewport, canvasSize: CGSize,
         preloadMargin: CGFloat, retainedIDs: Set<String>, performanceScope: UInt64 = 0,
         refineStandalone: (Int) -> CGRect? = { _ in nil }) {
        let timing = FlowPerformance.begin(scope: performanceScope)
        defer { timing?.end("flow.render.viewport_plan") }
        let valid = canvasSize.width.isFinite && canvasSize.height.isFinite && canvasSize.width > 0 && canvasSize.height > 0
            && viewport.zoom.isFinite && viewport.zoom >= 0.01 && viewport.offset.x.isFinite && viewport.offset.y.isFinite
            && preloadMargin.isFinite && preloadMargin >= 0
        func canvasRect(_ margin: CGFloat) -> CGRect? {
            guard valid else { return nil }
            let a = viewport.screenToCanvas(.init(x: -margin, y: -margin))
            let b = viewport.screenToCanvas(.init(x: canvasSize.width + margin, y: canvasSize.height + margin))
            let rect = CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y).standardized
            return rect.isNull || rect.isInfinite || !rect.width.isFinite || !rect.height.isFinite ? nil : rect
        }
        let visibleRect = canvasRect(0), preparedRect = canvasRect(preloadMargin)
        func overlaps(_ bounds: CGRect?, _ viewport: CGRect?) -> Bool {
            guard let bounds, let viewport else { return true }
            return bounds.minX <= viewport.maxX && bounds.maxX >= viewport.minX
                && bounds.minY <= viewport.maxY && bounds.maxY >= viewport.minY
        }
        var preparedNodes: [Int] = [], batches: [NodeCompositePlan.Batch] = [], draw: [Unit] = []
        var unknown = coverage.unknownUnitCount, coarseRejected = 0, refined = 0
        for entry in coverage.entries {
            let bounds: CGRect?
            switch entry.bounds {
            case let .detailed(rect):
                bounds = rect
            case let .coarse(rect):
                guard case let .node(index) = entry.unit else { preconditionFailure("Only standalone nodes use coarse bounds") }
                // Also require a valid visible rect before rejecting: invalid
                // camera geometry conservatively admits every draw unit.
                if visibleRect != nil, !overlaps(rect, preparedRect) {
                    coarseRejected += 1
                    if retainedIDs.contains(entry.nodeID) { preparedNodes.append(index) }
                    continue
                }
                let result = coverage.detailedBounds(at: index, resolve: refineStandalone)
                bounds = result.0
                if result.computed { refined += 1 }
                if bounds == nil { unknown += 1 }
            }
            let nearby = overlaps(bounds, preparedRect)
            switch entry.unit {
            case let .node(index):
                if nearby || retainedIDs.contains(entry.nodeID) { preparedNodes.append(index) }
            case let .batch(batch):
                if nearby || (!retainedIDs.isEmpty && batch.members.contains(where: retainedIDs.contains)) {
                    batches.append(batch)
                }
            }
            if overlaps(bounds, visibleRect) { draw.append(entry.unit) }
        }
        preparedNodeIndices = preparedNodes
        preparedBatches = batches
        drawUnits = draw
        unknownUnitCount = unknown
        timing?.count("flow.render.viewport.coarse_rejected", coarseRejected)
        timing?.count("flow.render.viewport.detailed_refined", refined)
        timing?.count("flow.render.viewport.scanned", coverage.nodeCount)
        timing?.count("flow.render.viewport.prepared_nodes", preparedNodes.count)
        timing?.count("flow.render.viewport.prepared_batches", batches.count)
        timing?.count("flow.render.viewport.draw_units", draw.count)
        timing?.count("flow.render.viewport.unknown_units", unknownUnitCount)
        timing?.count("flow.render.viewport.invalid", valid ? 0 : 1)
    }
}
