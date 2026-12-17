import Foundation

/// Kubernetes quantities ("250m", "128Mi") as plain numbers: cores or bytes.
public enum Quantity {
    public static func parse(_ text: String?) -> Double? {
        guard let text, !text.isEmpty else { return nil }
        if let n = Double(text) { return n }
        let binary: [String: Double] = ["Ki": 0x1p10, "Mi": 0x1p20, "Gi": 0x1p30, "Ti": 0x1p40, "Pi": 0x1p50, "Ei": 0x1p60]
        let decimal: [Character: Double] = ["n": 1e-9, "u": 1e-6, "m": 1e-3, "k": 1e3, "M": 1e6, "G": 1e9, "T": 1e12, "P": 1e15, "E": 1e18]
        if let scale = binary[String(text.suffix(2))], let n = Double(text.dropLast(2)) { return n * scale }
        if let scale = text.last.flatMap({ decimal[$0] }), let n = Double(text.dropLast()) { return n * scale }
        return nil
    }

    /// "250m" below one core, "1.5" above.
    public static func formatCPU(_ cores: Double) -> String {
        cores < 1 ? "\(Int((cores * 1000).rounded()))m" : trimmed(cores, digits: 2)
    }

    /// Binary units as kubectl writes them: "256 Mi", "1.5 Gi".
    public static func formatBytes(_ bytes: Double) -> String {
        var value = bytes, unit = 0
        let units = ["B", "Ki", "Mi", "Gi", "Ti", "Pi"]
        while value >= 1024, unit < units.count - 1 {
            value /= 1024
            unit += 1
        }
        return "\(trimmed(value, digits: value < 10 ? 1 : 0)) \(units[unit])"
    }

    private static func trimmed(_ value: Double, digits: Int) -> String {
        let text = String(format: "%.\(digits)f", value)
        guard text.contains(".") else { return text }
        return String(text.reversed().drop { $0 == "0" }.drop { $0 == "." }.reversed())
    }
}

/// The compute a pod asks for or a node offers: CPU in cores, memory and ephemeral storage in bytes.
public struct Resources: Sendable, Hashable {
    public var cpu = 0.0, memory = 0.0, storage = 0.0

    public static let zero = Resources()

    public init(cpu: Double = 0, memory: Double = 0, storage: Double = 0) {
        self.cpu = cpu
        self.memory = memory
        self.storage = storage
    }

    /// From a resource list such as a container's `resources.requests` or a node's `status.allocatable`.
    public init(_ list: JSONValue) {
        cpu = Quantity.parse(list["cpu"].string) ?? 0
        memory = Quantity.parse(list["memory"].string) ?? 0
        storage = Quantity.parse(list["ephemeral-storage"].string) ?? 0
    }

    public static func + (a: Resources, b: Resources) -> Resources {
        Resources(cpu: a.cpu + b.cpu, memory: a.memory + b.memory, storage: a.storage + b.storage)
    }

    func max(_ other: Resources) -> Resources {
        Resources(cpu: Swift.max(cpu, other.cpu), memory: Swift.max(memory, other.memory), storage: Swift.max(storage, other.storage))
    }
}

public struct Taint: Sendable, Hashable, CustomStringConvertible {
    public let key: String
    public let value: String?
    public let effect: String

    init(_ json: JSONValue) {
        key = json["key"].string ?? ""
        value = json["value"].string
        effect = json["effect"].string ?? ""
    }

    public var description: String { "\(key)\(value.map { "=\($0)" } ?? ""):\(effect)" }

    /// Taints Kubernetes sets for node conditions say nothing about where a pod was meant to run.
    var dedicatesNode: Bool { effect != "PreferNoSchedule" && !key.hasPrefix("node.kubernetes.io/") }
}

struct Toleration: Sendable, Hashable {
    let key: String?
    let exists: Bool
    let value: String?
    let effect: String?

    init(_ json: JSONValue) {
        key = json["key"].string
        exists = json["operator"].string == "Exists"
        value = json["value"].string
        effect = json["effect"].string
    }

    func tolerates(_ taint: Taint) -> Bool {
        if let effect, !effect.isEmpty, effect != taint.effect { return false }
        guard let key, !key.isEmpty else { return exists }
        return key == taint.key && (exists || (value ?? "") == (taint.value ?? ""))
    }
}

/// How freely the scheduler could have put a pod elsewhere.
public enum Placement: Sendable, Hashable, CaseIterable {
    /// Runs on every (matching) node by definition.
    case daemonSet
    /// Constrained to this node or a set of nodes by a selector, affinity or tolerated taint.
    case pinned
    case flexible
}

/// The parts of a pod that matter for node capacity; the full object is dropped to keep big clusters light.
public struct ScheduledPod: Sendable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let namespace: String
    public let nodeName: String?
    /// kubectl's STATUS column.
    public let status: String
    public let isHealthy: Bool
    /// False once Succeeded or Failed: the pod no longer holds its requests.
    public let isActive: Bool
    /// The controller a user would recognise: the Deployment rather than its ReplicaSet.
    public let workloadKind: String
    public let workload: String
    public let requests: Resources
    public let containerNames: [String]
    let isDaemonSet: Bool
    let constraints: [String]
    let tolerations: [Toleration]

    public init(_ object: KubeObject) {
        let raw = object.raw
        id = object.id
        name = object.name
        namespace = object.namespace ?? ""
        nodeName = raw["spec.nodeName"].string
        status = PodStatus.reason(raw)
        let (ready, total) = PodStatus.readiness(raw)
        let phase = raw["status.phase"].string
        isActive = phase != "Succeeded" && phase != "Failed"
        isHealthy = status == "Completed" || (status == "Running" && ready == total)
        requests = Self.requests(raw)
        containerNames = object.containerNames
        tolerations = raw["spec.tolerations"].array.map(Toleration.init)

        let owners = raw["metadata.ownerReferences"].array
        let owner = owners.first { $0["controller"].bool == true } ?? owners.first
        let ownerKind = owner?["kind"].string, ownerName = owner?["name"].string ?? object.name
        isDaemonSet = ownerKind == "DaemonSet"
        var constraints: [String] = []
        switch ownerKind {
        case "ReplicaSet":
            let suffix = "-" + (object.labels["pod-template-hash"] ?? "")
            let owned = suffix.count > 1 && ownerName.hasSuffix(suffix)
            workloadKind = owned ? "Deployment" : "ReplicaSet"
            workload = owned ? String(ownerName.dropLast(suffix.count)) : ownerName
        case "Node":
            workloadKind = "Static Pod"
            // The kubelet appends its node's name to static pods.
            let suffix = "-" + ownerName
            workload = object.name.hasSuffix(suffix) ? String(object.name.dropLast(suffix.count)) : object.name
            constraints.append("Static pod defined on this node")
        case let kind?:
            workloadKind = kind
            workload = ownerName
        case nil:
            workloadKind = "Pod"
            workload = object.name
        }
        constraints += raw["spec.nodeSelector"].object.sorted { $0.key < $1.key }
            .map { "Node selector: \($0.key)=\($0.value.string ?? "")" }
        let terms = raw["spec.affinity.nodeAffinity.requiredDuringSchedulingIgnoredDuringExecution.nodeSelectorTerms"].array
        if !terms.isEmpty {
            constraints.append("Node affinity: " + terms.map { term in
                (term["matchExpressions"].array + term["matchFields"].array).map { e in
                    let values = e["values"].array.compactMap(\.string).joined(separator: ", ")
                    return "\(e["key"].string ?? "") \(e["operator"].string ?? "")\(values.isEmpty ? "" : " \(values)")"
                }.joined(separator: " and ")
            }.joined(separator: "; or "))
        }
        if !raw["spec.affinity.podAffinity.requiredDuringSchedulingIgnoredDuringExecution"].array.isEmpty {
            constraints.append("Pod affinity: must run alongside matching pods")
        }
        self.constraints = constraints
    }

    /// What the scheduler reserves, as `kubectl describe node` counts it: init containers run one at a time.
    static func requests(_ pod: JSONValue) -> Resources {
        let inits = pod["spec.initContainers"].array
        let sidecars = inits.filter { $0["restartPolicy"].string == "Always" }
        let running = (pod["spec.containers"].array + sidecars).reduce(Resources.zero) { $0 + Resources($1["resources.requests"]) }
        let peakInit = inits.filter { $0["restartPolicy"].string != "Always" }
            .reduce(Resources.zero) { $0.max(Resources($1["resources.requests"])) }
        return running.max(peakInit) + Resources(pod["spec.overhead"])
    }

    /// Classifies the pod on a node with these taints, with the reasons it counts as pinned.
    public func placement(taints: [Taint]) -> (placement: Placement, reasons: [String]) {
        if isDaemonSet { return (.daemonSet, []) }
        let tolerated = taints.filter { taint in taint.dedicatesNode && tolerations.contains { $0.tolerates(taint) } }
        let reasons = constraints + tolerated.map { "Tolerates taint \($0)" }
        return (reasons.isEmpty ? .flexible : .pinned, reasons)
    }
}

/// Measured use of one node, from the kubelet's stats summary.
public struct NodeUsage: Sendable, Hashable {
    public var node: Resources
    /// Keyed by `namespace/name`.
    public var pods: [String: Resources] = [:]

    public init(node: Resources) { self.node = node }

    /// From `/api/v1/nodes/<name>/proxy/stats/summary`.
    public init(summary: JSONValue) {
        node = Self.usage(summary["node"], storage: "fs")
        for pod in summary["pods"].array {
            guard let name = pod["podRef.name"].string, let namespace = pod["podRef.namespace"].string else { continue }
            pods["\(namespace)/\(name)"] = Self.usage(pod, storage: "ephemeral-storage")
        }
    }

    private static func usage(_ stats: JSONValue, storage: String) -> Resources {
        Resources(
            cpu: (stats["cpu.usageNanoCores"].double ?? 0) / 1e9,
            memory: stats["memory.workingSetBytes"].double ?? 0,
            storage: stats[storage]["usedBytes"].double ?? 0
        )
    }
}

/// One node with the pods on it, grouped into workloads.
public struct NodeSummary: Sendable, Identifiable {
    public struct Workload: Sendable, Identifiable {
        public let id: String
        public let kind: String
        public let name: String
        public let namespace: String
        public let placement: Placement
        public let reasons: [String]
        public let pods: [ScheduledPod]

        public var requests: Resources { pods.reduce(.zero) { $0 + $1.requests } }
        public var isHealthy: Bool { pods.allSatisfy(\.isHealthy) }
    }

    public let node: KubeObject
    public var id: String { node.id }
    public var name: String { node.name }
    public let isReady: Bool
    public let isUnschedulable: Bool
    public let roles: [String]
    public let taints: [Taint]
    public let instanceType: String?
    public let zone: String?
    /// What the scheduler can hand out: capacity minus system reservations.
    public let allocatable: Resources
    public let maxPods: Int
    public let podCount: Int
    public let workloads: [Workload]

    /// `pods` are the active pods bound to this node.
    public init(node: KubeObject, pods: [ScheduledPod]) {
        self.node = node
        let raw = node.raw
        isReady = raw["status.conditions"].array.first { $0["type"].string == "Ready" }?["status"].string == "True"
        isUnschedulable = raw["spec.unschedulable"].bool == true
        let rolePrefix = "node-role.kubernetes.io/"
        roles = node.labels.keys.filter { $0.hasPrefix(rolePrefix) }.map { String($0.dropFirst(rolePrefix.count)) }.sorted()
        let taints = raw["spec.taints"].array.map(Taint.init)
        self.taints = taints
        instanceType = node.labels["node.kubernetes.io/instance-type"]
        zone = node.labels["topology.kubernetes.io/zone"]
        allocatable = Resources(raw["status.allocatable"])
        maxPods = raw["status.allocatable.pods"].int ?? 0
        podCount = pods.count

        var groups: [String: [ScheduledPod]] = [:]
        for pod in pods { groups["\(pod.namespace)/\(pod.workloadKind)/\(pod.workload)", default: []].append(pod) }
        workloads = groups.map { key, pods in
            // Pods of one workload share a spec, so the first one's classification stands for all.
            let (placement, reasons) = pods[0].placement(taints: taints)
            return Workload(
                id: key, kind: pods[0].workloadKind, name: pods[0].workload, namespace: pods[0].namespace,
                placement: placement, reasons: reasons, pods: pods.sorted { $0.name < $1.name }
            )
        }.sorted { ($0.name, $0.namespace) < ($1.name, $1.namespace) }
    }

    public func requested(_ placement: Placement) -> Resources {
        workloads.filter { $0.placement == placement }.reduce(.zero) { $0 + $1.requests }
    }

    public var requested: Resources { workloads.reduce(.zero) { $0 + $1.requests } }
}
