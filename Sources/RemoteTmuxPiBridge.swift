import CmuxAgentJournal
import CmuxSettings
import Foundation

/// One owner of one mirror pane. The control subscription is a doorbell only:
/// excerpts, inbox contents and receipts travel over a bounded SSH stdio exchange.
/// No listener on the Mac and no remote access to the cmux command socket.
@MainActor
final class RemoteTmuxPiBridge {
    struct Request: Encodable, Sendable {
        struct Delivery: Encodable, Sendable {
            let id: String
            let text: String
            let replyable: Bool
        }
        let owner: String
        let pane: String
        let session: String
        let naming: Bool
        let message: Delivery?
        let receipt: String?
    }

    struct Snapshot: Decodable, Sendable {
        struct Reply: Decodable, Sendable {
            let id: String
            let body: String
        }
        let owner: String
        let turn: UInt64
        let completed: Bool
        let prompt: String?
        let answer: String?
        let title: String?
        let accepted: String?
        let reply: Reply?

        static func parse(_ wire: String, owner: String) -> Self? {
            guard wire.utf8.count <= 131_072,
                  let value = try? JSONDecoder().decode(Self.self, from: Data(wire.utf8)),
                  value.owner == owner,
                  (value.prompt?.utf8.count ?? 0) <= 2048,
                  (value.answer?.utf8.count ?? 0) <= 2048,
                  (value.title?.count ?? 0) <= 80,
                  (value.reply?.body.utf8.count ?? 0) <= AgentMessageDraft.maximumBodyBytes else { return nil }
            return value
        }
    }

    typealias Exchange = @Sendable (RemoteTmuxHost, Request) async -> Snapshot?
    private weak var mirror: RemoteTmuxSessionMirror?
    let pane: Int
    let surface: UUID
    let owner: String
    let session: Int
    private let exchange: Exchange
    private var revision: UInt64?
    private var task: Task<Void, Never>?
    private var leaseDeadline: Task<Void, Never>?
    private var retriedID: String?
    private var pending = false
    private var lastTurn: UInt64?
    private var lastCompletion: UInt64?
    private var lastTitle: String?
    private var receipt: String?
    private var replyable: [String] = []
    private let poller = UUID().uuidString
    private(set) var ready = false

    init(mirror: RemoteTmuxSessionMirror, pane: Int, surface: UUID, owner: String, session: Int,
         exchange: @escaping Exchange = RemoteTmuxPiBridge.fetch) {
        self.mirror = mirror
        self.pane = pane
        self.surface = surface
        self.owner = owner
        self.session = session
        self.exchange = exchange
    }

    static var enabled: Bool {
        IntegrationsCatalogSection().piHooksEnabled.value(in: .standard)
    }

    private var isCurrent: Bool {
        guard let mirror, mirror.piBridges[pane] === self,
              mirror.connection.connectionState == .connected,
              mirror.connection.paneAgentStatuses[pane]?.piEvent?.owner == owner,
              mirror.controlPaneLocation(surfaceID: surface)?.pane.tmuxPaneID == pane,
              (mirror.connection.sessionId ?? mirror.seededSessionId) == session else { return false }
        return !Task.isCancelled && Self.enabled
    }

    func stop() {
        ready = false
        task?.cancel()
        leaseDeadline?.cancel()
        mirror = nil
    }

    func waitForExchange() async { await task?.value }

    // Only the journal can expire an unacknowledged lease. Recheck once at
    // that deadline, without stalling unrelated preview events in the interim.
    private func retryAfterLeaseExpiry(id: String) {
        guard retriedID != id, leaseDeadline == nil else { return }
        retriedID = id
        leaseDeadline = Task { [weak self] in
            let lifetime = Int(AgentMessageStore.deferredLeaseLifetime * 1000)
            await RemoteTmuxRetryDelay.wait(milliseconds: lifetime)
            guard !Task.isCancelled else { return }
            self?.leaseDeadline = nil
            self?.invalidate()
        }
    }

    func invalidate(revision next: UInt64? = nil) {
        if let next {
            guard revision != next else { return }
            revision = next
        }
        pending = true
        guard task == nil else { return }
        task = Task { [weak self] in
            guard let self else { return }
            defer { self.task = nil }
            while self.pending && self.isCurrent {
                self.pending = false
                await self.synchronize()
            }
        }
    }

    private func shouldName(_ workspace: Workspace) -> Bool {
        AutomationCatalogSection().workspaceAutoNaming.value(in: .standard)
            && workspace.effectiveCustomTitleSource != .user
            && mirror?.preferredPiSurface == surface
    }

    private func synchronize() async {
        guard let mirror, let workspace = mirror.workspace else { return }
        let store = AgentMessageCenter.store
        let recipient = surface.uuidString
        let workspaceID = workspace.id.uuidString
        // The first exchange is a capability handshake, never a delivery.
        var lease: AgentMessageDeferredLease?
        if ready && AgentMessageCenter.isEnabled() {
            lease = await Task.detached { [poller] in
                store.deferredMessages(recipientSurfaceId: recipient, pollerKey: poller, limit: 1)
            }.value
        }
        guard isCurrent else { return }
        var delivery: Request.Delivery?
        if let message = lease?.messages.first {
            guard message.recipientWorkspaceId == workspaceID,
                  AgentMessageCenter.isEnabled(),
                  !AgentMessageCenter.isReceivingDisabled(scope: .surface, id: surface),
                  !AgentMessageCenter.isReceivingDisabled(scope: .workspace, id: workspace.id) else { return }
            let text = [message].agentPromptText.replacingOccurrences(
                of: "Reply with: cmux agent message --reply-to \(message.id) \"<text>\"",
                with: "Reply with the cmux_reply tool and id \(message.id)."
            )
            delivery = .init(id: message.id, text: text, replyable: message.senderSurfaceId != nil)
        }
        let request = Request(owner: owner, pane: "%\(pane)", session: "$\(session)",
                              naming: shouldName(workspace), message: delivery, receipt: receipt)
        guard let snapshot = await exchange(mirror.host, request), isCurrent, snapshot.owner == owner else {
            // No receipt, no claim. The journal's bounded lease expires even if
            // this mirror was detached mid-exchange. Pi deduplicates by ID.
            if isCurrent, let delivery { retryAfterLeaseExpiry(id: delivery.id) }
            return
        }
        if !ready {
            ready = true
            let outcome = await Task.detached { [poller] in
                store.poll(recipientSurfaceId: recipient, pollerKey: poller, register: true)
            }.value
            if case let .current(count) = outcome {
                if count > 0 {
                    pending = true
                } else if store.hasQueued(recipientSurfaceId: recipient) {
                    retryAfterLeaseExpiry(id: poller)
                }
            }
        }
        guard isCurrent else { return }
        apply(snapshot, to: workspace, mirror: mirror)
        if let delivery, let lease {
            guard snapshot.accepted == delivery.id else {
                retryAfterLeaseExpiry(id: delivery.id)
                return
            }
            let acknowledged = await Task.detached { [poller] in
                store.acknowledgeDeferredLease(id: lease.id, recipientSurfaceId: recipient,
                                               pollerKey: poller, via: "pi.ssh-tmux")
            }.value
            if acknowledged.first?.id == delivery.id {
                if delivery.replyable {
                    replyable.append(delivery.id)
                    if replyable.count > 256 { replyable.removeFirst() }
                }
                if store.hasQueued(recipientSurfaceId: recipient) { pending = true }
            }
        }
        guard isCurrent else { return }
        if let reply = snapshot.reply {
            await accept(reply, store: store, workspace: workspace)
        } else {
            receipt = nil
        }
    }

    /// The peer cannot pick a target, sender identity, thread or command. A
    /// one-shot reply is possible only for an acknowledged delivery to this
    /// exact pane owner, and only back to the original, still-live sender.
    private func accept(_ reply: Snapshot.Reply, store: AgentMessageStore, workspace: Workspace) async {
        guard let index = replyable.firstIndex(of: reply.id),
              let parent = store.message(id: reply.id), parent.recipientSurfaceId == surface.uuidString,
              parent.recipientWorkspaceId == workspace.id.uuidString,
              let sender = parent.senderSurfaceId, UUID(uuidString: sender) != nil,
              let target = TerminalController.shared.agentMessageResolveRecipient(sender),
              target.surfaceId.uuidString == sender,
              parent.senderWorkspaceId == nil || parent.senderWorkspaceId == target.workspaceId.uuidString,
              target.surfaceId != surface else { return }
        let draft = AgentMessageDraft(senderName: "Pi (ssh-tmux)", senderSurfaceId: surface.uuidString,
                                      senderWorkspaceId: workspace.id.uuidString, recipientSurfaceId: sender,
                                      recipientWorkspaceId: target.workspaceId.uuidString, body: reply.body,
                                      inReplyTo: parent.id)
        guard await Task.detached(operation: { (try? store.append(draft)) != nil }).value else { return }
        replyable.remove(at: index)
        receipt = parent.id
        pending = true
    }

    private func apply(_ value: Snapshot, to workspace: Workspace, mirror: RemoteTmuxSessionMirror) {
        guard value.turn >= (lastTurn ?? 0),
              let panelID = mirror.controlPaneLocation(surfaceID: surface)?.containerPanelID else { return }
        let initialSnapshot = lastTurn == nil
        if value.turn == 0 {
            lastTurn = 0
            return
        }
        if lastTurn != value.turn {
            workspace.recordSubmittedMessage(value.prompt, panelId: panelID)
            lastTurn = value.turn
        }
        if value.completed && lastCompletion != value.turn {
            lastCompletion = value.turn
            workspace.recordConversationMessage(value.answer)
            if !initialSnapshot, let text = value.answer, !text.isEmpty {
                mirror.deliverPaneNotification(paneId: pane, title: "Pi", body: text)
            }
        }
        if shouldName(workspace), let title = value.title, title != lastTitle, !title.isEmpty,
           title.rangeOfCharacter(from: .controlCharacters) == nil {
            workspace.owningTabManager?.setCustomTitle(tabId: workspace.id, title: title, source: .auto,
                                                       propagateToRemoteTmux: false, propagateToCloud: false)
            lastTitle = title
        }
    }

    nonisolated static func fetch(host: RemoteTmuxHost, request: Request) async -> Snapshot? {
        guard host.transport == .ssh, let command = RemoteTmuxAgentHookInstaller.piExchangeCommand,
              let input = try? JSONEncoder().encode(request), input.count <= 131_072 else { return nil }
        let transport = RemoteTmuxSSHTransport(host: host)
        return await withTaskGroup(of: Snapshot?.self) { group in
            group.addTask {
                let args = ["python3", "-c", command, "--pi-exchange", host.socketName ?? ""]
                guard let result = try? await transport.run(args, privateInput: input), result.succeeded else { return nil }
                return Snapshot.parse(result.stdout, owner: request.owner)
            }
            group.addTask {
                // Hard deadline on the SSH process, canceled on its exit edge.
                await RemoteTmuxRetryDelay.wait(milliseconds: 10_000)
                return nil
            }
            defer { group.cancelAll() }
            return await group.next() ?? nil
        }
    }
}
