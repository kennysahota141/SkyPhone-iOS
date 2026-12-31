#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
src=Examples/CellUseDemo
# Compile the real monitor, then substitute only its snapshots for deterministic tests.
sed '/^struct CellularStartupView/,$d' "$src/CellularStartup.swift" > "$tmp/path.swift"
swiftc -swift-version 6 -typecheck "$tmp/path.swift"
sed '/^        static func sample()/,/^        }$/c\
        @MainActor static func sample() async -> Self { await Task.yield(); return Fixture.path }
' "$tmp/path.swift" > "$tmp/tests.swift"
cat >> "$tmp/tests.swift" <<'SWIFT'
@main @MainActor final class Fixture {
    static var path = CellularStartup.Path.unknown
    enum Phase { case active, background }
    enum Status { case connected, disconnected }
    enum GlideReconnectError: Error { case tunnel, unavailable, pairing }
    enum DiscoveryIssue: Error { case verificationFailed, verificationRejected, noResponse }
    enum Failure { case peerAuthenticationFailed, pairingRejected, needsPairing, corruptPairingRecord
        case developerImageUnavailable, developerImageIncompatible, developerModeDisabled
        case deviceLocked, localNetworkDenied, secureConnectionFailed }
    enum Recovery { case none, vpn, verification }
    var recovery = Recovery.verification, lastFailure: Failure?, verified: String? = "timeout"
    var hasPhone = true, sawGuide = true, sharingGuide = false, vpnFails = false, vpnStarts = 0
    var vpnChoice: Fixture { self }
    func confirm() async -> Bool { true }
    func clearSessionMessage() {}
    func verification(for id: String) async -> (Int, String)? { verified.map { (1, $0) } }
    func connectLocalVPN(confirmSwitch: @MainActor () async -> Bool) async throws {
        vpnStarts += 1
        if vpnFails { throw GlideReconnectError.tunnel }
    }
    var phase = Phase.active, status = Status.connected
    var cellularStep: CellularStartup? = .pause
    var cellularMessage = "", problem = ""
    var restoreFailed = false
    var reconnect: Task<Void,Never>?
    var model: Fixture { self }
    var live: Fixture { self }
    var account: Fixture { self }
    var localConnection: Fixture { self }
    var closing = false, active = false, discoveryActive = false, hasSession = false
    var checkingAccess = false, busy = false, signedIn = true, skydiveAccessDenied = false
    var needsAccessDecision = false, needsInitialCheck = false, backgrounded = false
    var readyToStream = false, fail = false
    var opens = 0, starts = 0
    func stop() async { hasSession = false; readyToStream = false }
    func restorePhone() async throws {
        opens += 1
        if fail { throw GlideReconnectError.tunnel }
        hasSession = true
        readyToStream = true
    }
    var reusable = false
    func allowCellularRestart() { reusable = true }
    func checkVPNReachability() {}
    func usage() async {}
    func start(_ model:Fixture,_ account:Fixture,meter:Task<Void,Never>,tappedAt:Double) { starts += 1 }
SWIFT
sed -n '/^    private func cancelCellularStartup()/,/^    private func startSession(/{ /private func startSession(/!p; }' "$src/GlideHome.swift" >> "$tmp/tests.swift"
cat >> "$tmp/tests.swift" <<'SWIFT'
    func tap(_ value: CellularStartup.Path) async {
        Fixture.path = value
        continueCellularStartup()
        await reconnect?.value
    }
    static func main() async {
        typealias Path = CellularStartup.Path
        precondition(Path(wifi:true,cellular:true) == .wifi)
        precondition(Path(wifi:false,cellular:true) == .cellular)
        precondition(Path(wifi:false,cellular:false) == .offline)
        precondition(Path(wifi:nil,cellular:true) == .unknown)
        for status in ["transport","timeout","unreachable"] { precondition(CellularStartup.eligible(status)) }
        for status in ["rejected","failed","succeeded","started",nil] { precondition(!CellularStartup.eligible(status)) }
        let ok = Fixture()
        await ok.tap(.cellular)
        precondition(ok.cellularMessage.contains("Airplane Mode") && ok.cellularMessage.contains("Cellular Data"))
        await ok.tap(.unknown)
        precondition(ok.opens == 0)
        await ok.tap(.offline)
        precondition(ok.opens == 1 && ok.starts == 0 && ok.cellularStep == .resume)
        await ok.tap(.offline)
        precondition(ok.starts == 0 && ok.cellularMessage.contains("Start sharing"))
        await ok.tap(.cellular)
        await ok.tap(.cellular)
        precondition(ok.reusable && ok.starts == 1 && ok.cellularStep == nil)
        let wifi = Fixture()
        await wifi.tap(.wifi)
        await wifi.tap(.wifi)
        precondition(!wifi.reusable && wifi.starts == 1)
        for reason in ["stale","denied","vpn","cancel","duringCheck","failed"] {
            let f = Fixture()
            f.fail = reason == "failed"
            await f.tap(.offline)
            switch reason {
            case "stale": f.readyToStream = false
            case "denied": f.skydiveAccessDenied = true
            case "vpn": f.status = .disconnected
            case "cancel":
                f.cancelCellularStartup()
                precondition(f.problem.contains("turn off Airplane Mode") && f.problem.contains("Cellular Data back on"))
            case "duringCheck": f.continueCellularStartup(); f.cancelCellularStartup()
            default: break
            }
            await f.reconnect?.value
            await f.tap(.cellular)
            precondition(f.starts == 0 && !f.hasSession && f.cellularStep == nil, reason)
            if reason == "stale" { precondition(f.restoreFailed) }
        }
        // Offered only on cellular, and only when the phone was not reached.
        UserDefaults.standard.set("phone",forKey:"glide.lastPhone")
        defer { UserDefaults.standard.removeObject(forKey:"glide.lastPhone") }
        func offered(_ error: Error, _ path: Path = .cellular, _ edit: (Fixture) -> Void = { _ in }) async -> Bool {
            let f = Fixture()
            Fixture.path = path
            edit(f)
            return await f.offersCellularStart(after:error)
        }
        for error in [DiscoveryIssue.noResponse, DiscoveryIssue.verificationFailed, GlideReconnectError.unavailable] as [Error] {
            let cellular = await offered(error), onWiFi = await offered(error,.wifi)
            let away = await offered(error,.cellular) { $0.phase = .background }
            precondition(cellular && !onWiFi && !away)
        }
        for error in [DiscoveryIssue.verificationRejected, GlideReconnectError.pairing, GlideReconnectError.tunnel] as [Error] {
            let shown = await offered(error)
            precondition(!shown)
        }
        let locked = await offered(GlideReconnectError.unavailable,.cellular) { $0.lastFailure = .deviceLocked }
        let refused = await offered(DiscoveryIssue.verificationFailed,.cellular) { $0.verified = "failed" }
        precondition(!locked && !refused)
        // The button prepares the VPN, then the same steps start one session.
        let direct = Fixture()
        direct.cellularStep = nil
        direct.startOnCellular()
        await direct.reconnect?.value
        precondition(direct.cellularStep == .pause && direct.vpnStarts == 1 && direct.recovery == .none && direct.starts == 0)
        await direct.tap(.offline)
        await direct.tap(.cellular)
        precondition(direct.starts == 1 && direct.reusable)
        let noVPN = Fixture()
        noVPN.cellularStep = nil
        noVPN.vpnFails = true
        noVPN.startOnCellular()
        await noVPN.reconnect?.value
        precondition(noVPN.cellularStep == nil && noVPN.recovery == .vpn)
        for block in ["signedOut","guide","noPhone"] {
            let f = Fixture()
            f.cellularStep = nil
            if block == "signedOut" { f.signedIn = false }
            if block == "guide" { f.sawGuide = false }
            if block == "noPhone" { f.hasPhone = false }
            f.startOnCellular()
            await f.reconnect?.value
            precondition(f.vpnStarts == 0 && f.cellularStep == nil && f.sharingGuide == (block == "guide"),block)
        }
        print("Cellular startup passed: path selection, retry eligibility, offline control, explicit voice, cancellation, failure and stale-state guards.")
    }
}
SWIFT
swiftc -swift-version 6 -parse-as-library "$tmp/tests.swift" -o "$tmp/tests"
"$tmp/tests"
