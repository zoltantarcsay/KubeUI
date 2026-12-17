import KubeKit
import SwiftUI

/// Nodes as cards: what runs on each, and how much of its CPU, memory and disk is requested and used.
struct NodeMapView: View {
    @Bindable var model: ClusterModel
    @State private var nodes = NodeMapModel()

    var body: some View {
        let summaries = summaries
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 12) {
                Legend()
                ForEach(summaries) { summary in
                    NodeCard(summary: summary, usage: nodes.usage[summary.name], isSelected: model.selection.contains(summary.id), cluster: model)
                        .onTapGesture { model.selection = [summary.id] }
                        // Lazy cards only poll the kubelets of nodes on screen.
                        .task(id: summary.name) {
                            while !Task.isCancelled {
                                await nodes.refreshUsage(of: summary.name)
                                try? await Task.sleep(for: .seconds(30))
                            }
                        }
                }
            }
            .padding(16)
        }
        .background(.background)
        .overlay { overlay(isEmpty: summaries.isEmpty) }
        .safeAreaInset(edge: .bottom, spacing: 0) { statusBar(summaries) }
        .focusedSceneValue(\.resourceActions, actions)
        .task(id: model.client?.context) { nodes.start(model.client) }
        .onDisappear { nodes.stop() }
    }

    private var activePods: [ScheduledPod] { nodes.pods.values.filter(\.isActive) }

    private var summaries: [NodeSummary] {
        let byNode = Dictionary(grouping: activePods) { $0.nodeName ?? "" }
        let query = model.search.trimmingCharacters(in: .whitespaces).lowercased()
        return model.objects.values.filter { $0.kind == "Node" }
            .map { NodeSummary(node: $0, pods: byNode[$0.name] ?? []) }
            .filter { s in
                query.isEmpty || s.name.lowercased().contains(query) || s.workloads.contains { $0.name.lowercased().contains(query) }
            }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var actions: ResourceActions? {
        guard let context = model.context, model.selection.count == 1, let node = model.selectedObjects.first else { return nil }
        func open(_ mode: TextTarget.Mode) -> () -> Void {
            { model.openPanel(.text(TextTarget(context: context, kindID: "nodes", name: node.name, namespace: nil, mode: mode))) }
        }
        return ResourceActions(showYAML: open(.yaml), describe: open(.describe))
    }

    @ViewBuilder
    private func overlay(isEmpty: Bool) -> some View {
        if let error = model.error {
            ContentUnavailableView {
                Label("Can't load Nodes", systemImage: "exclamationmark.triangle")
            } description: {
                Text(error).textSelection(.enabled)
            } actions: {
                Button("Try Again") { model.reload() }
            }
        } else if model.isLoading {
            ProgressView()
        } else if isEmpty {
            ContentUnavailableView(model.search.isEmpty ? "No Nodes" : "No Matches", systemImage: "server.rack")
        }
    }

    private func statusBar(_ summaries: [NodeSummary]) -> some View {
        let unscheduled = activePods.filter { $0.nodeName == nil }.count
        return HStack(spacing: 6) {
            Circle()
                .fill(model.isLive ? Color.green : Color.secondary)
                .frame(width: 7, height: 7)
                .help(model.isLive ? "Watching for changes" : "Not connected")
            Text("\(summaries.count) nodes, \(summaries.reduce(0) { $0 + $1.podCount }) pods")
            if unscheduled > 0 {
                Label("\(unscheduled) waiting for a node", systemImage: "hourglass").foregroundStyle(.orange)
            }
            Spacer()
            if let error = nodes.podsError {
                Label("Can't list pods", systemImage: "exclamationmark.triangle").help(error)
            } else if let error = nodes.usageError {
                Label("Usage unavailable", systemImage: "exclamationmark.triangle").help(error)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
        .background(.background)
        .overlay(alignment: .top) { Divider() }
    }
}

extension Placement {
    var title: String {
        switch self {
        case .daemonSet: "DaemonSets"
        case .pinned: "Pinned"
        case .flexible: "Flexible"
        }
    }

    var explanation: String {
        switch self {
        case .daemonSet: "Run on every node, so they take a fixed share of each one."
        case .pinned: "Placed by a node selector, required affinity or a taint they tolerate."
        case .flexible: "No placement constraints: the scheduler could run them on another node."
        }
    }

    /// Colour-blind-safe in this stacking order, in light and dark.
    var color: Color {
        switch self {
        case .daemonSet: Color(light: 0x00B894, dark: 0x00A888)
        case .pinned: Color(light: 0xF47230, dark: 0xE76624)
        case .flexible: Color(light: 0x257DE0, dark: 0x338CED)
        }
    }
}

private extension Color {
    init(light: Int, dark: Int) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(
                srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: 1
            )
        })
    }
}

/// A placement's colour; DaemonSets are also hatched so they read as overhead without relying on hue.
private struct PlacementFill: View {
    let placement: Placement

    var body: some View {
        Rectangle().fill(placement.color).overlay {
            if placement == .daemonSet {
                Canvas { context, size in
                    var path = Path()
                    for x in stride(from: -size.height, to: size.width, by: 4) {
                        path.move(to: CGPoint(x: x, y: size.height))
                        path.addLine(to: CGPoint(x: x + size.height, y: 0))
                    }
                    context.stroke(path, with: .color(.white.opacity(0.55)), lineWidth: 1)
                }
            }
        }
    }
}

private struct Legend: View {
    var body: some View {
        FlowLayout(spacing: 14) {
            ForEach(Placement.allCases, id: \.self) { placement in
                HStack(spacing: 5) {
                    PlacementFill(placement: placement).frame(width: 14, height: 8).clipShape(Capsule())
                    Text(placement.title)
                }
                .help(placement.explanation)
            }
            HStack(spacing: 5) {
                Capsule().fill(.secondary).frame(width: 14, height: 3)
                Text("In use")
            }
            .help("Measured by the node's kubelet; the coloured bars are what pods requested.")
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

private struct NodeCard: View {
    let summary: NodeSummary
    let usage: NodeUsage?
    let isSelected: Bool
    let cluster: ClusterModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                meter("CPU", \.cpu, format: Quantity.formatCPU)
                meter("Memory", \.memory, format: Quantity.formatBytes)
                meter("Disk", \.storage, format: Quantity.formatBytes)
            }
            ForEach(Placement.allCases, id: \.self) { placement in
                let workloads = summary.workloads.filter { $0.placement == placement }
                if !workloads.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            PlacementFill(placement: placement).frame(width: 14, height: 8).clipShape(Capsule())
                            Text(placement.title).fontWeight(.medium)
                            Text("\(workloads.reduce(0) { $0 + $1.pods.count }) pods").foregroundStyle(.secondary)
                        }
                        .font(.callout)
                        .help(placement.explanation)
                        FlowLayout(spacing: 5) {
                            ForEach(workloads) { WorkloadChip(workload: $0, usage: usage, cluster: cluster) }
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(.quaternary.opacity(0.4)))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(isSelected ? Color.accentColor : .clear, lineWidth: 2))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .contextMenu {
            Button("Show YAML") { open(.yaml) }
            Button("Describe") { open(.describe) }
            Button("Copy Name") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(summary.name, forType: .string)
            }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack").foregroundStyle(.secondary)
                Text(summary.name).font(.headline).lineLimit(1).truncationMode(.middle)
                if !summary.isReady {
                    Label("Not Ready", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                }
                if summary.isUnschedulable {
                    Label("Cordoned", systemImage: "nosign").foregroundStyle(.orange)
                        .help("Marked unschedulable: no new pods are placed here")
                }
                ForEach(summary.roles, id: \.self) { Tag(text: $0) }
                Text([summary.instanceType, summary.zone].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(.secondary)
                Spacer()
                Text("\(summary.podCount) of \(summary.maxPods) pods").foregroundStyle(.secondary).monospacedDigit()
            }
            if !summary.taints.isEmpty {
                FlowLayout(spacing: 5) {
                    ForEach(summary.taints, id: \.self) { taint in
                        Tag(text: taint.description, symbol: "hand.raised")
                            .help("Taint: only pods that tolerate it are scheduled here")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func meter(_ title: String, _ value: KeyPath<Resources, Double>, format: @escaping (Double) -> String) -> some View {
        let total = summary.allocatable[keyPath: value]
        let parts = Placement.allCases.map { (placement: $0, amount: summary.requested($0)[keyPath: value]) }
        let requested = summary.requested[keyPath: value]
        let used = usage?.node[keyPath: value]
        GridRow {
            Text(title).foregroundStyle(.secondary)
            if total > 0 {
                CapacityBar(parts: parts, used: used, total: total)
                    .help(
                        (parts.map { "\($0.placement.title): \(format($0.amount))" }
                            + ["Free to request: \(format(max(0, total - requested)))"]
                            + (used.map { ["In use: \(format($0))"] } ?? [])).joined(separator: "\n")
                    )
                VStack(alignment: .trailing, spacing: 1) {
                    Text("\(percent(requested, total)) requested · \(format(requested)) of \(format(total))")
                    Text(used.map { "\(percent($0, total)) in use · \(format($0))" } ?? "usage unknown").foregroundStyle(.secondary)
                }
                .font(.callout)
                .monospacedDigit()
                .gridColumnAlignment(.trailing)
            } else {
                Text("Not reported").foregroundStyle(.tertiary).gridCellColumns(2)
            }
        }
    }

    private func percent(_ value: Double, _ total: Double) -> String {
        "\(Int((value / total * 100).rounded()))%"
    }

    private func open(_ mode: TextTarget.Mode) {
        guard let context = cluster.context else { return }
        cluster.openPanel(.text(TextTarget(context: context, kindID: "nodes", name: summary.name, namespace: nil, mode: mode)))
    }
}

private struct Tag: View {
    let text: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 3) {
            if let symbol { Image(systemName: symbol) }
            Text(text)
        }
        .font(.caption.weight(.medium))
        .padding(.horizontal, 6)
        .padding(.vertical, 1)
        .background(Capsule().fill(.quaternary))
    }
}

/// Requests stacked by placement against what the node can allocate, with measured use on a thin bar below.
private struct CapacityBar: View {
    let parts: [(placement: Placement, amount: Double)]
    let used: Double?
    let total: Double

    var body: some View {
        // Requests can exceed allocatable after a node shrinks; widen the scale rather than overflow.
        let scale = max(total, parts.reduce(0) { $0 + $1.amount }, used ?? 0)
        VStack(spacing: 3) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(parts.filter { $0.amount > 0 }, id: \.placement) { part in
                        PlacementFill(placement: part.placement)
                            .frame(width: max(2, geo.size.width * part.amount / scale - 2))
                    }
                    Spacer(minLength: 0)
                }
            }
            .frame(height: 8)
            .background(Color.primary.opacity(0.08))
            .clipShape(Capsule())
            GeometryReader { geo in
                Capsule().fill(.secondary).frame(width: geo.size.width * (used ?? 0) / scale)
            }
            .frame(height: 3)
            .background(Capsule().fill(Color.primary.opacity(0.05)))
        }
        .frame(minWidth: 120)
    }
}

private struct WorkloadChip: View {
    let workload: NodeSummary.Workload
    let usage: NodeUsage?
    let cluster: ClusterModel
    @State private var showsDetails = false

    var body: some View {
        let color = workload.placement.color
        Button {
            showsDetails = true
        } label: {
            HStack(spacing: 4) {
                if !workload.isHealthy {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                }
                if workload.placement == .pinned {
                    Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary)
                }
                Text(workload.name).lineLimit(1).truncationMode(.middle)
                if workload.pods.count > 1 {
                    Text("×\(workload.pods.count)").foregroundStyle(.secondary)
                }
            }
            .font(.callout)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
            .overlay(
                Capsule().strokeBorder(color.opacity(0.6), style: StrokeStyle(lineWidth: 1, dash: workload.placement == .daemonSet ? [3, 2] : []))
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .help(help)
        .popover(isPresented: $showsDetails, arrowEdge: .bottom) {
            WorkloadDetails(workload: workload, usage: usage, cluster: cluster)
        }
    }

    private var help: String {
        let requests = workload.requests
        return (["\(workload.kind) \(workload.namespace)/\(workload.name)",
                 "Requests \(Quantity.formatCPU(requests.cpu)) CPU, \(Quantity.formatBytes(requests.memory)) memory"]
            + workload.reasons).joined(separator: "\n")
    }
}

private struct WorkloadDetails: View {
    let workload: NodeSummary.Workload
    let usage: NodeUsage?
    let cluster: ClusterModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(workload.name).font(.headline)
                Text("\(workload.kind) in \(workload.namespace)").foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    PlacementFill(placement: workload.placement).frame(width: 14, height: 8).clipShape(Capsule())
                    Text(workload.placement.title).fontWeight(.medium)
                }
                if workload.reasons.isEmpty {
                    Text(workload.placement.explanation).foregroundStyle(.secondary)
                } else {
                    ForEach(workload.reasons, id: \.self) { Text($0).foregroundStyle(.secondary) }
                }
            }
            .font(.callout)
            .fixedSize(horizontal: false, vertical: true)
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 5) {
                GridRow {
                    Text("Pod")
                    Text("Status")
                    Text("CPU").gridColumnAlignment(.trailing)
                    Text("Memory").gridColumnAlignment(.trailing)
                    Text("")
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                ForEach(workload.pods) { pod in
                    let used = usage?.pods["\(pod.namespace)/\(pod.name)"]
                    GridRow {
                        Text(pod.name).textSelection(.enabled)
                        Text(pod.status).foregroundStyle(pod.isHealthy ? Color.primary : .orange)
                        Text(amount(used?.cpu, pod.requests.cpu, Quantity.formatCPU))
                        Text(amount(used?.memory, pod.requests.memory, Quantity.formatBytes))
                        HStack(spacing: 2) {
                            Button { showLogs(pod) } label: { Image(systemName: "text.alignleft") }.help("Show Logs")
                            Button { showYAML(pod) } label: { Image(systemName: "curlybraces") }.help("Show YAML")
                        }
                        .buttonStyle(.borderless)
                    }
                    .font(.callout)
                    .monospacedDigit()
                }
            }
            Text("Used of requested").font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 380, alignment: .leading)
    }

    private func amount(_ used: Double?, _ requested: Double, _ format: (Double) -> String) -> String {
        "\(used.map(format) ?? "—") of \(requested > 0 ? format(requested) : "none")"
    }

    private func showLogs(_ pod: ScheduledPod) {
        guard let context = cluster.context else { return }
        cluster.openPanel(.logs(PodRef(context: context, namespace: pod.namespace, pod: pod.name, containers: pod.containerNames)))
    }

    private func showYAML(_ pod: ScheduledPod) {
        guard let context = cluster.context else { return }
        cluster.openPanel(.text(TextTarget(context: context, kindID: "pods", name: pod.name, namespace: pod.namespace, mode: .yaml)))
    }
}
