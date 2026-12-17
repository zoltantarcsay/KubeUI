import KubeKit
import SwiftUI

/// Every pod in the cluster plus measured node usage, feeding the Nodes capacity view.
@Observable
final class NodeMapModel {
    private(set) var pods: [String: ScheduledPod] = [:]
    private(set) var usage: [String: NodeUsage] = [:]
    private(set) var podsError: String?
    private(set) var usageError: String?
    private var client: KubeClient?
    private var watchTask: Task<Void, Never>?

    func start(_ client: KubeClient?) {
        stop()
        pods = [:]
        usage = [:]
        podsError = nil
        usageError = nil
        self.client = client
        guard let client else { return }
        watchTask = Task { [weak self] in
            do {
                for try await update in client.watch(.pods, namespace: nil) {
                    // Parsing thousands of pods would stall the main thread.
                    let parsed = await Task.detached { Self.parse(update) }.value
                    guard let self, !Task.isCancelled else { return }
                    self.apply(parsed)
                }
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self?.podsError = error.localizedDescription
            }
        }
    }

    func stop() {
        watchTask?.cancel()
        client = nil
    }

    func refreshUsage(of node: String) async {
        guard let client else { return }
        do {
            let result = try await client.nodeUsage(node)
            guard self.client?.context == client.context else { return }
            usage[node] = result
            usageError = nil
        } catch {
            guard self.client?.context == client.context, !Task.isCancelled else { return }
            usageError = error.localizedDescription
        }
    }

    private enum Parsed: Sendable {
        case snapshot([String: ScheduledPod])
        case changed(ScheduledPod)
        case deleted(String)
    }

    private nonisolated static func parse(_ update: KubeClient.WatchUpdate) -> Parsed {
        switch update {
        case .snapshot(let list): .snapshot(Dictionary(list.map { ($0.id, ScheduledPod($0)) }, uniquingKeysWith: { $1 }))
        case .event(let event): event.kind == .deleted ? .deleted(event.object.id) : .changed(ScheduledPod(event.object))
        }
    }

    private func apply(_ parsed: Parsed) {
        switch parsed {
        case .snapshot(let all): pods = all
        case .deleted(let id): pods[id] = nil
        // The watch replays the full list on (re)connect; skip unchanged pods to avoid redraws.
        case .changed(let pod): if pods[pod.id] != pod { pods[pod.id] = pod }
        }
    }
}
