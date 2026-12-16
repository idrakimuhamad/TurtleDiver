// Tests/AutomationSmoke/main.swift — signed transport smoke fixture.
// Not a SwiftPM test and not in Package.swift. Compile once with the unmodified
// VPNConnect/System/AppControl.swift, copy, and sign three run-UUID-derived
// test-only identities. Two modes only: `server` and `client`. There are no path
// arguments; both ends derive the same short private socket path from
// SMOKE_RUN_UUID.
//
// Runner recipe (permitted runner only; the implementer does not execute it):
//
//   set -eu
//   IDENTITY='Apple Development: <name> (<TEAM>)'
//   U="$(uuidgen)"; H="$(printf %s "$U" | tr -d '-' | tr 'A-F' 'a-f' | cut -c1-16)"
//   D="$(mktemp -d "${TMPDIR:-/tmp}/smk-bin.XXXXXX")"
//   swiftc -O -o "$D/app" Tests/AutomationSmoke/main.swift VPNConnect/System/AppControl.swift
//   for n in server:smokeserver client:smokeclient wrong:smokewrong; do
//     cp "$D/app" "$D/${n%%:*}"; codesign --force --sign "$IDENTITY" --timestamp=none \
//       --identifier "${n#*:}-$H" "$D/${n%%:*}"; done
//   export SMOKE_RUN_UUID="$U"; "$D/server" server & S=$!
//   "$D/wrong" client; "$D/client" client; wait "$S"
//   "$D/wrong" server & W=$!
//   SMOKE_EXPECT=untrusted "$D/client" client; wait "$W"
//
// Wrong-id peer sends without verifying; the real server must answer
// .notAllowed and never read or reply. Wrong-id server: the real client must
// answer .notAllowed and send nothing. Exit 0 = all ok; unsigned/ad-hoc fails
// closed. Only AppControlPeer.verify, AppControlIdentity.policy,
// AppControlSocket, AppControlWire and AppReply are used: no production
// server/client, standardURL, Settings, Keychain, or real app.

import Darwin
import Dispatch
import Foundation
import Security

func fail(_ m: String) -> Never { print("FAIL \(m)"); exit(1) }
func ok(_ m: String) { print("ok   \(m)") }

func ownIdentity() -> (identifier: String, team: String) {
    var code: SecCode?; var staticCode: SecStaticCode?; var information: CFDictionary?
    guard SecCodeCopySelf([], &code) == errSecSuccess, let code,
          SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode,
          SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation),
                                        &information) == errSecSuccess,
          let dictionary = information as? [String: Any],
          let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String,
          let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String,
          AppControlIdentity.isTeamIdentifier(team) else {
        fail("not signed by the approved Apple Development identity")
    }
    return (identifier, team)
}

let arguments = CommandLine.arguments
guard arguments.count == 2, arguments[1] == "server" || arguments[1] == "client" else {
    print("usage: fixture server|client"); exit(2)
}
guard let raw = ProcessInfo.processInfo.environment["SMOKE_RUN_UUID"], let uuid = UUID(uuidString: raw) else {
    fail("SMOKE_RUN_UUID must be the UUID from the recipe")
}
let hex = uuid.uuidString.replacingOccurrences(of: "-", with: "").lowercased()
let suffix = String(hex.prefix(16))
let (clientID, serverID, wrongID) = ("smokeclient-\(suffix)", "smokeserver-\(suffix)", "smokewrong-\(suffix)")
guard [clientID, serverID, wrongID].allSatisfy(AppControlIdentity.isIdentifier) else { fail("invalid derived ids") }
let own = ownIdentity()
guard [clientID, serverID, wrongID].contains(own.identifier) else { fail("not this run's identity") }
let path = FileManager.default.temporaryDirectory
    .appendingPathComponent("smk-\(String(hex.prefix(8)))", isDirectory: true)
    .appendingPathComponent("s").path
guard AppControlSocket.isValidPath(path) else { fail("derived socket path too long") }

func newSocket() -> Int32 {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0, AppControlSocket.configure(descriptor: fd) else { fail("socket unavailable") }
    return fd
}

func connectBounded(_ path: String) -> Int32 {
    let deadline = AppControlSocket.deadline(after: 3)
    while DispatchTime.now() < deadline {
        let fd = newSocket()
        switch AppControlSocket.connect(fd: fd, path: path, timeout: 1) {
        case .connected: return fd
        case .timedOut: close(fd)
        case .failed(let code):
            close(fd)
            if code != ENOENT && code != ECONNREFUSED { fail("connect errno \(code)") }
        }
        usleep(50_000)
    }
    fail("server did not listen within 3s")
}

func acceptBounded(_ listener: Int32, _ seconds: TimeInterval) -> Int32? {
    let deadline = AppControlSocket.deadline(after: seconds)
    while DispatchTime.now() < deadline {
        guard AppControlSocket.wait(fd: listener, events: Int16(POLLIN), deadline: deadline) else { return nil }
        let peer = accept(listener, nil, nil)
        if peer >= 0 {
            guard AppControlSocket.configure(descriptor: peer) else { close(peer); return nil }
            return peer
        }
        if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { return nil }
    }
    return nil
}

func runServer(own: String, team: String, path: String) -> Int32 {
    guard own == serverID || own == wrongID else { fail("server mode signed as client") }
    guard (try? AppControlSocket.prepareDirectory(containing: URL(fileURLWithPath: path))) != nil else {
        fail("private socket directory")
    }
    guard let bound = try? AppControlSocket.bindListening(path: path) else { fail("bind") }
    defer { close(bound.fd); AppControlSocket.unlinkIfMatching(path: path, identity: bound.identity) }

    if own == wrongID {
        guard let peer = acceptBounded(bound.fd, 12) else { fail("wrong server: accept") }
        defer { close(peer) }
        guard case .failure(.closed) = AppControlSocket.readLine(
            fd: peer, limit: AppControlProtocol.requestLineLimit,
            deadline: AppControlSocket.deadline(after: 4)
        ) else { fail("wrong server: client did not close without a frame") }
        ok("wrong server: client sent no frame")
        return 0
    }

    guard let policy = AppControlIdentity.policy(teamIdentifier: team, identifiers: [clientID]) else { fail("policy") }
    var served = 0, rejected = 0
    for _ in 0..<2 {
        guard let peer = acceptBounded(bound.fd, 12) else { fail("server: accept") }
        switch AppControlPeer.verify(fd: peer, policy: policy) {
        case .failure(.notAllowed):
            rejected += 1; ok("server: wrong-id peer rejected with .notAllowed"); close(peer)
        case .success(let id) where id == clientID:
            guard case .success(let request) = AppControlSocket.readLine(
                fd: peer, limit: AppControlProtocol.requestLineLimit,
                deadline: AppControlSocket.deadline(after: AppControlProtocol.handshakeBudget)
            ), case .success(.vpnStatus) = AppControlWire.decodeRequest(request) else {
                fail("server: expected one bounded vpn_status request")
            }
            guard AppControlSocket.writeLine(AppReply(.status, vpn: .connected), fd: peer,
                                             timeout: AppControlProtocol.writeTimeout) else {
                fail("server: reply write failed")
            }
            served += 1; ok("server: verified client + vpn_status reply"); close(peer)
        case .success(let id): fail("server: unexpected peer \(id)")
        case .failure(let f): fail("server: verify \(f)")
        }
    }
    guard served == 1, rejected == 1 else { fail("server: served \(served), rejected \(rejected)") }
    print("PASS server"); return 0
}

func runClient(own: String, team: String, path: String) -> Int32 {
    guard own == clientID || own == wrongID else { fail("client mode signed as server") }
    guard let policy = AppControlIdentity.policy(teamIdentifier: team, identifiers: [serverID]) else { fail("policy") }
    let fd = connectBounded(path)
    defer { close(fd) }

    if own == clientID {
        let verdict = AppControlPeer.verify(fd: fd, policy: policy)
        if ProcessInfo.processInfo.environment["SMOKE_EXPECT"] == "untrusted" {
            guard case .failure(.notAllowed) = verdict else {
                fail("client: wrong server was not rejected with .notAllowed")
            }
            ok("client: wrong-id server rejected with .notAllowed; nothing sent")
            return 0
        }
        guard case .success(let id) = verdict, id == serverID else { fail("client: good server not verified") }
        guard let request = AppControlWire.encodeRequest(.vpnStatus),
              AppControlSocket.sendAll(fd: fd, bytes: [UInt8](request),
                                       deadline: AppControlSocket.deadline(after: AppControlProtocol.writeTimeout)),
              case .success(let line) = AppControlSocket.readLine(
                  fd: fd, limit: AppControlProtocol.replyLineLimit,
                  deadline: AppControlSocket.deadline(after: AppControlProtocol.responseBudget)),
              case .success(let reply) = AppControlWire.decodeReply(line),
              reply == AppReply(.status, vpn: .connected) else {
            fail("client: bounded vpn_status roundtrip failed")
        }
        ok("client: mutual verify + bounded vpn_status roundtrip")
        return 0
    }

    // Deliberately mis-signed peer: do not verify, ask anyway, expect silence
    // followed by a close. A reply or a timeout is a failure.
    guard let request = AppControlWire.encodeRequest(.vpnStatus) else { fail("encode") }
    _ = AppControlSocket.sendAll(fd: fd, bytes: [UInt8](request),
                                 deadline: AppControlSocket.deadline(after: AppControlProtocol.writeTimeout))
    switch AppControlSocket.readLine(fd: fd, limit: AppControlProtocol.replyLineLimit,
                                     deadline: AppControlSocket.deadline(after: 4)) {
    case .failure(.closed): ok("client: wrong-id peer received no reply")
    case .failure(.timedOut): fail("client: silence is not a refusal")
    case .success: fail("client: wrong-id peer received a reply")
    case .failure(let f): fail("client: read \(f)")
    }
    return 0
}

exit(arguments[1] == "server"
    ? runServer(own: own.identifier, team: own.team, path: path)
    : runClient(own: own.identifier, team: own.team, path: path))
