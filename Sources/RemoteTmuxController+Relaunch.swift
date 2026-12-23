import CmuxCloud
import CmuxSettings
import Foundation
import OSLog

@MainActor
extension RemoteTmuxController {
    private static let relaunchKey = "remoteTmux.relaunchPlan"

    /// Opt in to a single plain SSH alias in the local profile. Neither session
    /// imports nor host-provided names can choose where to connect.
    private static var relaunchHost: RemoteTmuxHost? {
        guard isEnabled, !isMultiplexerEnabled, ManagedRemoteConnectionsPolicy.isEnabled,
              let alias = UserDefaults.standard.string(forKey: "remoteTmux.relaunchHost"),
              !alias.isEmpty, !alias.hasPrefix("-"), alias.utf8.count <= 253,
              alias.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                  (97...122).contains($0) || [45, 46, 95].contains($0) }) else { return nil }
        return RemoteTmuxHost(destination: alias)
    }

    func relaunchPlan(host: RemoteTmuxHost, managers: [TabManager]) -> RemoteTmuxRelaunch {
        var items: [RemoteTmuxRelaunch.Item] = []
        for manager in managers {
            guard let anchor = manager.tabs.first(where: \.isRestorableInSessionSnapshot) else { continue }
            for (index, tab) in manager.tabs.enumerated() where tab.isRemoteTmuxMirror {
                guard let mirror = sessionMirror(workspaceId: tab.id), mirror.host == host,
                      let id = mirror.connection.sessionId ?? mirror.seededSessionId else { continue }
                items.append(.init(
                    localAnchor: anchor.id, workspaceId: tab.id, sessionId: id,
                    groupId: tab.groupId, index: index, title: tab.customTitle,
                    color: tab.customColor, pinned: tab.isPinned
                ))
            }
        }
        return RemoteTmuxRelaunch(hostHash: host.connectionHash, items: items)
    }

    func rememberForRelaunch(in app: AppDelegate, excluding killed: [UUID]) {
        let defaults = UserDefaults.standard
        guard let host = Self.relaunchHost else {
            defaults.removeObject(forKey: Self.relaunchKey)
            return
        }
        let managers = app.mainWindowContexts.values.filter { !killed.contains($0.windowId) }.map(\.tabManager)
        let plan = relaunchPlan(host: host, managers: managers)
        guard !plan.items.isEmpty, let data = try? JSONEncoder().encode(plan) else {
            defaults.removeObject(forKey: Self.relaunchKey)
            return
        }
        defaults.set(data, forKey: Self.relaunchKey)
    }

    @discardableResult
    func restoreOnLaunch(in app: AppDelegate) -> Task<Void, Never>? {
        guard let host = Self.relaunchHost,
              let data = UserDefaults.standard.data(forKey: Self.relaunchKey),
              let plan = try? JSONDecoder().decode(RemoteTmuxRelaunch.self, from: data),
              plan.hostHash == host.connectionHash else { return nil }
        let anchors = Set(plan.items.map(\.localAnchor))
        guard app.mainWindowContexts.values.contains(where: { context in
            context.tabManager.tabs.contains { anchors.contains($0.id) }
        }) else { return nil }
        return Task { @MainActor [weak self, weak app] in
            guard let self, let app, !app.isTerminatingApp, Self.relaunchHost == host,
                  self.windowRegistry.beginAttach(hostHash: host.connectionHash) else { return }
            defer { self.windowRegistry.endAttach(hostHash: host.connectionHash) }
            do {
                try self.refuseARouteTheLiveConnectionDoesNotUse(host)
                let result = try await self.transport(for: host).runTmux([
                    "list-sessions", "-F", RemoteTmuxRelaunch.format,
                ])
                guard result.succeeded, !app.isTerminatingApp, Self.relaunchHost == host,
                      !plan.matches(listing: result.stdout).isEmpty else { return }
                try await self.ensureControlMasterReadyForBurst(host: host)
                guard !app.isTerminatingApp, Self.relaunchHost == host else { return }
                self.restoreMirrors(plan, listing: result.stdout, host: host,
                                    managers: app.mainWindowContexts.values.map(\.tabManager))
            } catch {
                Self.logger.warning("remote-tmux: relaunch discovery failed")
            }
        }
    }

    func restoreMirrors(_ plan: RemoteTmuxRelaunch, listing: String, host: RemoteTmuxHost, managers: [TabManager]) {
        guard plan.hostHash == host.connectionHash else { return }
        for (item, name) in plan.matches(listing: listing) {
            guard RemoteTmuxHost.controlModeLineSafeName(name) != nil,
                  let manager = managers.first(where: { $0.tabs.contains { $0.id == item.localAnchor } }),
                  !sessionMirrors.values.contains(where: {
                      $0.host == host && ($0.connection.sessionId ?? $0.seededSessionId) == item.sessionId
                  }) else { continue }
            do {
                guard try mirrorSession(host: host, sessionName: name, sessionId: item.sessionId,
                                        into: manager, customTitle: item.title, restoring: true),
                      let tab = sessionMirror(host: host, sessionName: name)?.workspace else { continue }
                tab.customColor = item.color
                if item.pinned { manager.setPinned(tab, pinned: true) }
                if let group = item.groupId, manager.workspaceGroups.contains(where: { $0.id == group }) {
                    manager.addWorkspaceToGroup(workspaceId: tab.id, groupId: group, placement: .end)
                }
                if manager.tabs.indices.contains(item.index) {
                    manager.reorderWorkspace(tabId: tab.id, toIndex: item.index)
                }
            } catch {
                Self.logger.warning("remote-tmux: skipped an unavailable mirror on relaunch")
            }
        }
    }
}
