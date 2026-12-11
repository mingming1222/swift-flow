import Foundation
import SwiftUI
import Synchronization
import Testing
@testable import SwiftFlow
#if os(macOS)
import AppKit
#endif

private final class PerformanceSamples: Sendable {
    private let storage = Mutex<[FlowPerformance.Sample]>([])
    func append(_ sample: FlowPerformance.Sample) { storage.withLock { $0.append(sample) } }
    var samples: [FlowPerformance.Sample] { storage.withLock { $0 } }
    func count(_ name: String) -> Int {
        samples.filter { $0.kind == .counter && $0.name.description == name }.reduce(0) { $0 + $1.count }
    }
    func durations(_ name: String) -> [FlowPerformance.Sample] {
        samples.filter { $0.kind == .duration && $0.name.description == name }
    }
}

@Suite(.serialized) @MainActor
struct FlowPerformanceTests {
    @Test func viewportAndPlansEmitActualWork() {
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        let nodes = [
            FlowNode(id: "root", position: .init(x: 10, y: 10), data: "private-root"),
            FlowNode(id: "child", position: .init(x: 20, y: 20), data: "private-child", parentID: "root"),
            FlowNode(id: "far", position: .init(x: 5000, y: 5000), data: "private-far")
        ]
        let store = FlowStore(nodes: nodes)
        store.performanceScope = 41
        store.pan(by: .init(width: 10, height: 5))
        store.pan(by: .zero)
        store.configuration.panEnabled = false
        store.pan(by: .init(width: 9, height: 9))
        store.zoom(by: 2, anchor: .zero)
        store.zoom(by: 100, anchor: .zero)
        store.configuration.zoomEnabled = false
        store.zoom(by: 2, anchor: .zero)
        let composite = store.compositeNodePlan(roots: ["root"], atomic: true)
        _ = store.compositeNodePlan(roots: ["root"], atomic: true)
        let coverage = FlowViewportCoverage(store: store, composite: composite) { .bounded($0.frame) }
        let plan = FlowViewportRenderPlan(coverage: coverage, viewport: .init(), canvasSize: .init(width: 400, height: 300),
            preloadMargin: 0, retainedIDs: [], performanceScope: 41)
        #expect(output.durations("flow.viewport.pan.apply").count == 3)
        #expect(output.count("flow.viewport.pan.changed") == 1)
        #expect(output.count("flow.viewport.pan.disabled") == 1)
        #expect(output.durations("flow.viewport.zoom.apply").count == 3)
        #expect(output.count("flow.viewport.zoom.changed") == 2)
        #expect(output.count("flow.viewport.zoom.clamped") == 1)
        #expect(output.count("flow.viewport.zoom.disabled") == 1)
        #expect(output.count("flow.render.composite.cache_hit") == 1)
        #expect(output.count("flow.render.composite.cache_miss") == 1)
        #expect(output.count("flow.render.composite.members") == composite.memberIDs.count)
        #expect(output.count("flow.render.viewport.scanned") == 3)
        #expect(output.count("flow.render.viewport.prepared_batches") == plan.preparedBatches.count)
        #expect(output.count("flow.render.viewport.draw_units") == 1)
        #expect(output.durations("flow.render.viewport_plan").count == 1)
        #expect(output.samples.allSatisfy { $0.scope == 41 && !$0.name.description.contains("private") })
    }

    @Test func captureCompletionAndStaleWritesAreDifferentOutcomes() async throws {
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        let registry = LiveNodeSnapshotRegistry()
        let image = try TestCGImageFactory.make(width: 20, height: 10)
        let snapshot = FlowNodeSnapshot(cgImage: image, scale: 1)
        registry.setNativeSnapshotProvider { snapshot }
        let provider = try #require(registry.preferredSnapshotProvider(allowsMountedView: false))
        let result = try #require(await registry.capture(using: provider, performanceScope: 42))
        _ = await registry.capture(using: { nil }, performanceScope: 42)
        let cancelled = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await registry.capture(using: provider, performanceScope: 42)
        }
        _ = await cancelled.value
        let store = FlowStore(nodes: [FlowNode(id: "node", position: .zero, data: "private")])
        store.performanceScope = 42
        let generation = store.currentSnapshotGeneration()
        store.setNodeSnapshot(result, for: "node", generation: generation)
        store.clearNodeSnapshot(for: "node")
        store.clearNodeSnapshot(for: "node")
        store.setNodeSnapshot(result, for: "node")
        store.updateNodeSize("node", size: .init(width: 200, height: 100))
        store.clearAllNodeSnapshots()
        store.setNodeSnapshot(result, for: "node", generation: generation)
        store.setNodeSnapshot(result, for: "missing")
        #expect(store.nodeSnapshots.isEmpty)
        #expect(output.count("flow.snapshot.capture.request") == 3)
        #expect(output.count("flow.snapshot.capture.completed") == 1)
        #expect(output.count("flow.snapshot.capture.failed") == 1)
        #expect(output.count("flow.snapshot.capture.cancelled") == 1)
        #expect(output.durations("flow.snapshot.capture.provider").count == 3)
        #expect(output.count("flow.snapshot.capture.pixels") == 200)
        #expect(output.count("flow.snapshot.write.accepted") == 2)
        #expect(output.count("flow.snapshot.write.stale") == 1)
        #expect(output.count("flow.snapshot.write.missing_node") == 1)
        #expect(output.count("flow.snapshot.invalidate.request") == 3)
        #expect(output.count("flow.snapshot.invalidate.removed") == 2)
        #expect(output.samples.allSatisfy { $0.scope == 42 })
    }

    @Test func disabledDoesNotEvaluateMetricsOrChangeResults() {
        FlowPerformance.configure(sink: nil)
        var evaluated = false
        func expensiveCount() -> Int { evaluated = true; return 3 }
        FlowPerformance.count("disabled", expensiveCount(), scope: 43)
        #expect(FlowPerformance.begin(scope: 43) == nil)
        #expect(!evaluated)
        let store = FlowStore<String>()
        store.pan(by: .init(width: 5, height: 7))
        #expect(store.viewport.offset == .init(x: 5, y: 7))
        let output = PerformanceSamples()
        FlowPerformance.configure { sample in
            output.append(sample)
            // Reconfiguration in a consumer callback must not deadlock.
            FlowPerformance.configure(sink: nil)
        }
        store.pan(by: .zero)
        let count = output.samples.count
        store.pan(by: .zero)
        #expect(output.samples.count == count)
        #expect(count > 0)
    }

    @Test func rasterizedCacheHitsAndMissesAreConsumerVisible() throws {
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        let node = FlowNode(id: "poster", position: .zero, size: .init(width: 20, height: 10), data: "private")
        let snapshot = FlowNodeSnapshot(cgImage: try TestCGImageFactory.make(width: 20, height: 10), scale: 1)
        for cached in [nil, snapshot] as [FlowNodeSnapshot?] {
            let view = LiveNode(node: node, content: { Color.red }, placeholder: { Color.gray })
                .environment(\.liveNodeEnvironment, LiveNodeEnvironment(id: node.id, size: node.size, snapshot: cached))
                .environment(\.flowPerformanceScope, 45)
            let renderer = ImageRenderer(content: view)
            #expect(renderer.cgImage != nil)
        }
        #expect(output.count("flow.snapshot.cache.hit") > 0)
        #expect(output.count("flow.snapshot.cache.miss") > 0)
        #expect(output.samples.allSatisfy { $0.scope == 45 })
    }

    #if os(macOS)
    @Test func emptyCanvasNotifiesWithTheDrawnSize() async throws {
        _ = NSApplication.shared
        var drawnSizes: [CGSize] = []
        let content = FlowCanvas(store: FlowStore<String>()) { _, _ in EmptyView() }
            .onCanvasFrameDrawn { drawnSizes.append($0) }
            .frame(width: 320, height: 240)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            if !drawnSizes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(drawnSizes.last == CGSize(width: 320, height: 240))
    }

    @Test func leftDrawingOverflowPreparesOffscreenInkWithoutMovingTheViewport() async throws {
        _ = NSApplication.shared
        let camera = Viewport(offset: .init(x: 10, y: 5), zoom: 2)
        let left = FlowNode(id: "left", position: .init(x: -35, y: 12), size: .init(width: 10, height: 10), data: "")
        let right = FlowNode(id: "right", position: .init(x: 65, y: 12), size: .init(width: 10, height: 10), data: "")
        let store = FlowStore(nodes: [left, right], viewport: camera)
        var drawn: [String: CGPoint] = [:]
        var reportedSize: CGSize?
        let content = FlowCanvas(store: store) { _, _ in EmptyView() }
            .liveNodeSupport(.disabled)
            .viewportCulling(preloadMargin: 0) { .bounded($0.frame) }
            .directNodeDrawing { node in
                { context in
                    drawn[node.id] = CGPoint(x: context.transform.tx, y: context.transform.ty)
                    context.fill(Path(CGRect(origin: .zero, size: node.size)), with: .color(.blue))
                }
            }
            .drawingOverflowOnLeft(80)
            .onCanvasFrameDrawn { reportedSize = $0 }
            .frame(width: 120, height: 100)
            .padding(.leading, 80)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            if reportedSize != nil { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(drawn == ["left": CGPoint(x: 20, y: 29)])
        #expect(reportedSize == CGSize(width: 120, height: 100))
        #expect(store.viewport == camera)
    }

    @Test func realCanvasDrawAndMountedReadinessReachConsumer() async throws {
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        _ = NSApplication.shared
        let directBack = FlowNode(id: "back", position: .init(x: 20, y: 20), data: "node", zIndex: -1)
        let directFront = FlowNode(id: "front", position: .init(x: 25, y: 23), data: "node", zIndex: 1)
        let store = FlowStore(nodes: [
            directFront, directBack,
            FlowNode(id: "fallback", position: .zero, data: "node"),
            FlowNode(id: "candidate", position: .zero, data: "node"),
            FlowNode(id: "snapshot", position: .zero, data: "node"),
            FlowNode(id: "external-editor", position: .zero, data: "node"),
            FlowNode(id: "external-editor-batch", position: .zero, data: "node"),
            FlowNode(id: "distant", position: .init(x: 100_000, y: 100_000), data: "node"),
        ], viewport: .init(offset: .init(x: 5, y: 10), zoom: 2))
        // Scenario gives closed leaves a singleton atomic batch; keep one
        // direct node outside a batch to verify their shared paint order.
        store.atomicCompositeRootIDs = ["back", "fallback", "snapshot", "external-editor-batch"]
        store.performanceScope = 44
        let image = try TestCGImageFactory.make(width: 20, height: 20)
        store.setNodeSnapshot(FlowNodeSnapshot(cgImage: image, scale: 1), for: "snapshot")
        let registry = LiveNodeSnapshotRegistry()
        var preparedIDs: Set<String> = []
        var symbolIDs: Set<String> = []
        var directDraws: [(id: String, transform: CGAffineTransform)] = []
        let content = FlowCanvas(store: store) { node, _ in
            symbolIDs.insert(node.id)
            return Color.red
        }
            .atomicCompositedNodes(contentVersionForMembers: { _, _ in 1 })
            .liveNodeCandidates(["candidate"])
            .suppressStandaloneNodeDrawing(for: ["external-editor", "external-editor-batch"])
            .directNodeDrawing { node in
                preparedIDs.insert(node.id)
                guard node.id != "fallback" else { return nil }
                return { context in
                    directDraws.append((node.id, context.transform))
                    context.fill(Path(CGRect(origin: .zero, size: node.size)), with: .color(.blue))
                    context.translateBy(x: 1_000, y: 1_000)
                }
            }
            .viewportCulling(preloadMargin: 0, visualBounds: { .bounded($0.frame) })
            .overlay {
                LiveNodeMountedViewSnapshotHost(nodeID: "surface", size: .init(width: 20, height: 20),
                    scale: 1, isSurfaceVisible: false, registry: registry, snapshotProviderReady: {})
                    .environment(\.flowPerformanceScope, 44)
            }
            .frame(width: 320, height: 240)
            .environment(\.displayScale, 1)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            if directDraws.count >= 2 && output.count("flow.snapshot.provider.layout_ready") > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(!output.durations("flow.render.prepare").isEmpty)
        #expect(!output.durations("flow.render.draw_callback").isEmpty)
        #expect(output.count("flow.render.symbol.attempted") > 0)
        #expect(output.count("flow.render.symbol.resolved") > 0)
        #expect(output.count("flow.render.node.direct_drawn") >= 2)
        #expect(preparedIDs == ["back", "front", "fallback"])
        #expect(symbolIDs == ["fallback", "candidate", "snapshot"])
        let firstDraws = Array(directDraws.prefix(2))
        #expect(firstDraws.map(\.id) == ["back", "front"])
        #expect(firstDraws.map(\.transform) == [directBack, directFront].map { node in
            let origin = store.viewport.canvasToScreen(node.position)
            return CGAffineTransform(a: 2, b: 0, c: 0, d: 2, tx: origin.x, ty: origin.y)
        })
        #expect(output.count("flow.snapshot.provider.layout_ready") == 1)
        #expect(output.samples.allSatisfy { $0.scope == 44 })
    }

    @Test func mixedCompositeResolvesOnlyItsMemberSymbolAndKeepsTheBatchPainterSlot() async throws {
        enum SymbolID: Hashable { case member }
        let memberSymbolID = AnyHashable(SymbolID.member)
        _ = NSApplication.shared
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        func node(_ id: String, x: CGFloat, zIndex: Int, parent: String? = nil) -> FlowNode<String> {
            .init(id: id, position: .init(x: x, y: 15), size: .init(width: 40, height: 28),
                  data: id, parentID: parent, zIndex: zIndex)
        }
        let group = node("group", x: 30, zIndex: 1)
        let store = FlowStore(nodes: [
            node("behind", x: 30, zIndex: 0), group,
            node("member", x: 34, zIndex: 0, parent: "group"),
            node("above", x: 30, zIndex: 2),
            node("offscreen", x: 50_000, zIndex: 0),
            node("offscreen-child", x: 50_000, zIndex: 0, parent: "offscreen"),
        ], viewport: .init(offset: .init(x: 9, y: 17), zoom: 1.5))
        store.atomicCompositeRootIDs = ["group", "offscreen"]
        var prepared: Set<String> = [], fallback: Set<String> = []
        var draws: [String] = []
        var resolved = false
        var batchTransform: CGAffineTransform?
        let content = FlowCanvas(store: store) { node, _ in
            fallback.insert(node.id)
            return Color.gray
        }
            .atomicCompositedNodes(contentVersionForMembers: { _, _ in 1 })
            .liveNodeCandidates([])
            .directNodeDrawing { node in
                { context in
                    draws.append(node.id)
                    context.fill(Path(CGRect(origin: .zero, size: node.size)), with: .color(.blue))
                }
            }
            .directCompositeDrawing { nodes, bounds in
                prepared.formUnion(nodes.map(\.id))
                return .init(symbols: [.init(id: memberSymbolID, content: Color.orange.frame(width: 18, height: 12))]) {
                    context in
                    draws.append("group")
                    batchTransform = context.transform
                    context.fill(Path(CGRect(origin: .zero, size: bounds.size)), with: .color(.red))
                    if let symbol = context.resolveSymbol(id: memberSymbolID) {
                        resolved = true
                        context.draw(symbol, at: .init(x: 14, y: 14))
                    }
                }
            }
            .viewportCulling(preloadMargin: 0, visualBounds: { .bounded($0.frame) })
            .frame(width: 240, height: 160)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 240, height: 160),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        for _ in 0..<10 {
            host.layoutSubtreeIfNeeded()
            if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                host.cacheDisplay(in: host.bounds, to: bitmap)
            }
            if resolved { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(resolved)
        #expect(prepared == ["group", "member"])
        #expect(fallback.isEmpty)
        #expect(draws.suffix(3) == ["behind", "group", "above"])
        let inset = FlowHandle.diameter / 2
        let origin = store.viewport.canvasToScreen(.init(x: group.position.x - inset, y: group.position.y - inset))
        #expect(batchTransform == .init(a: 1.5, b: 0, c: 0, d: 1.5, tx: origin.x, ty: origin.y))
        #expect(output.count("flow.render.batch.direct_drawn") > 0)
        #expect(output.count("flow.render.symbol.attempted") == 0)
    }

    @Test func emptyCandidateScopeSkipsAndCanReopenAfterAnActualLiveSurfaceLeaves() async throws {
        let output = PerformanceSamples()
        FlowPerformance.configure { output.append($0) }
        defer { FlowPerformance.configure(sink: nil) }
        _ = NSApplication.shared
        let store = FlowStore(nodes: [
            FlowNode(id: "editable", position: .init(x: 20, y: 20), size: .init(width: 60, height: 40), data: "plain")
        ])
        store.performanceScope = 46
        var directDraws = 0
        var liveAppearances = 0
        @ViewBuilder func nodeContent(_ node: FlowNode<String>, _: NodeRenderContext) -> some View {
            if node.data == "live" {
                LiveNode(node: node, mount: .persistent) {
                    Color.red.onAppear { liveAppearances += 1 }
                }
            } else {
                Color.blue
            }
        }
        func canvas(candidates: Set<String>) -> some View {
            FlowCanvas(store: store, nodeContent: nodeContent)
                .liveNodeCandidates(candidates)
                .liveNodeInteraction { _, _ in false }
                .directNodeDrawing { node in
                    { context in
                        directDraws += 1
                        context.fill(Path(CGRect(origin: .zero, size: node.size)), with: .color(.blue))
                    }
                }
                .viewportCulling(visualBounds: { .bounded($0.frame) })
                .frame(width: 160, height: 120)
        }
        let host = NSHostingView(rootView: canvas(candidates: []))
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 160, height: 120),
            styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        func renderUntil(_ condition: () -> Bool) async throws {
            for _ in 0..<30 {
                host.layoutSubtreeIfNeeded()
                host.displayIfNeeded()
                if let bitmap = host.bitmapImageRepForCachingDisplay(in: host.bounds) {
                    host.cacheDisplay(in: host.bounds, to: bitmap)
                }
                if condition() { return }
                try await Task.sleep(for: .milliseconds(15))
            }
            try #require(condition(), "Expected drawing ownership to settle")
        }
        try await renderUntil { directDraws > 0 && output.count("flow.render.live_overlay.skipped") > 0 }
        let firstDraws = directDraws
        store.updateNode("editable") { $0.data = "live" }
        host.rootView = canvas(candidates: ["editable"])
        try await renderUntil { liveAppearances > 0 && output.count("flow.render.live_nodes") > 0 }
        #expect(directDraws == firstDraws)

        store.updateNode("editable") { $0.data = "plain" }
        store.clearNodeSnapshot(for: "editable")
        host.rootView = canvas(candidates: [])
        let skippedBeforeRemoval = output.count("flow.render.live_overlay.skipped")
        try await renderUntil { directDraws > firstDraws && output.count("flow.render.live_overlay.skipped") > skippedBeforeRemoval }

        let firstAppearance = liveAppearances
        store.updateNode("editable") { $0.data = "live" }
        host.rootView = canvas(candidates: ["editable"])
        try await renderUntil { liveAppearances > firstAppearance }
    }
    #endif
}
