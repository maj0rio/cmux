import AppKit
import CmuxAgentJournal
import CmuxRemoteSession
import CmuxSettings
import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@MainActor
@Suite struct RemoteTmuxAgentProjectionTests {
    @Test(arguments: ["claude", "codex", "pi"])
    func lifecycleReachesDedicatedAndSharedMirrors(agent: String) throws {
        for multiplexed in [false, true] {
            let manager = TabManager()
            let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
            workspace.isRemoteTmuxMirror = true
            let connection = RemoteTmuxControlConnection(
                host: RemoteTmuxHost(destination: "agent-status-test"), sessionName: "work"
            )
            let layout = RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(7))
            connection.windowsByID[1] = RemoteTmuxWindow(id: 1, width: 80, height: 24, layout: layout)
            connection.windowOrder = [1]
            connection.publishedWindowIdByPane = [7: 1]
            let source: any RemoteTmuxSessionSource = multiplexed
                ? RemoteTmuxSessionChannel(underlying: connection, sessionName: "work", sessionId: 1, windowIds: [1])
                : connection
            let mirror = RemoteTmuxSessionMirror(
                host: connection.host, sessionName: "work", connection: source,
                tabManager: manager, workspace: workspace
            )
            defer {
                mirror.detachObserver()
                workspace.teardownAllPanels()
            }
            let key = "cmux.remote.agent:" + (agent == "claude" ? "claude_code" : agent)
            connection.handle(.subscriptionChanged(
                name: "cmux_agent_7", value: "{\"agent\":\"\(agent)\",\"state\":\"working\"}"
            ))
            #expect(workspace.statusEntries[key]?.value == "Running")
            #expect(workspace.agentLifecycleStatesByPanelId.values.contains { $0[key] == .running })
            connection.handle(.subscriptionChanged(
                name: "cmux_agent_7", value: "{\"agent\":\"\(agent)\",\"state\":\"idle\"}"
            ))
            #expect(workspace.statusEntries[key]?.value == "Idle")
            #expect(!workspace.agentLifecycleStatesByPanelId.values.contains { $0[key] == .running })
            connection.handle(.subscriptionChanged(
                name: "cmux_agent_7", value: "{\"agent\":\"\(agent)\",\"state\":\"blocked\"}"
            ))
            #expect(workspace.statusEntries[key]?.value == "Needs input")
            #expect(workspace.agentLifecycleStatesByPanelId.values.contains { $0[key] == .needsInput })
            connection.handle(.subscriptionChanged(name: "cmux_agent_7", value: ""))
            #expect(workspace.statusEntries[key] == nil)
            #expect(!workspace.agentLifecycleStatesByPanelId.values.contains { $0[key] != nil })
        }
    }

    @Test(.exclusiveAppContext) func piBadgeDoesNotGiveItsSurfaceMessagePriority() throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        let manager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let (windowID, window) = RemoteTmuxRoutingFixture.registerWindowedContext(appDelegate: app, manager: manager)
        defer {
            window.close()
            manager.window = nil
            workspace.teardownAllPanels()
            app.unregisterMainWindowContextForTesting(windowId: windowID)
        }
        workspace.isRemoteTmuxMirror = true
        let piPanelID = try #require(workspace.focusedPanelId)
        let recipientID = try #require(workspace.createReplacementTerminalPanel()?.id)
        workspace.focusPanel(piPanelID)
        try #require(workspace.focusedPanelId == piPanelID)

        let status = try #require(RemoteTmuxAgentStatus.parse(#"{"agent":"pi","state":"working"}"#))
        let projector = RemoteTmuxAgentStatusProjector()
        projector.reconcile(statuses: [7: status], panelByPane: [7: piPanelID], workspace: workspace)
        #expect(workspace.agentLifecycleStatesByPanelId[piPanelID]?[status.sidebarStatus.statusKey] == .running)

        let controller = TerminalController.shared
        let workspaceTarget = workspace.id.uuidString
        #expect(controller.agentMessageResolveRecipient(workspaceTarget)?.surfaceId == piPanelID)
        workspace.setAgentLifecycle(key: "codex", panelId: recipientID, lifecycle: .running)
        let preferred = controller.agentMessageResolveRecipient(workspaceTarget)
        #expect(preferred?.surfaceId == recipientID)
        #expect(preferred?.hasAgent == true)
        let explicit = controller.agentMessageResolveRecipient(piPanelID.uuidString)
        #expect(explicit?.surfaceId == piPanelID)
        #expect(explicit?.hasAgent == false)
        let scoped = controller.agentMessageResolveRecipient(workspaceTarget, allowedSurfaceIDs: [piPanelID])
        #expect(scoped?.surfaceId == piPanelID)
        #expect(scoped?.hasAgent == false)
        #expect(controller.agentMessageResolveRecipient(piPanelID.uuidString, allowedSurfaceIDs: [recipientID]) == nil)

        workspace.setAgentLifecycle(key: "claude_code", panelId: piPanelID, lifecycle: .running)
        #expect(controller.agentMessageResolveRecipient(workspaceTarget)?.surfaceId == piPanelID)
        #expect(controller.agentMessageResolveRecipient(workspaceTarget)?.hasAgent == true)
    }

    @Test(.exclusiveAppContext) func piHandshakeRoutesOnlyToTheProjectedSurfaceAndRequiresReceipt() async throws {
        _ = NSApplication.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        let manager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        let (windowID, window) = RemoteTmuxRoutingFixture.registerWindowedContext(appDelegate: app, manager: manager)
        workspace.isRemoteTmuxMirror = true
        let connection = RemoteTmuxControlConnection(host: RemoteTmuxHost(destination: "pi.test"), sessionName: "work")
        connection.handle(.enter)
        let layout = RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(7))
        connection.windowsByID[1] = RemoteTmuxWindow(id: 1, width: 80, height: 24, layout: layout)
        connection.windowOrder = [1]
        connection.publishedWindowIdByPane = [7: 1]
        let mirror = RemoteTmuxSessionMirror(host: connection.host, sessionName: "work", seededSessionId: 3,
                                             connection: connection, tabManager: manager, workspace: workspace)
        defer {
            mirror.detachObserver()
            window.close()
            manager.window = nil
            workspace.teardownAllPanels()
            app.unregisterMainWindowContextForTesting(windowId: windowID)
        }
        let owner = String(repeating: "a", count: 32)
        mirror.piExchange = { _, request in
            guard request.pane == "%7", request.session == "$3", request.owner == owner else { return nil }
            return .init(owner: owner, turn: 1, completed: request.message != nil, prompt: "Check sorting",
                         answer: request.message == nil ? nil : "Sorted", title: nil, accepted: request.message?.id,
                         reply: .init(id: "unissued", body: "Must not route"))
        }
        connection.handle(.subscriptionChanged(name: "cmux_agent_7",
            value: #"{"agent":"pi","state":"idle"}"# + "|\(owner)|\(owner):1"))
        let bridge = try #require(mirror.piBridges[7])
        await bridge.waitForExchange()
        let surface = try #require(mirror.controlSurfaceIdByPane[7])
        let controller = TerminalController.shared
        #expect(controller.agentMessageResolveRecipient(workspace.id.uuidString)?.surfaceId == surface)
        #expect(controller.agentMessageResolveRecipient(surface.uuidString)?.hasAgent == true)
        #expect(controller.agentMessageResolveRecipient(surface.uuidString, allowedSurfaceIDs: [surface]) == nil)
        #expect(workspace.latestSubmittedMessage == "Check sorting")
        let store = AgentMessageCenter.store
        let message = try store.append(AgentMessageDraft(senderName: "sender", recipientSurfaceId: surface.uuidString,
                                                        recipientWorkspaceId: workspace.id.uuidString, body: "question"))
        bridge.invalidate()
        await bridge.waitForExchange()
        #expect(store.message(id: message.id)?.deliveredVia == "pi.ssh-tmux")
        #expect(workspace.latestConversationMessage == "Sorted")
        #expect(store.messages(surfaceId: surface.uuidString).count == 1)
        connection.handle(.subscriptionChanged(name: "cmux_agent_7", value: ""))
        #expect(mirror.piBridge(for: surface) == nil)
        #expect(controller.agentMessageResolveRecipient(surface.uuidString) == nil)
    }

    @Test(.exclusiveAppContext) func piPeersCannotAddressAnUnreadyOrReplacedOwnerOrReplayASend() async throws {
        let manager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        workspace.isRemoteTmuxMirror = true
        let connection = RemoteTmuxControlConnection(host: RemoteTmuxHost(destination: "peers.test"), sessionName: "work")
        connection.handle(.enter)
        let layout = RemoteTmuxLayoutNode(width: 81, height: 24, x: 0, y: 0, content: .horizontal([
            .init(width: 40, height: 24, x: 0, y: 0, content: .pane(7)),
            .init(width: 40, height: 24, x: 41, y: 0, content: .pane(8))
        ]))
        connection.windowsByID[1] = RemoteTmuxWindow(id: 1, width: 81, height: 24, layout: layout)
        connection.windowOrder = [1]
        connection.publishedWindowIdByPane = [7: 1, 8: 1]
        let mirror = RemoteTmuxSessionMirror(host: connection.host, sessionName: "work", seededSessionId: 3,
                                             connection: connection, tabManager: manager, workspace: workspace)
        defer {
            mirror.detachObserver()
            workspace.teardownAllPanels()
        }
        let owner = String(repeating: "a", count: 32)
        let sibling = String(repeating: "b", count: 32)
        let attempts = PeerAttempts()
        mirror.piExchange = { _, request in await attempts.exchange(request) }
        func publish(_ pane: Int, _ owner: String) {
            connection.handle(.subscriptionChanged(name: "cmux_agent_\(pane)",
                value: #"{"agent":"pi","state":"idle"}"# + "|\(owner)|\(owner):1"))
        }
        publish(7, owner)
        let sender = try #require(mirror.piBridges[7])
        await sender.waitForExchange()
        let store = AgentMessageCenter.store
        let id = sender.surface.uuidString
        func send(_ pane: String, _ owner: String) async {
            await attempts.choose(pane, owner)
            sender.invalidate()
            await sender.waitForExchange()
        }
        await send("%8", sibling)
        publish(8, sibling)
        let target = try #require(mirror.piBridges[8])
        await target.waitForExchange()
        await send("%8", owner)
        await send("%7", owner)
        await send("%99", sibling)
        await send(target.surface.uuidString, sibling)
        _ = try store.setReceivingEnabled(false, scope: .surface, id: target.surface.uuidString)
        await send("%8", sibling)
        _ = try store.setReceivingEnabled(true, scope: .surface, id: target.surface.uuidString)
        #expect(store.messages(surfaceId: id).isEmpty)
        await send("%8", sibling)
        target.invalidate()
        await target.waitForExchange()
        let messages = store.messages(surfaceId: id)
        #expect(messages.count == 1)
        #expect(messages.first?.recipientSurfaceId == target.surface.uuidString)
        #expect(messages.first?.deliveredVia == "pi.ssh-tmux")
        publish(8, String(repeating: "c", count: 32))
        await mirror.piBridges[8]?.waitForExchange()
        await send("%8", sibling)
        #expect(store.messages(surfaceId: id).count == 1)
    }

    @Test(.exclusiveAppContext) func piPeersCrossOnlyOneTrustedServerAndReplyToTheSameInstance() async throws {
        _ = NSApplication.shared
        let previous = AppDelegate.shared
        let app = AppDelegate()
        AppDelegate.shared = app
        let controller = app.remoteTmuxController
        let key = "remoteTmux.piPeerEndpoint"
        let saved = UserDefaults.standard.object(forKey: key)
        let host = RemoteTmuxHost(destination: "peers.test", socketName: "work")
        let manager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let attempts = PeerAttempts()
        let store = AgentMessageCenter.store
        let owner = String(repeating: "a", count: 32)
        let sibling = String(repeating: "b", count: 32)
        defer {
            for id in Array(controller.sessionMirrors.keys) {
                controller.removeSessionMirror(forKey: id)?.detachObserver()
            }
            for workspace in manager.tabs { workspace.teardownAllPanels() }
            UserDefaults.standard.set(saved, forKey: key)
            AppDelegate.shared = previous
        }
        func attach(_ endpoint: RemoteTmuxHost, _ session: Int, _ pane: Int, _ token: String) async throws
            -> (RemoteTmuxControlConnection, RemoteTmuxPiBridge) {
            let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
            workspace.isRemoteTmuxMirror = true
            let name = "work-\(session)"
            let connection = RemoteTmuxControlConnection(host: endpoint, sessionName: name)
            connection.handle(.enter)
            let layout = RemoteTmuxLayoutNode(width: 80, height: 24, x: 0, y: 0, content: .pane(pane))
            connection.windowsByID[session] = RemoteTmuxWindow(id: session, width: 80, height: 24, layout: layout)
            connection.windowOrder = [session]
            connection.publishedWindowIdByPane = [pane: session]
            let mirror = RemoteTmuxSessionMirror(host: endpoint, sessionName: name, seededSessionId: session,
                                                 connection: connection, tabManager: manager, workspace: workspace)
            controller.insertSessionMirror(mirror, forKey: name)
            mirror.piExchange = { _, request in await attempts.exchange(request) }
            connection.handle(.subscriptionChanged(name: "cmux_agent_\(pane)",
                value: #"{"agent":"pi","state":"idle"}"# + "|\(token)|\(token):1"))
            let bridge = try #require(mirror.piBridges[pane])
            await bridge.waitForExchange()
            return (connection, bridge)
        }
        let (connection, sender) = try await attach(host, 1, 7, owner)
        let id = sender.surface.uuidString
        func send() async {
            await attempts.choose("%8", sibling)
            sender.invalidate()
            await sender.waitForExchange()
        }
        let permission = ["destination": host.destination, "socket": "work"]
        UserDefaults.standard.set(permission, forKey: key)
        _ = try await attach(.init(destination: "other.test", socketName: "work"), 2, 8, sibling)
        _ = try await attach(.init(destination: host.destination, socketName: "other"), 3, 8, sibling)
        _ = try await attach(.init(destination: host.destination, port: 2222, socketName: "work"), 4, 8, sibling)
        await send()
        let (_, target) = try await attach(host, 5, 8, sibling)
        let targetID = target.surface.uuidString
        UserDefaults.standard.removeObject(forKey: key)
        await send()
        UserDefaults.standard.set(["destination": host.destination, "socket": "other"], forKey: key)
        await send()
        UserDefaults.standard.set(permission, forKey: key)
        // A linked pane must not be disambiguated by an untrusted owner hint.
        _ = try await attach(host, 6, 8, String(repeating: "c", count: 32))
        await send()
        controller.removeSessionMirror(forKey: "work-6")?.detachObserver()
        #expect(store.messages(surfaceId: id).isEmpty)
        let senderWorkspace = try #require(controller.sessionMirrors["work-1"]?.workspace?.id.uuidString)
        let targetWorkspace = try #require(controller.sessionMirrors["work-5"]?.workspace?.id.uuidString)
        _ = try store.setReceivingEnabled(false, scope: .workspace, id: targetWorkspace)
        await send()
        _ = try store.setReceivingEnabled(true, scope: .workspace, id: targetWorkspace)
        #expect(store.messages(surfaceId: id).isEmpty)
        await send()
        target.invalidate()
        await target.waitForExchange()
        let question = try #require(store.messages(surfaceId: targetID).first)
        #expect(question.senderWorkspaceId == senderWorkspace)
        #expect(question.recipientWorkspaceId == targetWorkspace)
        #expect(question.senderInstance != nil && question.recipientInstance != nil)
        #expect(question.deliveredVia == "pi.ssh-tmux")
        func reply(to messageID: String) async {
            await attempts.reply(to: messageID)
            target.invalidate()
            await target.waitForExchange()
        }
        UserDefaults.standard.removeObject(forKey: key)
        await reply(to: question.id)
        #expect(store.messages(surfaceId: id).count == 1)
        UserDefaults.standard.set(permission, forKey: key)
        await reply(to: question.id)
        await reply(to: question.id)
        sender.invalidate()
        await sender.waitForExchange()
        let response = try #require(store.messages(surfaceId: id).first { $0.inReplyTo == question.id })
        #expect(response.threadId == question.threadId)
        #expect(response.recipientInstance == question.senderInstance)
        #expect(response.recipientWorkspaceId == senderWorkspace)
        #expect(response.deliveredVia == "pi.ssh-tmux")
        #expect(store.messages(surfaceId: id).count == 2)
        await send()
        target.invalidate()
        await target.waitForExchange()
        let second = try #require(store.messages(surfaceId: targetID).first { $0.id != question.id && $0.inReplyTo == nil })
        connection.handle(.subscriptionChanged(name: "cmux_agent_7", value: ""))
        connection.handle(.subscriptionChanged(name: "cmux_agent_7",
            value: #"{"agent":"pi","state":"idle"}"# + "|\(owner)|\(owner):2"))
        await controller.sessionMirrors["work-1"]?.piBridges[7]?.waitForExchange()
        await reply(to: second.id)
        #expect(store.messages(surfaceId: targetID).count == 3)
    }

    private actor PeerAttempts {
        var nextReply: String?
        func reply(to id: String) { nextReply = id }
        var destination: (String, String)?
        var previous: RemoteTmuxPiBridge.Snapshot.Peer?
        func choose(_ pane: String, _ owner: String) { destination = (pane, owner) }
        func exchange(_ request: RemoteTmuxPiBridge.Request) -> RemoteTmuxPiBridge.Snapshot {
            var peer: RemoteTmuxPiBridge.Snapshot.Peer?
            if request.pane == "%7" {
                if let (pane, owner) = destination, let token = request.peerToken {
                    peer = .init(id: token, pane: pane, owner: owner, body: "question")
                    destination = nil
                    previous = peer
                } else {
                    // A lost receipt leaves the old request in the next response.
                    peer = previous
                    previous = nil
                }
            }
            return .init(owner: request.owner, turn: 0, completed: false, prompt: nil, answer: nil,
                         title: nil, accepted: request.message?.id, reply: takeReply(request.pane), peer: peer)
        }
        private func takeReply(_ pane: String) -> RemoteTmuxPiBridge.Snapshot.Reply? {
            guard pane == "%8", let id = nextReply else { return nil }
            nextReply = nil
            return .init(id: id, body: "answer")
        }
    }

    @Test(.exclusiveAppContext) func piReattachProjectsTheNewestEventsNotTheLastSSHResponse() async throws {
        let key = AutomationCatalogSection().workspaceAutoNaming.userDefaultsKey
        let previous = UserDefaults.standard.object(forKey: key)
        UserDefaults.standard.set(true, forKey: key)
        defer { UserDefaults.standard.set(previous, forKey: key) }
        let manager = TabManager(autoWelcomeIfNeeded: false, createInitialWorkspace: false)
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        workspace.isRemoteTmuxMirror = true
        let connection = RemoteTmuxControlConnection(host: RemoteTmuxHost(destination: "restore.test"), sessionName: "work")
        connection.handle(.enter)
        let layout = RemoteTmuxLayoutNode(width: 81, height: 24, x: 0, y: 0, content: .horizontal([
            .init(width: 40, height: 24, x: 0, y: 0, content: .pane(7)),
            .init(width: 40, height: 24, x: 41, y: 0, content: .pane(8))
        ]))
        connection.windowsByID[1] = RemoteTmuxWindow(id: 1, width: 81, height: 24, layout: layout)
        connection.windowOrder = [1]
        connection.publishedWindowIdByPane = [7: 1, 8: 1]
        let mirror = RemoteTmuxSessionMirror(host: connection.host, sessionName: "work", seededSessionId: 3,
                                             connection: connection, tabManager: manager, workspace: workspace)
        defer {
            mirror.detachObserver()
            workspace.teardownAllPanels()
        }
        mirror.piExchange = { _, request in
            let fields = request.pane == "%7"
                ? #""prompt":"First","submittedAt":10,"answer":"Newest","completedAt":40"#
                : #""prompt":"Second","submittedAt":20,"answer":"Older","completedAt":30,"title":"Sort the catalog","titleAt":30"#
            let wire = #"{"owner":"\#(request.owner)","turn":1,"completed":true,\#(fields)}"#
            return .parse(wire, owner: request.owner)
        }
        func attach(_ pane: Int, _ owner: String) async throws {
            connection.handle(.subscriptionChanged(name: "cmux_agent_\(pane)",
                value: #"{"agent":"pi","state":"idle"}"# + "|\(owner)|\(owner):1"))
            let bridge = try #require(mirror.piBridges[pane])
            await bridge.waitForExchange()
            #expect(bridge.ready)
        }
        // The active pane completed last but its snapshot arrives first. Only the
        // sibling had a title before detach; neither handshake should replay a turn.
        try await attach(7, String(repeating: "a", count: 32))
        let sibling = String(repeating: "b", count: 32)
        try await attach(8, sibling)
        #expect(workspace.latestSubmittedMessage == "Second")
        #expect(workspace.latestConversationMessage == "Newest")
        #expect(workspace.customTitle == "Sort the catalog")
        #expect(workspace.effectiveCustomTitleSource == .auto)
        workspace.setCustomTitle("My workspace")
        connection.handle(.subscriptionChanged(name: "cmux_agent_8", value: ""))
        try await attach(8, sibling)
        #expect(workspace.customTitle == "My workspace")
        #expect(workspace.effectiveCustomTitleSource == .user)
        #expect(workspace.latestConversationMessage == "Newest")
    }

    @Test func workspaceStatusUsesMostUrgentPaneAcrossPanels() throws {
        let manager = TabManager()
        let workspace = manager.addWorkspace(select: false, autoWelcomeIfNeeded: false)
        workspace.isRemoteTmuxMirror = true
        defer { workspace.teardownAllPanels() }
        let firstPanelID = try #require(workspace.panels.keys.first)
        let secondPanel = try #require(workspace.createReplacementTerminalPanel())
        let projector = RemoteTmuxAgentStatusProjector()
        let key = "cmux.remote.agent:codex"
        let working = try #require(RemoteTmuxAgentStatus.parse(#"{"agent":"codex","state":"working"}"#))
        let blocked = try #require(RemoteTmuxAgentStatus.parse(#"{"agent":"codex","state":"blocked"}"#))

        projector.reconcile(
            statuses: [7: working, 8: blocked],
            panelByPane: [7: firstPanelID, 8: secondPanel.id],
            workspace: workspace
        )

        #expect(workspace.statusEntries[key]?.value == "Needs input")
    }
}
