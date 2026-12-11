import Testing
import SwiftUI
@testable import SwiftFlow

@Suite @MainActor struct ViewportRenderPlanTests {
    @Test func keepsFullBatchWhenOnlyChildIsVisible() throws {
        let nodes = [FlowNode(id: "group", position: .init(x: 1000, y: 1000), data: "group"),
                     FlowNode(id: "child", position: .init(x: 30, y: 30), data: "child", parentID: "group"),
                     FlowNode(id: "far", position: .init(x: 2000, y: 2000), data: "far")]
        let store = FlowStore(nodes: nodes)
        let composite = store.compositeNodePlan(roots: ["group"], atomic: true)
        let batch = try #require(composite.batches.first)
        let coverage = FlowViewportCoverage(store: store, composite: composite) { .bounded($0.frame) }
        let result = FlowViewportRenderPlan(coverage: coverage, viewport: .init(),
            canvasSize: .init(width: 200, height: 200), preloadMargin: 100, retainedIDs: [])
        #expect(result.preparedBatches.count == 1)
        #expect(result.preparedBatches[0].members == batch.members)
        #expect(result.preparedBatches[0].bounds == batch.bounds)
        #expect(result.preparedBatches[0].drawAtID == batch.drawAtID)
        #expect(result.preparedNodeIndices.isEmpty)
        #expect(result.drawUnits.count == 1)
    }

    @Test func unknownAndExplicitRetentionStayPreparedAndInvalidViewportIsConservative() {
        let nodes = [FlowNode(id: "far", position: .init(x: 1000, y: 0), data: "far"),
                     FlowNode(id: "unknown", position: .init(x: 2000, y: 0), data: "unknown")]
        let store = FlowStore(nodes: nodes)
        let coverage = FlowViewportCoverage(store: store, composite: store.compositeNodePlan(roots: [])) {
            $0.id == "unknown" ? .unknown : .bounded($0.frame)
        }
        func plan(size: CGSize) -> FlowViewportRenderPlan {
            .init(coverage: coverage, viewport: .init(offset: .init(x: -20, y: 0), zoom: 2),
                canvasSize: size, preloadMargin: 100, retainedIDs: ["far"])
        }
        let valid = plan(size: .init(width: 200, height: 200))
        #expect(valid.preparedNodeIndices == [0, 1])
        #expect(valid.unknownUnitCount == 1)
        #expect(valid.drawUnits.count == 1)
        #expect(plan(size: .zero).drawUnits.count == 2)
    }

    @Test func marginUsesScreenPointsAndOrderingIsUnchanged() {
        let nodes = [FlowNode(id: "visible", position: .init(x: 20, y: 20), data: "visible"),
                     FlowNode(id: "near", position: .init(x: 130, y: 20), data: "near"),
                     FlowNode(id: "far", position: .init(x: 260, y: 20), data: "far")]
        let store = FlowStore(nodes: nodes)
        let coverage = FlowViewportCoverage(store: store, composite: store.compositeNodePlan(roots: [])) { .bounded($0.frame) }
        let result = FlowViewportRenderPlan(coverage: coverage,
            viewport: .init(offset: .init(x: -20, y: 0), zoom: 2), canvasSize: .init(width: 200, height: 200),
            preloadMargin: 100, retainedIDs: [])
        #expect(result.preparedNodeIndices == [0, 1])
        #expect(result.drawUnits.count == 1)
    }

    @Test func touchingViewportBoundaryIsVisibleAndInvalidBoundsAreUnknown() {
        let nodes = [FlowNode(id: "edge", position: .init(x: 205, y: 20), size: .init(width: 20, height: 20), data: "edge"),
                     FlowNode(id: "invalid", position: .init(x: 400, y: 0), data: "invalid"),
                     FlowNode(id: "unbounded", position: .init(x: 700, y: 0), data: "unbounded")]
        let store = FlowStore(nodes: nodes)
        let coverage = FlowViewportCoverage(store: store, composite: store.compositeNodePlan(roots: [])) {
            switch $0.id {
            case "invalid": .bounded(.init(x: CGFloat.nan, y: 0, width: 1, height: 1))
            case "unbounded": .bounded(.infinite)
            default: .bounded($0.frame)
            }
        }
        let result = FlowViewportRenderPlan(coverage: coverage, viewport: .init(),
            canvasSize: .init(width: 200, height: 200), preloadMargin: 0, retainedIDs: [])
        #expect(result.preparedNodeIndices == [0, 1, 2])
        #expect(result.unknownUnitCount == 2)
        #expect(result.drawUnits.count == 3)
    }

    @Test func moreDistantKnownNodesDoNotExpandPreparedSymbols() {
        func plan(_ count: Int) -> FlowViewportRenderPlan {
            let nodes = [FlowNode(id: "near", position: .init(x: 50, y: 50), data: "near")]
                + (0..<count).map { FlowNode(id: "far-\($0)", position: .init(x: 10_000 + $0 * 200, y: 10_000), data: "far") }
            let store = FlowStore(nodes: nodes)
            let coverage = FlowViewportCoverage(store: store, composite: store.compositeNodePlan(roots: [])) { .bounded($0.frame) }
            return .init(coverage: coverage, viewport: .init(), canvasSize: .init(width: 400, height: 300),
                preloadMargin: 100, retainedIDs: [])
        }
        let small = plan(10), large = plan(1000)
        #expect(small.preparedNodeIndices.count == 1)
        #expect(large.preparedNodeIndices.count == 1)
        #expect(small.drawUnits.count == 1)
        #expect(large.drawUnits.count == 1)
        #expect(large.unknownUnitCount == 0)
    }

    @Test func cameraReusesCompleteCoverageUntilAMemberMoves() {
        let size = CGSize(width: 20, height: 20)
        let store = FlowStore(nodes: [
            FlowNode(id: "root", position: .init(x: 700, y: 20), size: size, data: "group"),
            FlowNode(id: "child", position: .init(x: 240, y: 20), size: size, data: "child", parentID: "root"),
            FlowNode(id: "near", position: .init(x: 10, y: 20), size: size, data: "near")
        ])
        let cache = FlowViewportCoverageCache<String>()
        var resolutions = 0
        func plan(retaining ids: Set<String> = []) -> FlowViewportRenderPlan {
            let content = cache.prepare(store: store, roots: ["root"], atomic: true, revision: 0) {
                resolutions += 1
                return .bounded($0.frame)
            }
            return .init(coverage: content.coverage, viewport: store.viewport, canvasSize: .init(width: 100, height: 100),
                         preloadMargin: 0, retainedIDs: ids)
        }
        let initial = plan()
        #expect(initial.preparedNodeIndices == [2])
        #expect(initial.preparedBatches.isEmpty)
        let retained = plan(retaining: ["child"])
        #expect(retained.preparedBatches.map(\.id) == ["root"])
        #expect(retained.drawUnits.count == 1)
        store.viewport = .init(offset: .init(x: -400, y: 0), zoom: 2)
        let panned = plan()
        #expect(panned.preparedNodeIndices.isEmpty)
        #expect(panned.preparedBatches.first?.members == ["root", "child"])
        #expect(panned.drawUnits.count == 1)
        #expect(resolutions == 3)
        store.moveNode("child", to: .init(x: 500, y: 20))
        #expect(plan().drawUnits.isEmpty)
        #expect(resolutions > 3)
    }

    @Test func coarseRejectionRefinesOnPanAndDoesNotDropRetainedOrUnknownNodes() {
        let size = CGSize(width: 20, height: 20)
        let store = FlowStore(nodes: [
            FlowNode(id: "visible-edge", position: .init(x: 205, y: 10), size: size, data: ""),
            FlowNode(id: "coarse-only-overlap", position: .init(x: 230, y: 10), size: size, data: ""),
            FlowNode(id: "pan-target", position: .init(x: 600, y: 10), size: size, data: ""),
            FlowNode(id: "retained", position: .init(x: 1000, y: 10), size: size, data: ""),
            FlowNode(id: "unknown", position: .init(x: 1500, y: 10), size: size, data: "")
        ])
        let cache = FlowViewportCoverageCache<String>()
        var resolved: [String] = []
        func exact(_ node: FlowNode<String>) -> FlowVisualBounds {
            resolved.append(node.id)
            return node.id == "unknown" ? .unknown : .bounded(node.frame)
        }
        func plan(offset: CGFloat = 0, width: CGFloat = 200, revision: UInt64 = 1) -> FlowViewportRenderPlan {
            let value = cache.prepare(store: store, roots: [], atomic: true, revision: revision,
                coarseVisualOutset: { $0.id == "unknown" ? nil : 50 }, visualBounds: exact)
            return .init(coverage: value.coverage, viewport: .init(offset: .init(x: offset, y: 0)),
                canvasSize: .init(width: width, height: 200), preloadMargin: 15, retainedIDs: ["retained"]) { index in
                let node = store.nodes[index]
                guard case let .bounded(rect) = exact(node) else { return nil }
                return FlowViewportCoverage.normalizedBounds(rect, frame: node.frame)
            }
        }
        let initial = plan()
        #expect(initial.preparedNodeIndices == [0, 3, 4])
        #expect(initial.drawUnits.count == 2)
        #expect(Set(resolved) == ["unknown", "visible-edge", "coarse-only-overlap"])
        resolved.removeAll()
        let panned = plan(offset: -550)
        #expect(panned.preparedNodeIndices == [2, 3, 4])
        #expect(panned.drawUnits.count == 2)
        #expect(resolved == ["pan-target"])
        resolved.removeAll()
        #expect(plan().drawUnits.count == 2)
        #expect(resolved.isEmpty)
        #expect(plan(width: 0).drawUnits.count == 5)
        #expect(resolved == ["retained"])
        store.updateNode("pan-target") { $0.position.x = 20 }
        #expect(plan().preparedNodeIndices == [0, 2, 3, 4])
        resolved.removeAll()
        #expect(plan(revision: 2).preparedNodeIndices == [0, 2, 3, 4])
        #expect(Set(resolved) == ["unknown", "visible-edge", "coarse-only-overlap", "pan-target"])
    }

    @Test func externalBoundsAndStoreReplacementRefreshCoverageWithoutChangingNodeIDs() {
        let size = CGSize(width: 20, height: 20)
        let original = FlowStore(nodes: [FlowNode(id: "item", position: .init(x: 500, y: 0), size: size, data: "")])
        let replacement = FlowStore(nodes: [FlowNode(id: "item", position: .zero, size: size, data: "")])
        let cache = FlowViewportCoverageCache<String>()
        var overflows = false
        func plan(_ store: FlowStore<String>, revision: UInt64?) -> FlowViewportRenderPlan {
            let value = cache.prepare(store: store, roots: [], atomic: true, revision: revision) {
                overflows ? .unknown : .bounded($0.frame)
            }
            return .init(coverage: value.coverage, viewport: .init(), canvasSize: .init(width: 100, height: 100),
                         preloadMargin: 0, retainedIDs: [])
        }
        #expect(plan(original, revision: 0).drawUnits.isEmpty)
        overflows = true
        #expect(plan(original, revision: 1).unknownUnitCount == 1)
        overflows = false
        #expect(plan(original, revision: nil).drawUnits.isEmpty)
        let replaced = plan(replacement, revision: 1)
        #expect(replaced.unknownUnitCount == 0)
        #expect(replaced.preparedNodeIndices == [0])
    }
}
