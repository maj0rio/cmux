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
        // The real tmux session name, never a local-only workspace title.
        let titleScope: String
        let naming: Bool
        let message: Delivery?
        let receipt: String?
        let peerToken: String?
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
        struct Peer: Decodable, Sendable {
            let id: String
            let pane: String
            let owner: String
            let body: String
        }
        var peer: Peer? = nil
        // Monotonic microseconds on the remote host. Optional for Pi processes
        // still running an earlier helper when the mirror is reattached.
        var submittedAt: UInt64?
        var completedAt: UInt64?
        var titleAt: UInt64?

        static func parse(_ wire: String, owner: String) -> Self? {
            guard wire.utf8.count <= 131_072,
                  let value = try? JSONDecoder().decode(Self.self, from: Data(wire.utf8)),
                  value.owner == owner,
                  (value.prompt?.utf8.count ?? 0) <= 2048,
                  (value.answer?.utf8.count ?? 0) <= 2048,
                  (value.title?.count ?? 0) <= 80,
                  (value.reply?.body.utf8.count ?? 0) <= AgentMessageDraft.maximumBodyBytes,
                  (value.peer?.body.utf8.count ?? 0) <= AgentMessageDraft.maximumBodyBytes,
                  (value.peer?.id.utf8.count ?? 0) <= 36,
                  (value.peer?.owner.utf8.count ?? 0) <= 32,
                  (value.peer?.pane.utf8.count ?? 0) <= 11,
                  value.peer == nil || value.reply == nil else { return nil }
            return value
        }
    }

    // A turn counter orders one pane only. Each mirror merges its independent
    // exchanges by event time, not by SSH completion order or current focus.
    struct MetadataOrder {
        var submission: UInt64?
        var conversation: UInt64?
        var title: UInt64?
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
    private let instance = UUID()
    private var peerToken = UUID().uuidString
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

    private func allowsAutoTitle(_ workspace: Workspace) -> Bool {
        let source = workspace.effectiveCustomTitleSource
        return (source == nil || source == .auto)
            && AutomationCatalogSection().workspaceAutoNaming.value(in: .standard)
    }

    private func synchronize() async {
        guard let mirror, let workspace = mirror.workspace else { return }
        let store = AgentMessageCenter.store
        let recipient = surface.uuidString
        let workspaceID = workspace.id.uuidString
        // The first exchange is a capability handshake, never a delivery.
        var lease: AgentMessageDeferredLease?
        if ready && AgentMessageCenter.isEnabled() {
            lease = await Task.detached { [poller, instance] in
                store.deferredMessages(recipientSurfaceId: recipient, pollerKey: poller, limit: 1,
                                       recipientInstance: instance)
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
                              titleScope: mirror.sessionName,
                              naming: mirror.preferredPiSurface == surface && allowsAutoTitle(workspace),
                              message: delivery, receipt: receipt,
                              peerToken: store.block(recipientSurfaceId: recipient, recipientWorkspaceId: workspaceID) == nil
                                  ? peerToken : nil)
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
        if let peer = snapshot.peer {
            guard peer.id == request.peerToken, peer.id == peerToken else { return }
            // Exactly one attempt per issued token, even if an SSH receipt gets
            // lost. A new bridge has a fresh token and cannot replay this send.
            peerToken = UUID().uuidString
            receipt = nil
            pending = true
            guard let number = Int(peer.pane.dropFirst()), number >= 0, peer.pane == "%\(number)",
                  let target = resolvePeer({ $0.piBridges[number] }), target.owner == peer.owner else { return }
            if await sendPeer(to: target, body: peer.body, store: store, workspace: workspace) {
                receipt = peer.id
            }
        } else if let reply = snapshot.reply {
            await accept(reply, store: store, workspace: workspace)
        } else {
            receipt = nil
        }
    }

    /// A Mac-local grant names one SSH config destination and one tmux server
    /// ("default" for the unnamed socket). No SSH overrides, hash-only matches,
    /// host discovery or remote-supplied routing authority. Recheck on replies.
    private func peerScope(_ source: RemoteTmuxSessionMirror) -> [RemoteTmuxSessionMirror] {
        let host = source.host
        guard let grant = UserDefaults.standard.dictionary(forKey: "remoteTmux.piPeerEndpoint") as? [String: String],
              grant.count == 2, let destination = grant["destination"], !destination.isEmpty,
              destination.utf8.elementsEqual(host.destination.utf8), grant["socket"] == (host.socketName ?? "default"),
              host == RemoteTmuxHost(destination: destination, socketName: host.socketName),
              let controller = AppDelegate.shared?.remoteTmuxController else { return [source] }
        let mirrors = controller.sessionMirrors.values.filter {
            $0.host == host && $0.host.destination.utf8.elementsEqual(host.destination.utf8)
        }
        return mirrors.contains(where: { $0 === source }) ? mirrors : [source]
    }

    /// A linked pane may be projected into more than one session. Count all
    /// projections before considering readiness or a sender-supplied owner hint.
    private func resolvePeer(_ lookup: (RemoteTmuxSessionMirror) -> RemoteTmuxPiBridge?) -> RemoteTmuxPiBridge? {
        guard let mirror, mirror.workspace?.remoteTmuxSessionMirror === mirror else { return nil }
        let scope = peerScope(mirror)
        let matches = scope.compactMap(lookup)
        guard matches.count == 1, let target = matches.first, let destination = target.mirror,
              destination.workspace?.remoteTmuxSessionMirror === destination,
              target.pane != pane,
              scope.filter({ $0.controlSurfaceIdByPane[pane] != nil }).count == 1,
              scope.filter({ $0.controlSurfaceIdByPane[target.pane] != nil }).count == 1,
              destination === mirror || target.session != session else { return nil }
        return target
    }

    private func sendPeer(to target: RemoteTmuxPiBridge, body: String, store: AgentMessageStore,
                          workspace: Workspace, replyingTo: String? = nil) async -> Bool {
        let workspaceID = workspace.id.uuidString
        guard mirror?.workspace === workspace, let recipient = target.mirror?.workspace,
              isCurrent, ready, target.isCurrent, target.ready,
              target.surface != surface, target.owner != owner,
              store.block(recipientSurfaceId: surface.uuidString, recipientWorkspaceId: workspaceID) == nil
        else { return false }
        var draft = AgentMessageDraft(senderName: "Pi (ssh-tmux %\(pane))", senderSurfaceId: surface.uuidString,
                                      senderWorkspaceId: workspaceID, recipientSurfaceId: target.surface.uuidString,
                                      recipientWorkspaceId: recipient.id.uuidString, body: body, inReplyTo: replyingTo)
        draft.senderInstance = instance
        draft.recipientInstance = target.instance
        // The journal's change handler wakes only the recipient bridge.
        return await Task.detached { [draft] in (try? store.append(draft)) != nil }.value
    }

    /// The reply tool cannot pick a target, sender identity, thread or command. A
    /// one-shot reply is possible only for an acknowledged delivery to this
    /// exact pane owner, and only back to the original, still-live sender.
    private func accept(_ reply: Snapshot.Reply, store: AgentMessageStore, workspace: Workspace) async {
        guard let index = replyable.firstIndex(of: reply.id),
              let parent = store.message(id: reply.id), parent.recipientSurfaceId == surface.uuidString,
              parent.recipientWorkspaceId == workspace.id.uuidString,
              let sender = parent.senderSurfaceId, let senderID = UUID(uuidString: sender) else { return }
        if let expected = parent.senderInstance {
            guard parent.recipientInstance == instance,
                  let peer = resolvePeer({ $0.piBridge(for: senderID) }), peer.instance == expected,
                  peer.mirror?.workspace?.id.uuidString == parent.senderWorkspaceId,
                  await sendPeer(to: peer, body: reply.body, store: store, workspace: workspace, replyingTo: parent.id)
            else { return }
        } else {
            guard let target = TerminalController.shared.agentMessageResolveRecipient(sender),
                  target.surfaceId.uuidString == sender,
                  parent.senderWorkspaceId == nil || parent.senderWorkspaceId == target.workspaceId.uuidString,
                  target.surfaceId != surface else { return }
            let draft = AgentMessageDraft(senderName: "Pi (ssh-tmux)", senderSurfaceId: surface.uuidString,
                                          senderWorkspaceId: workspace.id.uuidString, recipientSurfaceId: sender,
                                          recipientWorkspaceId: target.workspaceId.uuidString, body: reply.body,
                                          inReplyTo: parent.id)
            guard await Task.detached(operation: { (try? store.append(draft)) != nil }).value else { return }
        }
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
        func advance(_ time: UInt64?, past previous: inout UInt64?) -> Bool {
            // Legacy live events still count, but replaying an undated handshake
            // must not replace a dated preview from another pane.
            guard let time else { return !initialSnapshot || previous == nil }
            if let previous, time <= previous { return false }
            previous = time
            return true
        }
        if lastTurn != value.turn {
            lastTurn = value.turn
            if let prompt = value.prompt, !prompt.isEmpty,
               advance(value.submittedAt, past: &mirror.piMetadata.submission) {
                let updatePreview = advance(value.submittedAt, past: &mirror.piMetadata.conversation)
                workspace.recordSubmittedMessage(prompt, panelId: panelID, updateConversation: updatePreview)
            }
        }
        if value.completed && lastCompletion != value.turn {
            lastCompletion = value.turn
            if let answer = value.answer, !answer.isEmpty,
               advance(value.completedAt, past: &mirror.piMetadata.conversation) {
                workspace.recordConversationMessage(answer)
            }
            if !initialSnapshot, let text = value.answer, !text.isEmpty {
                mirror.deliverPaneNotification(paneId: pane, title: "Pi", body: text)
            }
        }
        // Only the preferred pane can request a name. On reattach that pane
        // may have lost focus since generating the last workspace title.
        if let title = value.title, !title.isEmpty, title.rangeOfCharacter(from: .controlCharacters) == nil,
           (initialSnapshot || mirror.preferredPiSurface == surface), allowsAutoTitle(workspace),
           (value.titleAt != nil || title != lastTitle), advance(value.titleAt, past: &mirror.piMetadata.title) {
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
