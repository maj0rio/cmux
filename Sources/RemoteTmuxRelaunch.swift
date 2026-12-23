import Foundation

/// Local sidebar metadata only. Never deserialize SSH arguments or a launch command
/// from an imported session, and never turn a mirror into a local terminal.
struct RemoteTmuxRelaunch: Codable, Sendable {
    struct Item: Codable, Sendable {
        let localAnchor: UUID
        let workspaceId: UUID
        let sessionId: Int
        let groupId: UUID?
        let index: Int
        let title: String?
        let color: String?
        let pinned: Bool
    }

    let hostHash: String
    let items: [Item]
    static let format = "#{session_id}:#{CMUX_WORKSPACE_ID}:#{session_name}"

    /// tmux reuses numeric ids after a server restart. Also require the workspace
    /// marker cmux already writes on attach. A rename is fine; a replacement is not.
    func matches(listing: String) -> [(item: Item, name: String)] {
        let rows = RemoteTmuxSessionListParser.splitRows(listing, fieldCount: 3)
        let sessions = Dictionary(grouping: rows, by: { $0[0] })
        var seen = Set<Int>()
        return items.compactMap { item in
            guard let candidates = sessions["$\(item.sessionId)"], candidates.count == 1,
                  let row = candidates.first, UUID(uuidString: row[1]) == item.workspaceId,
                  !row[2].isEmpty, seen.insert(item.sessionId).inserted else { return nil }
            return (item, row[2])
        }
    }
}
