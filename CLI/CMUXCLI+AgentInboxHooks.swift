import CmuxAgentJournal
import Foundation

/// Agent inbox delivery through Claude, Codex, Kiro, and Pi hook protocols.
extension CMUXCLI {
    // MARK: - Hooks

    /// Handles `hooks <claude|codex|kiro|pi> inbox-*`. Returns false for any other
    /// hook subcommand. Every path fails open: a missing surface, a disabled
    /// integration or a socket error prints the agent's no-op answer. Kiro's
    /// no-op answer is empty output, because Kiro adds a prompt-submit hook's
    /// stdout to the model context.
    func runAgentInboxHookIfMatched(
        agent: String,
        commandArgs: [String],
        client: SocketClient
    ) throws -> Bool {
        guard let subcommand = commandArgs.first?.lowercased(),
              subcommand.hasPrefix("inbox-") else { return false }
        let env = ProcessInfo.processInfo.environment
        let input = Self.agentInboxHookInput()
        let disabledKey = "CMUX_\(agent.uppercased())_HOOKS_DISABLED"
        let kiroPID = agent == "kiro" ? kiroCLIAncestorPID() : nil
        // Headless `claude -p`, `codex exec` and `kiro-cli chat --no-interactive`
        // runs share the pane's surface id with the interactive session there;
        // they must not claim its messages.
        let headlessKey: String? = switch agent {
        case "claude": "CMUX_CLAUDE_HEADLESS"
        case "codex": "CMUX_CODEX_HEADLESS"
        default: nil
        }
        let headless = headlessKey.map { env[$0] == "1" } ?? (agent == "kiro" && kiroHookIsHeadlessOrNested())
        guard let surfaceId = env["CMUX_SURFACE_ID"], !surfaceId.isEmpty, env[disabledKey] != "1", !headless else {
            if subcommand != "inbox-wait", agent != "kiro" { print("{}") }
            return true
        }
        if agent == "kiro" {
            guard let kiroPID,
                  kiroHookMatchesActiveSurface(surfaceId: surfaceId, pid: kiroPID, client: client) else {
                return true
            }
        }
        switch (agent, subcommand) {
        case ("kiro", "inbox-drain"):
            // Kiro adds this stdout to the context of the prompt just sent.
            let text = Self.agentInboxClaim(
                surfaceId: surfaceId,
                via: "kiro.prompt-submit",
                markDeliveredRead: false,
                agentPID: kiroPID,
                client: client
            )
            if !text.isEmpty { print(text) }
        case ("kiro", "inbox-stop"):
            // Kiro Stop: `decision: block` starts another turn with the reason.
            let text = Self.agentInboxClaim(
                surfaceId: surfaceId,
                via: "kiro.stop",
                markDeliveredRead: true,
                agentPID: kiroPID,
                client: client
            )
            if !text.isEmpty { print(Self.agentInboxStopOutput(text: text)) }
        case ("kiro", _):
            break
        case ("pi", "inbox-wait"):
            let parent = getppid()
            guard !client.isRelayBacked, parent > 1,
                  let key = input["poller_key"] as? String, UUID(uuidString: key) != nil,
                  let surface = UUID(uuidString: surfaceId),
                  case .resolved(let target) = liveAgentPidDeliveryTarget(pid: Int(parent), client: client),
                  UUID(uuidString: target.surfaceId) == surface else { return true }
            // One wait per delivery. Only the first one registers; a stale
            // extension must not take ownership back after being superseded.
            waitForAgentInbox(
                surfaceId: surface.uuidString, pollerKey: key, register: input["register"] as? Bool == true,
                markDeliveredRead: false, via: "pi.wake", client: client,
                isAlive: { getppid() == parent }
            ) { claim in
                guard getppid() == parent,
                      let output = Self.piInboxLease(claim, surfaceId: surface.uuidString) else { return }
                print(output)
                fflush(stdout)
            }
        case ("claude", "inbox-wait"):
            runClaudeInboxWait(surfaceId: surfaceId, input: input, client: client, env: env)
        case (_, "inbox-drain"):
            // UserPromptSubmit: attach pending messages to the prompt the
            // human just sent.
            let text = Self.agentInboxClaim(
                surfaceId: surfaceId,
                via: "\(agent).prompt-submit",
                markDeliveredRead: false,
                agentPID: nil,
                client: client
            )
            print(Self.agentInboxPromptSubmitOutput(text: text))
        case ("codex", "inbox-stop"):
            // Codex Stop: continue the turn with pending messages instead of
            // going idle. Codex can't be woken once idle.
            let text = Self.agentInboxClaim(
                surfaceId: surfaceId,
                via: "codex.stop",
                markDeliveredRead: true,
                agentPID: nil,
                client: client
            )
            print(Self.agentInboxStopOutput(text: text))
        default:
            print("{}")
        }
        fflush(stdout)
        return true
    }

    /// Render each message independently using the shared prompt format so
    /// Pi can deduplicate part of a redelivered lease. Reject a mixed target
    /// rather than returning a partial batch that the agent might acknowledge.
    private static func piInboxLease(_ claim: [String: Any], surfaceId: String) -> String? {
        guard let lease = claim["lease_id"] as? String,
              let rows = claim["messages"] as? [[String: Any]], !rows.isEmpty else { return nil }
        var messages: [[String: String]] = []
        for row in rows {
            guard let id = row["id"] as? String, let thread = row["thread_id"] as? String,
                  let sender = row["sender_name"] as? String, let body = row["body"] as? String,
                  row["recipient_surface_id"] as? String == surfaceId else { return nil }
            let message = AgentMessage(
                id: id, threadId: thread, senderName: sender,
                senderSurfaceId: row["sender_surface_id"] as? String,
                senderWorkspaceId: row["sender_workspace_id"] as? String,
                recipientSurfaceId: surfaceId,
                recipientWorkspaceId: row["recipient_workspace_id"] as? String,
                body: body, createdAt: Date(timeIntervalSince1970: row["created_at"] as? Double ?? 0),
                inReplyTo: row["in_reply_to"] as? String
            )
            messages.append(["id": id, "text": [message].agentPromptText])
        }
        return agentInboxJSON(["surface_id": surfaceId, "lease_id": lease, "messages": messages])
    }

    /// Confirms that a live Kiro process still resolves to the hook's surface.
    /// The surface id is inherited by child processes, so it is not sufficient
    /// on its own to identify the active Kiro session.
    private func kiroHookMatchesActiveSurface(
        surfaceId: String,
        pid: Int,
        client: SocketClient
    ) -> Bool {
        guard let result = try? client.sendV2(
            method: "agent.resolve_delivery_target",
            params: ["pid": pid, "pid_resolution": "corroborated"],
            responseTimeout: 1
        ),
        let resolvedSurface = result["surface_id"] as? String,
        let resolvedUUID = UUID(uuidString: resolvedSurface),
        let surfaceUUID = UUID(uuidString: surfaceId),
        resolvedUUID == surfaceUUID else {
            return false
        }
        return true
    }

    private static func agentInboxClaim(
        surfaceId: String,
        via: String,
        markDeliveredRead: Bool,
        agentPID: Int?,
        client: SocketClient
    ) -> String {
        var params: [String: Any] = [
            "surface_id": surfaceId,
            "via": via,
            "mark_delivered_read": markDeliveredRead,
        ]
        if let agentPID {
            params["agent_pid"] = agentPID
        }
        guard let payload = try? client.sendV2(
            method: "agent.message.claim",
            params: params,
            responseTimeout: 3
        ) else { return "" }
        return payload["text"] as? String ?? ""
    }

    static func agentInboxPromptSubmitOutput(text: String) -> String {
        guard !text.isEmpty else { return "{}" }
        return agentInboxJSON([
            "hookSpecificOutput": [
                "hookEventName": "UserPromptSubmit",
                "additionalContext": text,
            ],
        ])
    }

    static func agentInboxStopOutput(text: String) -> String {
        guard !text.isEmpty else { return "{}" }
        return agentInboxJSON(["decision": "block", "reason": text])
    }

    private static func agentInboxJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: data, encoding: .utf8) else { return "{}" }
        return string
    }

    /// Reads the hook's stdin JSON, bounded to 1 MiB.
    private static func agentInboxHookInput() -> [String: Any] {
        var data = Data()
        let handle = FileHandle.standardInput
        while data.count < 1_048_576 {
            let chunk = handle.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
    }
}
