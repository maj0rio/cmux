import CryptoKit
import Foundation

/// Builds an in-band install for pane-bound agent launchers. The remote helper
/// is bundled with the app; no provider settings or extra SSH connection are used.
struct RemoteTmuxAgentHookInstaller {
    static func installCommand(sessionTarget: String, payload: Data? = bundledPayload) -> String? {
        guard let payload, !sessionTarget.isEmpty,
              RemoteTmuxHost.controlModeLineSafeName(sessionTarget) != nil else { return nil }
        let encoded = payload.base64EncodedString()
        let loader = "import base64,sys;exec(compile(base64.b64decode(sys.argv[3]),'<cmux-tmux-agent>','exec'))"
        let shell = ["python3", "-c", loader, "--install", sessionTarget, encoded]
            .map(RemoteTmuxHost.shellSingleQuoted).joined(separator: " ")
        return "run-shell -b -t \(RemoteTmuxHost.shellSingleQuoted(sessionTarget)) \(RemoteTmuxHost.shellSingleQuoted(shell))"
    }

    // Select exactly the installed helper built from this bundle. No path,
    // command or script comes from the remote subscription or inbox contents.
    static let piExchangeCommand: String? = {
        guard let bundledPayload else { return nil }
        let version = SHA256.hash(data: bundledPayload).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "import os,runpy;runpy.run_path(os.path.expanduser('~/.local/share/cmux/tmux-agent/\(version)/agent.py'),run_name='__main__')"
    }()

    private static let bundledPayload: Data? = {
        guard let url = Bundle.main.url(forResource: "cmux-tmux-agent", withExtension: "py", subdirectory: "bin") else {
            return nil
        }
        return try? Data(contentsOf: url)
    }()
}
