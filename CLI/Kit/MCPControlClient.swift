import TurtleDiverSystem

/// The retained automation transport, as the MCP server needs it.
///
/// The System target owns the authenticated channel, the comparison
/// fingerprint and the scopes behind it. This protocol exists so the MCP state
/// machine can be exercised with a fake: no test creates, pairs, sends on or
/// closes a real `AppControlMCPClient`.
protocol MCPControlClient: AnyObject {
    var isConnected: Bool { get }
    func pair() -> AppPairResult
    func send(_ operation: AppOperation) -> AppReply
    func close()
}

extension AppControlMCPClient: MCPControlClient {}
