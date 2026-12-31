import XCTest
@testable import ElinkAIBridge

final class BridgeAccessTests: XCTestCase {
    func testStatusIsLimitedToThisMacTheDeviceAndAllowedAddresses() {
        func can(_ peer: String, _ host: String = "192.0.2.5:8766", allowed: [String] = []) -> Bool {
            BridgeAccess.canReadStatus(peer, deviceHost: host, allowed: allowed)
        }
        for peer in ["127.0.0.1", "::1"] { XCTAssertTrue(can(peer, "")) }
        for host in ["192.0.2.5:8766", "192.0.2.5", "http://192.0.2.5:8766/"] { XCTAssertTrue(can("192.0.2.5", host), host) }
        XCTAssertTrue(can("2001:db8::5", "[2001:db8::5]:8766"))
        XCTAssertFalse(can("192.0.2.5", ""), "关闭设备连接后不再放行")
        for peer in ["192.0.2.50", "192.0.2.6", "unknown", ""] { XCTAssertFalse(can(peer), peer) }
        XCTAssertFalse(can("", ""))
        XCTAssertTrue(can("192.0.2.6", allowed: ["192.0.2.6"]))
        XCTAssertFalse(can("", allowed: [""]))
    }

    func testLimitedRouteDoesNotRunForOtherAddresses() {
        var ran = 0
        let route = BridgeAccess.limit(BridgeAccess.isLocal) { _ in ran += 1; return .json(Data()) }
        func status(_ peer: String) -> Int {
            route(HTTPRequest(method: "POST", path: "/v1/event", query: [:], headers: [:], body: Data(), peer: peer)).status
        }
        XCTAssertEqual(status("192.0.2.5"), 403)
        XCTAssertEqual(ran, 0)
        XCTAssertEqual(status("127.0.0.1"), 200)
        XCTAssertEqual(ran, 1)
    }

    func testUnknownPollIsOnlyRemembered() {
        let keys = ["elink_device_host", "elink_device_last_seen", "elink_device_connection_enabled"]
        let saved = keys.map { UserDefaults.standard.object(forKey: $0) }
        defer { for (key, value) in zip(keys, saved) { UserDefaults.standard.set(value, forKey: key) } }
        DeviceClient.isEnabled = true
        DeviceClient.host = ""
        DeviceClient.lastSeenIP = ""
        DeviceClient.recordUnknownPoll(ip: "192.0.2.9")
        XCTAssertEqual(DeviceClient.lastSeenIP, "192.0.2.9")
        XCTAssertEqual(DeviceClient.host, "", "确认是 elink-agent 之前不配对")
        XCTAssertFalse(DeviceClient.deviceStillReachesBridge)
        DeviceClient.host = "192.0.2.9:8766"
        XCTAssertTrue(DeviceClient.deviceStillReachesBridge, "设备能读到这台 Mac 时不改它的桥接地址")
        DeviceClient.recordDevicePoll(ip: "192.0.2.5")
        DeviceClient.recordUnknownPoll(ip: "192.0.2.9")
        XCTAssertEqual(DeviceClient.lastSeenIP, "192.0.2.5", "设备正常时不理会别的地址")
    }

    func testPairingKeepsTheConfiguredPort() {
        func candidates(_ ip: String, _ host: String) -> [String] {
            DeviceClient.pairingCandidates(lastSeenIP: ip, host: host)
        }
        XCTAssertEqual(candidates("192.0.2.9", "epaper.local:9000"), ["192.0.2.9:9000", "epaper.local:9000"])
        XCTAssertEqual(candidates("192.0.2.9", ""), ["192.0.2.9:8766"])
        XCTAssertEqual(candidates("192.0.2.9", "http://192.0.2.9:8766/"), ["192.0.2.9:8766"])
        XCTAssertEqual(candidates("2001:db8::9", ""), ["[2001:db8::9]:8766"])
        XCTAssertEqual(candidates("", ""), [])
    }
}
