import Foundation
import Testing

#if canImport(cmux_DEV)
@testable import cmux_DEV
#elseif canImport(cmux)
@testable import cmux
#endif

@Suite struct RemoteTmuxAgentStatusTests {
    @Test(arguments: [
        ("claude", "working"), ("claude", "blocked"), ("claude", "idle"),
        ("codex", "working"), ("codex", "blocked"), ("codex", "idle")
    ])
    func parsesHookContract(agent: String, state: String) {
        let status = RemoteTmuxAgentStatus.parse("{\"agent\":\"\(agent)\",\"state\":\"\(state)\"}")
        #expect(status?.agent.rawValue == agent)
        #expect(status?.state.rawValue == state)
    }

    @Test func onlyMatchingPiOwnerPublishesAnInbox() throws {
        let status = #"{"agent":"pi","state":"idle"}"#
        let owner = String(repeating: "a", count: 32)
        let live = try #require(RemoteTmuxAgentStatus.parse("\(status)|\(owner)|\(owner):12"))
        #expect(live.agent == .pi)
        #expect(live.piEvent?.owner == owner)
        #expect(live.piEvent?.revision == 12)
        for wire in [status, "\(status)||", "\(status)|\(owner)|\(owner):xyz",
                     "\(status)|\(owner)|\(String(repeating: "b", count: 32)):1",
                     "\(status)|bad|bad:2", "\(status.replacingOccurrences(of: "pi", with: "codex"))|\(owner)|\(owner):2"] {
            let parsed = try #require(RemoteTmuxAgentStatus.parse(wire))
            #expect(parsed.piEvent == nil)
        }
    }

    @Test(arguments: ["working", "idle"])
    func mapsPiToItsOwnSidebarSlot(state: String) throws {
        let status = try #require(RemoteTmuxAgentStatus.parse("{\"agent\":\"pi\",\"state\":\"\(state)\"}"))
        #expect(status.sidebarStatus.statusKey == "cmux.remote.agent:pi")
        #expect(status.sidebarStatus.activity == (state == "working" ? .running : .idle))
    }

    @Test(arguments: ["", "{}", "not json", "{\"agent\":\"codex\",\"state\":\"bogus\"}",
                      "{\"agent\":\"bogus\",\"state\":\"working\"}", String(repeating: "x", count: 1025)])
    func clearsMalformedOrAbsentStatus(raw: String) {
        #expect(RemoteTmuxAgentStatus.parse(raw) == nil)
    }
}
