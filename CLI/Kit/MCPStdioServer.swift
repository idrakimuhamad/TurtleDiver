import CoreFoundation
import Darwin
import Foundation
import TurtleDiverSystem

/// The MCP (Model Context Protocol) server for the app's control operations.
///
/// Transport: newline-delimited JSON-RPC 2.0 on standard input/output. Bounded
/// on purpose: one request per line, a hard byte cap, a fixed method set, zero
/// tool arguments, and no notification ever has an effect.
///
/// The server is stateful per client: `initialize`, then the
/// `notifications/initialized` notification, before `tools/list` or
/// `tools/call` will dispatch. A line is only handed to the session when it was
/// terminated by a newline and decoded as valid UTF-8; a truncated or malformed
/// line can therefore never act.
///
/// One `AppControlMCPClient` is created per stdio session and closed when the
/// stream ends or fails. Before the first `automation_pair` attempt, every tool
/// call is a one-shot attended request. That attempt switches the session to
/// the retained channel: only `vpn_status`, `vpn_connect` and `vpn_disconnect`
/// are allowed there, remote access and diagnostics are not, and the session
/// never falls back to one-shot requests after a refusal or loss. The
/// comparison fingerprint returned by `automation_pair` is public, not a
/// credential, and is never used as one.
enum MCPStdioServer {
    /// The protocol revision this server implements. `structuredContent` in a
    /// tool result is part of this revision; a client that only knows a newer
    /// one is told this one and decides for itself.
    static let protocolVersion = "2025-06-18"

    /// 1 MiB. A longer line is discarded up to its newline and answered with one
    /// fixed error; no part of it is parsed or echoed.
    static let maxRequestBytes = 1_048_576

    /// The one MCP tool that is not an `AppOperation`.
    static let automationPairToolName = "automation_pair"

    /// The only operations a successfully paired session may use. Remote access
    /// and diagnostics are deliberately absent: they require an attended
    /// one-shot request in a new session.
    static let retainedOperations: Set<AppOperation> = [
        .vpnStatus, .vpnConnect, .vpnDisconnect,
    ]

    /// A retained outcome that is fatal even if the client still reports the
    /// socket as connected. A legitimate `.denied` (pending approval or out of
    /// scope), `.busy`, `.failed` or app-level `.unavailable` is an operation
    /// result, not a channel loss: closing on those would orphan the server-side
    /// grant. `.timeout`, `.invalid` and `.untrusted` are transport/protocol
    /// failures and fail the session closed.
    static func isFatal(_ outcome: AppReply.Outcome) -> Bool {
        switch outcome {
        case .timeout, .invalid, .untrusted: return true
        case .status, .accepted, .unchanged, .denied, .unavailable, .busy, .failed: return false
        }
    }

    struct Tool {
        enum Kind {
            case operation(AppOperation)
            case automationPair
        }

        let kind: Kind
        let summary: String

        var name: String {
            switch kind {
            case .operation(let operation): return operation.rawValue
            case .automationPair: return MCPStdioServer.automationPairToolName
            }
        }

        var operation: AppOperation? {
            if case .operation(let operation) = kind { return operation }
            return nil
        }

        /// Zero arguments, and closed: `additionalProperties: false` means a
        /// caller cannot smuggle an option the CLI does not have. This applies
        /// to `automation_pair` too: the fingerprint is returned, never supplied.
        var inputSchema: [String: Any] {
            let schema: [String: Any] = [
                "type": "object",
                "properties": [String: Any](),
                "additionalProperties": false,
                "required": [String](),
            ]
            return schema
        }

        var jsonObject: [String: Any] {
            let object: [String: Any] = [
                "name": name,
                "description": summary,
                "inputSchema": inputSchema,
            ]
            return object
        }
    }

    private static let summaries: [AppOperation: String] = [
        .vpnConnect: "Ask the running app to connect the VPN. Prompts the user on a one-shot request; a paired session uses the approved VPN scopes without a per-call prompt. Asynchronous: accepted means queued; do not poll automatically, because a one-shot status call prompts again. No standalone fallback.",
        .vpnDisconnect: "Ask the running app to disconnect the VPN. Prompts the user on a one-shot request; a paired session uses the approved VPN scopes without a per-call prompt. Asynchronous: accepted means queued; do not poll automatically, because a one-shot status call prompts again. No standalone fallback.",
        .vpnStatus: "Read the VPN state from the running app. Prompts the user on a one-shot request; a paired session uses the approved VPN scope without a per-call prompt. Do not call in a loop. No standalone fallback.",
        .remoteEnable: "Ask the running app to enable Remote Access. Prompts the user on a one-shot request. Not available on a paired session; use a new attended session. Asynchronous: accepted means queued; do not poll automatically. No standalone fallback.",
        .remoteDisable: "Ask the running app to disable Remote Access. Prompts the user on a one-shot request. Not available on a paired session; use a new attended session. Asynchronous: accepted means queued; do not poll automatically. No standalone fallback.",
        .remoteStatus: "Read the Remote Access state from the running app. Prompts the user on a one-shot request. Not available on a paired session; use a new attended session. Do not call in a loop. No standalone fallback.",
        .diagnosticsRun: "Ask the running app for a sanitized diagnostics snapshot: VPN state, Remote Access state and the enabled flag. Prompts the user on a one-shot request. Not available on a paired session; use a new attended session. Do not call in a loop. No standalone fallback.",
    ]

    private static let automationPairSummary = "Open an authenticated retained channel for unattended VPN automation. MCP-only: there is no CLI command. Prompts the user to open TurtleDiver's LOCAL Settings on this Mac — no alert opens automatically — compare a public fingerprint, and select only the subset of vpn_status, vpn_connect and vpn_disconnect it needs. The fingerprint is not a credential. After this attempt the session never falls back to one-shot requests; remote access and diagnostics are not available, and a refusal or loss fails closed until a fresh explicit automation_pair. No standalone fallback."

    /// The catalog is `AppOperation.allCases`, in declaration order, plus the
    /// one MCP-only pairing tool. The seven control tools and their CLI
    /// operations therefore cannot drift apart.
    static let catalog: [Tool] = AppOperation.allCases.map { operation in
        Tool(
            kind: .operation(operation),
            summary: summaries[operation]
                ?? "Ask the running app to act. Prompts the user. No standalone fallback."
        )
    } + [
        Tool(kind: .automationPair, summary: automationPairSummary),
    ]

    // MARK: - Stdio

    /// The byte-level stream the server reads and writes. Tests inject a fake;
    /// production wraps standard input/output. `read` returns `nil` at EOF and
    /// throws for a fatal read error; `write` throws for an output failure.
    struct Stream {
        let read: () throws -> Data?
        let write: (String) throws -> Void

        static func file(input: FileHandle, output: FileHandle) -> Stream {
            Stream(
                read: {
                    var bytes = [UInt8](repeating: 0, count: 64 * 1024)
                    while true {
                        let count = bytes.withUnsafeMutableBytes {
                            Darwin.read(input.fileDescriptor, $0.baseAddress, $0.count)
                        }
                        if count > 0 { return Data(bytes[0..<count]) }
                        if count == 0 { return nil }
                        if errno == EINTR { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                },
                write: { text in
                    try output.write(contentsOf: Data(text.utf8))
                }
            )
        }
    }

    // MARK: - Session

    /// One client's protocol state: handshake, pairing and the retained client.
    ///
    /// The transport closure (`ask`) is passed per line and never stored. The
    /// retained client is created once per stdio session by `run` and closed
    /// there; a `Session` created directly in a test owns no lifecycle.
    final class Session {
        private enum Phase: Equatable {
            /// No `initialize` request has been answered.
            case uninitialized
            /// `initialize` was answered; `notifications/initialized` is still
            /// outstanding.
            case initialized
            /// Both handshake steps happened; tools may dispatch.
            case ready
        }

        private enum Pairing {
            /// No `automation_pair` attempt yet: one-shot attended requests.
            case none
            /// A retained channel is open. The fingerprint from the pairing
            /// result is never cached: a repeated pair either reports busy or,
            /// after a disconnection, performs a fresh explicit pairing.
            case pending
            /// A pairing was refused, or the retained connection was lost.
            case failed(AppReply.Outcome)
        }

        private let client: MCPControlClient
        private var phase: Phase = .uninitialized
        private var pairing: Pairing = .none

        init(client: MCPControlClient) {
            self.client = client
        }

        /// One NDJSON line in, zero or one response line out.
        ///
        /// `nil` means "no response": an empty line, a notification, or the
        /// `notifications/initialized` handshake. Notifications never call the
        /// app or the retained client.
        func handle(line: String, ask: (AppOperation) -> AppReply) -> String? {
            guard line.utf8.count <= MCPStdioServer.maxRequestBytes else {
                return MCPStdioServer.errorLine(id: NSNull(), code: -32600, message: "request too large")
            }
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            guard let data = trimmed.data(using: .utf8),
                  let raw = try? JSONSerialization.jsonObject(with: data) else {
                return MCPStdioServer.errorLine(id: NSNull(), code: -32700, message: "parse error")
            }
            guard let request = raw as? [String: Any] else {
                return MCPStdioServer.errorLine(id: NSNull(), code: -32600, message: "invalid request")
            }

            let rawID = request["id"]
            let hasID = request.keys.contains("id")
            guard request["jsonrpc"] as? String == "2.0" else {
                return MCPStdioServer.errorLine(id: MCPStdioServer.echoedID(rawID), code: -32600, message: "invalid request")
            }
            guard let method = request["method"] as? String, !method.isEmpty else {
                return MCPStdioServer.errorLine(id: MCPStdioServer.echoedID(rawID), code: -32600, message: "invalid request")
            }
            if hasID, let rawID, !MCPStdioServer.isValidID(rawID) {
                return MCPStdioServer.errorLine(id: NSNull(), code: -32600, message: "invalid request")
            }

            // A notification never acts and never answers. This includes
            // `notifications/initialized` and a `tools/call` sent without an id:
            // an MCP notification is not a request, so it must have no effect.
            if method.hasPrefix("notifications/") {
                if hasID {
                    // A notification method carrying an id is not a notification
                    // at all; refuse it rather than treat it as one.
                    return MCPStdioServer.errorLine(id: rawID ?? NSNull(), code: -32600, message: "invalid request")
                }
                if method == "notifications/initialized",
                   phase == .initialized,
                   MCPStdioServer.validatedParams(request["params"], allowed: ["_meta"]) != nil {
                    phase = .ready
                }
                return nil
            }
            guard hasID else { return nil }
            let id = rawID ?? NSNull()

            switch method {
            case "initialize":
                guard phase == .uninitialized else {
                    return MCPStdioServer.errorLine(id: id, code: -32600, message: "already initialized")
                }
                guard let params = MCPStdioServer.validatedParams(
                    request["params"],
                    allowed: ["protocolVersion", "capabilities", "clientInfo", "_meta"]
                ), MCPStdioServer.validInitializeParams(params) else {
                    return MCPStdioServer.errorLine(id: id, code: -32602, message: "invalid params")
                }
                phase = .initialized
                return MCPStdioServer.encode(MCPStdioServer.successResponse(
                    id: id,
                    result: MCPStdioServer.initializeResult
                ))

            case "ping":
                guard MCPStdioServer.validatedParams(request["params"], allowed: ["_meta"]) != nil else {
                    return MCPStdioServer.errorLine(id: id, code: -32602, message: "invalid params")
                }
                return MCPStdioServer.encode(MCPStdioServer.successResponse(id: id, result: [String: Any]()))

            case "tools/list":
                guard phase == .ready else {
                    return MCPStdioServer.errorLine(id: id, code: -32002, message: "server not initialized")
                }
                guard let params = MCPStdioServer.validatedParams(
                    request["params"],
                    allowed: ["cursor", "_meta"]
                ), MCPStdioServer.validCursor(params) else {
                    return MCPStdioServer.errorLine(id: id, code: -32602, message: "invalid params")
                }
                return MCPStdioServer.encode(MCPStdioServer.successResponse(
                    id: id,
                    result: ["tools": MCPStdioServer.catalog.map(\.jsonObject)]
                ))

            case "tools/call":
                guard phase == .ready else {
                    return MCPStdioServer.errorLine(id: id, code: -32002, message: "server not initialized")
                }
                return toolsCall(id: id, params: request["params"], ask: ask)

            default:
                return MCPStdioServer.errorLine(id: id, code: -32601, message: "method not found")
            }
        }

        // MARK: tools/call

        /// Validates every part of a tool call before either transport is
        /// reached. Unknown params, a missing/non-string name, and `arguments`
        /// that are null, non-object, or non-empty are invalid params; an
        /// unknown tool is a tool error. Neither path calls `ask` or `client`.
        private func toolsCall(
            id: Any,
            params: Any?,
            ask: (AppOperation) -> AppReply
        ) -> String {
            guard let params = MCPStdioServer.validatedParams(
                params,
                allowed: ["name", "arguments", "_meta"]
            ) else {
                return MCPStdioServer.encode(MCPStdioServer.errorResponse(
                    id: id,
                    code: -32602,
                    message: "invalid params"
                ))
            }
            guard let name = params["name"] as? String else {
                return MCPStdioServer.encode(MCPStdioServer.errorResponse(
                    id: id,
                    code: -32602,
                    message: "invalid params"
                ))
            }
            guard let tool = MCPStdioServer.catalog.first(where: { $0.name == name }) else {
                // Fixed text, no echo of the requested name.
                return MCPStdioServer.encode(MCPStdioServer.toolFailure(
                    id: id,
                    message: "unknown tool"
                ))
            }
            guard MCPStdioServer.zeroArguments(params["arguments"]) == true else {
                return MCPStdioServer.encode(MCPStdioServer.errorResponse(
                    id: id,
                    code: -32602,
                    message: "invalid params"
                ))
            }

            switch tool.kind {
            case .automationPair:
                return automationPair(id: id)
            case .operation(let operation):
                return operationCall(id: id, operation: operation, ask: ask)
            }
        }

        /// Opens the retained channel on the first explicit request, or on a
        /// fresh explicit request after a loss. While the existing connection is
        /// alive a repeated request is `busy`: the fingerprint is never cached
        /// and a pending/active grant is never replaced silently. A pending
        /// session whose client has already lost its connection may pair fresh,
        /// because there is no live grant left to preserve.
        private func automationPair(id: Any) -> String {
            switch pairing {
            case .pending:
                if client.isConnected {
                    return busyPairResult(id: id)
                }
                client.close()
                return freshPair(id: id)
            case .failed(_):
                // The old channel is unusable; a deliberate fresh pair may
                // open a new one. Closing first avoids a stale descriptor.
                client.close()
                return freshPair(id: id)
            case .none:
                return freshPair(id: id)
            }
        }

        private func freshPair(id: Any) -> String {
            switch client.pair() {
            case .pending(let fingerprint):
                pairing = .pending
                return pendingPairResult(id: id, fingerprint: fingerprint)
            case .refused(let outcome):
                pairing = .failed(outcome)
                return failedPairResult(id: id, outcome: outcome)
            }
        }

        private func pendingPairResult(id: Any, fingerprint: UUID) -> String {
            let text = "automation_pair pending: open TurtleDiver's LOCAL Settings on this Mac yourself — no alert opens automatically. Compare fingerprint \(fingerprint.uuidString) and select only the subset of vpn_status, vpn_connect and vpn_disconnect you need. The fingerprint is a public comparison value, not a credential; do not send it anywhere or use it to authorize another client."
            let content: [[String: Any]] = [["type": "text", "text": text]]
            let structured: [String: Any] = [
                "ok": true,
                "outcome": "pending",
                "fingerprint": fingerprint.uuidString,
                "availableScopes": ["vpn_status", "vpn_connect", "vpn_disconnect"],
            ]
            let result: [String: Any] = [
                "content": content,
                "structuredContent": structured,
                "isError": false,
            ]
            return MCPStdioServer.encode(MCPStdioServer.successResponse(id: id, result: result))
        }

        private func busyPairResult(id: Any) -> String {
            let text = "automation_pair is already pending or active on this session and its connection is still open. This session will not replace it or repeat the fingerprint. Compare the fingerprint you already received in LOCAL Settings, or close this MCP session and start a new pairing."
            let content: [[String: Any]] = [["type": "text", "text": text]]
            let structured: [String: Any] = ["ok": false, "outcome": "busy"]
            let result: [String: Any] = [
                "content": content,
                "structuredContent": structured,
                "isError": true,
            ]
            return MCPStdioServer.encode(MCPStdioServer.successResponse(id: id, result: result))
        }

        private func failedPairResult(id: Any, outcome: AppReply.Outcome) -> String {
            let text = "automation_pair did not pair: \(outcome.rawValue). This session will not fall back to one-shot requests. A fresh explicit automation_pair may be requested deliberately."
            let content: [[String: Any]] = [["type": "text", "text": text]]
            let structured: [String: Any] = ["ok": false, "outcome": outcome.rawValue]
            let result: [String: Any] = [
                "content": content,
                "structuredContent": structured,
                "isError": true,
            ]
            return MCPStdioServer.encode(MCPStdioServer.successResponse(id: id, result: result))
        }

        /// Before pairing: the one-shot attended transport, for all seven
        /// operations. After pairing: the retained client, only for the three
        /// VPN operations. A legitimate operation refusal or failure on a
        /// healthy retained connection keeps the channel and the server-side
        /// grant; only an actual connection loss or a timeout/fatal outcome
        /// closes it and fails the session closed. No path falls back to Ask.
        private func operationCall(
            id: Any,
            operation: AppOperation,
            ask: (AppOperation) -> AppReply
        ) -> String {
            let reply: AppReply
            switch pairing {
            case .none:
                reply = ask(operation)

            case .pending:
                guard MCPStdioServer.retainedOperations.contains(operation) else {
                    return MCPStdioServer.encode(MCPStdioServer.closedFailure(
                        id: id,
                        message: "paired sessions are limited to vpn_status, vpn_connect and vpn_disconnect; remote access and diagnostics require a new attended session"
                    ))
                }
                // Liveness is advisory and false for both a closed socket and
                // queued data, so do not send: send() verifies identity first
                // and would mislabel a dead channel as untrusted.
                guard client.isConnected else {
                    client.close()
                    pairing = .failed(.unavailable)
                    return MCPStdioServer.encode(MCPStdioServer.closedFailure(
                        id: id,
                        message: "this session's automation channel is no longer usable; call automation_pair explicitly to request a fresh comparison. This session will not fall back to one-shot requests."
                    ))
                }
                reply = client.send(operation)
                if !client.isConnected || MCPStdioServer.isFatal(reply.outcome) {
                    // Only the channel, not a legitimate operation result:
                    // closing here would orphan the server-side grant.
                    client.close()
                    pairing = .failed(reply.outcome)
                }

            case .failed(_):
                return MCPStdioServer.encode(MCPStdioServer.closedFailure(
                    id: id,
                    message: "this session's automation channel failed; call automation_pair to request a fresh comparison"
                ))
            }

            let presentation = ControlPresentation(operation: operation, reply: reply)
            let content: [[String: Any]] = [[
                "type": "text",
                "text": presentation.humanLines.joined(separator: "\n"),
            ]]
            let result: [String: Any] = [
                "content": content,
                "structuredContent": presentation.structuredContent,
                "isError": !presentation.succeeded,
            ]
            return MCPStdioServer.encode(MCPStdioServer.successResponse(id: id, result: result))
        }
    }

    // MARK: - Params and results

    /// `params` may be absent (empty object), but if present it must be an
    /// object whose keys are all in `allowed`. `_meta` is allowed everywhere it
    /// is listed and is never interpreted.
    static func validatedParams(_ raw: Any?, allowed: Set<String>) -> [String: Any]? {
        guard let raw else { return [:] }
        guard let object = raw as? [String: Any] else { return nil }
        guard Set(object.keys).isSubset(of: allowed) else { return nil }
        return object
    }

    static func validInitializeParams(_ params: [String: Any]) -> Bool {
        if let version = params["protocolVersion"], !(version is String) { return false }
        if let capabilities = params["capabilities"], !(capabilities is [String: Any]) { return false }
        if let clientInfo = params["clientInfo"], !(clientInfo is [String: Any]) { return false }
        return true
    }

    static func validCursor(_ params: [String: Any]) -> Bool {
        guard let cursor = params["cursor"] else { return true }
        return cursor is String
    }

    /// Absent is zero args; an empty object is zero args; everything else —
    /// `null`, an array, a string, a number, or an object with entries — is not.
    static func zeroArguments(_ raw: Any?) -> Bool? {
        guard let raw else { return true }
        guard let object = raw as? [String: Any] else { return nil }
        return object.isEmpty
    }

    static var initializeResult: [String: Any] {
        let capabilities: [String: Any] = ["tools": [String: Any]()]
        let serverInfo: [String: Any] = [
            "name": "turtlediver",
            "version": CLIInfo.version,
        ]
        let result: [String: Any] = [
            "protocolVersion": protocolVersion,
            "capabilities": capabilities,
            "serverInfo": serverInfo,
            "instructions": "TurtleDiver control channel. Before automation_pair, every tools/call is a one-shot attended request; each call needs a signed peer and a session grant, and the app prompts the user for all seven operations — including vpn_status, remote_status and diagnostics_run, and even when the answer is unchanged. accepted means an asynchronous request; do not poll automatically, because a one-shot status call prompts again. automation_pair is an MCP-only tool (there is no CLI command); it opens an authenticated retained channel for this MCP session and returns a public comparison fingerprint. Open TurtleDiver's LOCAL Settings on this Mac yourself — no alert opens automatically — compare the fingerprint, and select only the subset of vpn_status, vpn_connect and vpn_disconnect this agent needs. The fingerprint is not a credential. After the first pair attempt this session never falls back to one-shot requests: it may use only those selected VPN scopes, never remote access or diagnostics, and a refusal or channel loss fails closed until a fresh explicit automation_pair. Tools take no arguments.",
        ]
        return result
    }

    static func successResponse(id: Any, result: Any) -> [String: Any] {
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": result]
        return response
    }

    static func toolFailure(id: Any, message: String) -> [String: Any] {
        let content: [[String: Any]] = [["type": "text", "text": message]]
        let result: [String: Any] = ["content": content, "isError": true]
        return successResponse(id: id, result: result)
    }

    static func closedFailure(id: Any, message: String) -> [String: Any] {
        let content: [[String: Any]] = [["type": "text", "text": message]]
        let structured: [String: Any] = ["ok": false, "outcome": "unavailable"]
        let result: [String: Any] = [
            "content": content,
            "structuredContent": structured,
            "isError": true,
        ]
        return successResponse(id: id, result: result)
    }

    static func errorResponse(id: Any, code: Int, message: String) -> [String: Any] {
        let error: [String: Any] = ["code": code, "message": message]
        let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "error": error]
        return response
    }

    /// The encoded one-line form of an error response, for the session.
    static func errorLine(id: Any, code: Int, message: String) -> String {
        encode(errorResponse(id: id, code: code, message: message))
    }

    // MARK: - JSON-RPC id

    /// A valid id is a string or an integer number. This deliberately rejects
    /// null, booleans and fractional numbers: a caller that cannot name its
    /// request unambiguously does not get to have it executed.
    static func isValidID(_ value: Any) -> Bool {
        if value is String { return true }
        guard let number = value as? NSNumber else { return false }
        guard CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID() else { return false }
        let double = number.doubleValue
        return double.isFinite && double == double.rounded(.towardZero)
    }

    /// Echo a valid id in an error response; anything else becomes JSON null.
    static func echoedID(_ value: Any?) -> Any {
        guard let value, isValidID(value) else { return NSNull() }
        return value
    }

    /// Deterministic one-line JSON. A value this tool builds is always
    /// encodable; the fallback is fixed text rather than a value derived from
    /// the request.
    static func encode(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"error":{"code":-32603,"message":"internal error"},"id":null,"jsonrpc":"2.0"}"#
        }
        return text
    }

    // MARK: - The loop

    /// Serve until EOF. One retained client is created for this stdio session
    /// and closed on every exit path: EOF, a read failure, or an output
    /// failure. A truncated or malformed line never acts.
    static func run(
        ask: (AppOperation) -> AppReply,
        makeClient: () -> MCPControlClient = { AppControlMCPClient() },
        input: FileHandle = .standardInput,
        output: FileHandle = .standardOutput
    ) -> CLIExitCode {
        run(
            ask: ask,
            makeClient: makeClient,
            stream: Stream.file(input: input, output: output)
        )
    }

    /// The testable form of `run`. `makeClient` is called exactly once per
    /// session; `ask` is the pre-pair one-shot transport.
    static func run(
        ask: (AppOperation) -> AppReply,
        makeClient: () -> MCPControlClient = { AppControlMCPClient() },
        stream: Stream
    ) -> CLIExitCode {
        let client = makeClient()
        defer { client.close() }
        let session = Session(client: client)

        var buffer = Data()
        var overflow = false

        func emit(_ text: String) throws {
            try stream.write(text + "\n")
        }

        func writeError(_ code: Int, _ message: String) throws {
            try emit(encode(errorResponse(id: NSNull(), code: code, message: message)))
        }

        func completeLine() throws {
            if overflow {
                overflow = false
                buffer.removeAll(keepingCapacity: true)
                try writeError(-32600, "request too large")
                return
            }
            guard !buffer.isEmpty else { return }
            let data = buffer
            buffer.removeAll(keepingCapacity: true)
            guard let line = String(data: data, encoding: .utf8) else {
                try writeError(-32700, "parse error")
                return
            }
            if let response = session.handle(line: line, ask: ask) {
                try emit(response)
            }
        }

        while true {
            let chunk: Data?
            do {
                chunk = try stream.read()
            } catch {
                return .failure
            }
            guard let chunk, !chunk.isEmpty else { break }

            for byte in chunk {
                if byte == 0x0A {
                    do {
                        try completeLine()
                    } catch {
                        return .failure
                    }
                } else if overflow {
                    continue
                } else if buffer.count < maxRequestBytes {
                    buffer.append(byte)
                } else {
                    overflow = true
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        }

        do {
            if overflow {
                try writeError(-32600, "request too large")
            } else if !buffer.isEmpty {
                // A line that never saw its newline is truncated. Never hand a
                // prefix of a tool call to the session: acting on it would
                // execute a request the client had not finished writing.
                buffer.removeAll(keepingCapacity: true)
                try writeError(-32700, "parse error")
            }
        } catch {
            return .failure
        }
        return .ok
    }
}
