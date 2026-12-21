import CmuxSurfaceCatalogModel
import Foundation

/// The bounded status contract published by the pane-bound launcher's hooks.
struct RemoteTmuxAgentStatus: Decodable, Equatable, Sendable {
    enum Agent: String, Decodable, Sendable { case claude, codex, pi }
    enum State: String, Decodable, Sendable { case working, blocked, idle }

    let agent: Agent
    let state: State

    // Only the control subscription can supply this hint. JSON from the status
    // option is never sufficient to opt a pane into inbox delivery.
    private enum CodingKeys: CodingKey { case agent, state }
    struct PiEvent: Equatable, Sendable {
        let owner: String
        let revision: UInt64
    }
    private(set) var piEvent: PiEvent? = nil

    static let subscriptionFormat = "#{@cmux_agent}|#{@cmux_agent_owner}|#{@cmux_pi_event}"

    static func parse(_ raw: String) -> Self? {
        guard raw.utf8.count <= 1024 else { return nil }
        let parts = raw.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
        guard var status = try? JSONDecoder().decode(Self.self, from: Data(parts[0].utf8)) else { return nil }
        if status.agent == .pi, parts.count == 3 {
            let event = parts[2].split(separator: ":", maxSplits: 1)
            if event.count == 2, event[0] == parts[1], event[0].utf8.count == 32,
               event[0].utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
               let revision = UInt64(event[1]), revision > 0 {
                status.piEvent = PiEvent(owner: String(event[0]), revision: revision)
            }
        }
        return status
    }

    var sidebarStatus: RemoteAgentSidebarStatus {
        let activity: RemoteAgentSidebarStatus.Activity
        switch state {
        case .working: activity = .running
        case .blocked: activity = .needsInput
        case .idle: activity = .idle
        }
        return RemoteAgentSidebarStatus(
            statusKey: RemoteAgentSidebarStatus.statusKeyPrefix + (agent == .claude ? "claude_code" : agent.rawValue),
            activity: activity
        )
    }
}
