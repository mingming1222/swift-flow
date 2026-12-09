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
    let visualBounds: (FlowNode<Data>) -> FlowVisualBounds
}

/// Stable document-space bounds in painter order, separate from the camera.
struct FlowViewportCoverage {
    struct Entry {
        let unit: FlowViewportRenderPlan.Unit
        let nodeID: String
        let bounds: CGRect?
    }

    let entries: [Entry]
    let nodeCount: Int
    let unknownUnitCount: Int

    @MainActor
    init<Data: Sendable & Hashable>(store: FlowStore<Data>, composite: NodeCompositePlan,
                                    visualBounds: (FlowNode<Data>) -> FlowVisualBounds) {
        let timing = FlowPerformance.begin(scope: store.performanceScope)
        defer { timing?.end("flow.render.viewport_coverage") }
        let nodes = store.nodes
        let lookup = store.nodeLookup
        let order = store.nodeIndicesFrontToBack.reversed()
        let inset = FlowHandle.diameter / 2
        func valid(_ rect: CGRect) -> Bool {
            !rect.isNull && !rect.isInfinite && rect.origin.x.isFinite && rect.origin.y.isFinite
                && rect.width.isFinite && rect.height.isFinite
        }
        func bounds(of node: FlowNode<Data>) -> CGRect? {
            let frame = node.frame
            guard case let .bounded(rect) = visualBounds(node), valid(rect), valid(frame) else { return nil }
            return rect.standardized.union(frame.insetBy(dx: -inset, dy: -inset))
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
        for index in order {
            let node = nodes[index]
            if let batch = composite.batchAtNodeID[node.id] {
                let rect = bounds(of: batch)
                if rect == nil { unknown += 1 }
                entries.append(.init(unit: .batch(batch), nodeID: node.id, bounds: rect))
            }
            guard !composite.memberIDs.contains(node.id) else { continue }
            let rect = bounds(of: node)
            if rect == nil { unknown += 1 }
            entries.append(.init(unit: .node(index), nodeID: node.id, bounds: rect))
        }
        self.entries = entries
        nodeCount = order.count
        unknownUnitCount = unknown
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
                 visualBounds: (FlowNode<Data>) -> FlowVisualBounds) -> Preparation {
        func build() -> Preparation {
            let composite = store.compositeNodePlan(roots: roots, atomic: atomic)
            return .init(composite: composite, coverage: .init(store: store, composite: composite, visualBounds: visualBounds))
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

    init(coverage: FlowViewportCoverage, viewport: Viewport, canvasSize: CGSize,
         preloadMargin: CGFloat, retainedIDs: Set<String>, performanceScope: UInt64 = 0) {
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
        let preparedRect = canvasRect(preloadMargin), visibleRect = canvasRect(0)
        func overlaps(_ bounds: CGRect?, _ viewport: CGRect?) -> Bool {
            guard let bounds, let viewport else { return true }
            return bounds.minX <= viewport.maxX && bounds.maxX >= viewport.minX
                && bounds.minY <= viewport.maxY && bounds.maxY >= viewport.minY
        }
        var preparedNodes: [Int] = [], batches: [NodeCompositePlan.Batch] = [], draw: [Unit] = []
        for entry in coverage.entries {
            let nearby = overlaps(entry.bounds, preparedRect)
            switch entry.unit {
            case let .node(index):
                if nearby || retainedIDs.contains(entry.nodeID) { preparedNodes.append(index) }
            case let .batch(batch):
                if nearby || (!retainedIDs.isEmpty && batch.members.contains(where: retainedIDs.contains)) {
                    batches.append(batch)
                }
            }
            if overlaps(entry.bounds, visibleRect) { draw.append(entry.unit) }
        }
        preparedNodeIndices = preparedNodes
        preparedBatches = batches
        drawUnits = draw
        unknownUnitCount = coverage.unknownUnitCount
        timing?.count("flow.render.viewport.scanned", coverage.nodeCount)
        timing?.count("flow.render.viewport.prepared_nodes", preparedNodes.count)
        timing?.count("flow.render.viewport.prepared_batches", batches.count)
        timing?.count("flow.render.viewport.draw_units", draw.count)
        timing?.count("flow.render.viewport.unknown_units", unknownUnitCount)
        timing?.count("flow.render.viewport.invalid", valid ? 0 : 1)
    }
}
