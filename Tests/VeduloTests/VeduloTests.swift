import XCTest
@testable import Vedulo

/// The mobile contract (sdk/contract/mobile.json, copied into Resources): the same calls must make the same request.
let golden: [String: Any] = {
    let url = Bundle.module.url(forResource: "mobile", withExtension: "json")!
    return try! JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
}()

/// The product's names before it was Vedulo (decision 0092), in pieces so this file does not hold them.
let oldNames = ["\\b" + "h" + "z\\b", "h" + "z_", "hu" + "balz"].joined(separator: "|")

final class FakeTransport: VeduloTransport {
    var answers: [VeduloResponse]
    private(set) var requests: [URLRequest] = []
    private let lock = NSLock()
    init(_ answers: [VeduloResponse] = []) { self.answers = answers }

    func send(_ request: URLRequest, completion: @escaping @Sendable (VeduloResponse) -> Void) {
        lock.lock()
        requests.append(request)
        let answer = answers.isEmpty ? VeduloResponse(status: 202) : answers.removeFirst()
        lock.unlock()
        DispatchQueue.global().async { completion(answer) }
    }

    var bodies: [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return requests.map { try! JSONSerialization.jsonObject(with: $0.httpBody!) as! [String: Any] }
    }
}

final class VeduloTests: XCTestCase {
    var counter = 0

    func make(storage: VeduloStorage = VeduloMemoryStorage(), transport: VeduloTransport = FakeTransport(), host: URL? = nil,
              lifecycle: Bool = false, version: String = "3.2.0", flushAt: Int = 100, maxQueue: Int = 1000,
              ids: [String]? = nil) -> Vedulo {
        var config = Vedulo.Configuration(key: golden["key"] as! String, host: host ?? URL(string: golden["host"] as! String)!, trackLifecycle: lifecycle)
        config.appVersion = version
        config.flushAt = flushAt
        config.maxQueue = maxQueue
        var list = ids ?? []
        let now = ISO8601DateFormatter.withFractions.date(from: golden["now"] as! String)!
        return Vedulo(config, platform: golden["platform"] as! String, context: golden["context"] as! [String: String],
                      storage: storage, transport: transport, now: { now },
                      newId: { [unowned self] in
                          if !list.isEmpty { return list.removeFirst() }
                          self.counter += 1
                          return "id-\(self.counter)"
                      }, observeSystem: false)
    }

    func flush(_ v: Vedulo) {
        let done = expectation(description: "flush")
        v.flush { done.fulfill() }
        wait(for: [done], timeout: 10)
    }

    func run(_ calls: [[String: Any]], on v: Vedulo) {
        for c in calls {
            switch c["call"] as! String {
            case "screen": v.screen(c["name"] as! String, properties: c["properties"] as? [String: Any])
            case "track": v.track(c["event"] as! String, properties: c["properties"] as? [String: Any], revenue: c["revenue"] as? Double)
            case "identify": v.identify(c["user_id"] as! String, traits: c["traits"] as? [String: Any])
            case "group": v.group(c["group_id"] as! String, traits: c["traits"] as? [String: Any])
            case "reset": v.reset()
            case "flush": flush(v)
            default: XCTFail("unknown call \(c)")
            }
        }
    }

    // MARK: The contract, over real HTTP to a local mock

    func testContractOverHTTP() throws {
        let server = try MockServer()
        let v = make(transport: VeduloURLSessionTransport(), host: server.url, ids: golden["ids"] as? [String])
        run(golden["calls"] as! [[String: Any]], on: v)

        let request = golden["request"] as! [String: Any]
        let headers = request["headers"] as! [String: String]
        XCTAssertEqual(server.received.count, 1)
        let got = server.received[0]
        XCTAssertEqual(got.method, request["method"] as? String)
        XCTAssertEqual(got.path, URL(string: request["url"] as! String)!.path)
        XCTAssertEqual(got.headers["authorization"], headers["authorization"])
        XCTAssertEqual(got.headers["content-type"], headers["content-type"])
        let body = try JSONSerialization.jsonObject(with: got.body) as! NSDictionary
        XCTAssertEqual(body, request["body"] as! NSDictionary, "\(body)")
        XCTAssertTrue(v.queued.isEmpty)
    }

    func testRequestGoesToTheGoldenURL() {
        let t = FakeTransport()
        let v = make(transport: t)
        v.track("x")
        flush(v)
        XCTAssertEqual(t.requests.first?.url?.absoluteString, (golden["request"] as! [String: Any])["url"] as? String)
    }

    func testAFailedBatchIsSentAgainWithTheSameIds() throws {
        let server = try MockServer(answers: [503, 202])
        let v = make(transport: VeduloURLSessionTransport(), host: server.url)
        v.track("a")
        v.track("b")
        flush(v)
        XCTAssertEqual(v.queued.count, 2)
        flush(v)
        XCTAssertTrue(v.queued.isEmpty)
        XCTAssertEqual(server.received.count, 2)
        let events = server.received.map { (try! JSONSerialization.jsonObject(with: $0.body) as! [String: Any])["events"] as! NSArray }
        XCTAssertEqual(events[0], events[1])
    }

    func testNetworkFailureKeepsEverythingAndRefusalDropsIt() {
        let t = FakeTransport([VeduloResponse(status: nil), VeduloResponse(status: 429, retryAfter: 1), VeduloResponse(status: 400)])
        let v = make(transport: t)
        v.track("a")
        flush(v)
        XCTAssertEqual(v.queued.count, 1, "offline: kept")
        flush(v)
        XCTAssertEqual(v.queued.count, 1, "429: kept")
        flush(v)
        XCTAssertEqual(v.queued.count, 0, "400: the server will not change its mind")
    }

    func testTheQueueSurvivesARestart() {
        let storage = VeduloMemoryStorage()
        let offline = make(storage: storage, transport: FakeTransport(Array(repeating: VeduloResponse(status: nil), count: 5)))
        offline.track("a")
        offline.track("b")
        flush(offline)
        offline.settle()
        let anon = offline.anonymousID

        let t = FakeTransport()
        let next = make(storage: storage, transport: t)
        XCTAssertEqual(next.queued.map { $0["event"] as! String }, ["a", "b"])
        XCTAssertEqual(next.anonymousID, anon, "the same device stays the same person")
        flush(next)
        XCTAssertEqual((t.bodies.first?["events"] as? [[String: Any]])?.count, 2)
        XCTAssertTrue(next.queued.isEmpty)
    }

    func testBatchesSendOnTheirOwnAndHoldAtMost500() {
        let t = FakeTransport()
        let v = make(transport: t, flushAt: 3)
        v.track("a"); v.track("b"); v.track("c")
        flush(v)
        XCTAssertEqual(t.bodies.count, 1)
        XCTAssertEqual((t.bodies[0]["events"] as! [Any]).count, 3)

        let t2 = FakeTransport()
        let big = make(transport: t2, flushAt: 5000, maxQueue: 5000)
        for i in 0..<1200 { big.track("e\(i)") }
        flush(big)
        XCTAssertEqual(t2.bodies.map { ($0["events"] as! [Any]).count }, [500, 500, 200])
    }

    func testAFullQueueDropsTheOldest() {
        let v = make(maxQueue: 3)
        for e in ["a", "b", "c", "d", "e"] { v.track(e) }
        XCTAssertEqual(v.queued.map { $0["event"] as! String }, ["c", "d", "e"])
    }

    func testResetStartsAFreshPerson() {
        let storage = VeduloMemoryStorage()
        let v = make(storage: storage)
        v.identify("user-1")
        v.group("acme")
        let before = v.anonymousID
        v.reset()
        v.track("after")
        let last = v.queued.last!
        XCTAssertNil(last["user_id"])
        XCTAssertNil(last["group_id"])
        XCTAssertNotEqual(last["anonymous_id"] as? String, before)
        XCTAssertNil(storage.get("vedulo_user"))
        XCTAssertEqual(storage.get("vedulo_anon"), last["anonymous_id"] as? String)
    }

    func testOptOutIsRemembered() {
        let storage = VeduloMemoryStorage()
        let v = make(storage: storage)
        v.track("a")
        v.optOut()
        v.track("b")
        XCTAssertTrue(v.queued.isEmpty)
        let next = make(storage: storage)
        next.track("c")
        XCTAssertTrue(next.queued.isEmpty)
        next.optIn()
        next.track("d")
        XCTAssertEqual(next.queued.count, 1)
    }

    func testLifecycleEventsOnlyWhenAsked() {
        XCTAssertTrue(make().queued.isEmpty, "off by default")

        let storage = VeduloMemoryStorage()
        // Offline, so what going to the background sends stays to be looked at.
        let first = make(storage: storage, transport: FakeTransport(Array(repeating: VeduloResponse(status: nil), count: 3)), lifecycle: true, version: "1.0")
        XCTAssertEqual(first.queued.map { $0["event"] as! String }, ["app_installed", "app_opened"])
        XCTAssertEqual(first.queued[1]["properties"] as? NSDictionary, ["version": "1.0", "from_background": false])
        first.didEnterBackground()
        first.willEnterForeground()
        let names = first.queued.map { $0["event"] as! String }
        XCTAssertEqual(Array(names.suffix(2)), ["app_backgrounded", "app_opened"])
        XCTAssertEqual(first.queued.last?["properties"] as? NSDictionary, ["version": "1.0", "from_background": true])

        first.settle()
        storage.remove("vedulo_queue")
        let again = make(storage: storage, lifecycle: true, version: "1.0")
        XCTAssertEqual(again.queued.map { $0["event"] as! String }, ["app_opened"])
        again.settle()
        storage.remove("vedulo_queue")
        let updated = make(storage: storage, lifecycle: true, version: "1.1")
        XCTAssertEqual(updated.queued.map { $0["event"] as! String }, ["app_updated", "app_opened"])
        XCTAssertEqual(updated.queued[0]["properties"] as? NSDictionary, ["version": "1.1", "previous_version": "1.0"])
    }

    func testAnAppThatAlreadyHadTheSDKIsNotANewInstall() {
        let storage = VeduloMemoryStorage()
        _ = make(storage: storage) // used before lifecycle was turned on
        XCTAssertEqual(make(storage: storage, lifecycle: true).queued.map { $0["event"] as! String }, ["app_opened"])
    }

    func testGoingToTheBackgroundSendsWhatWaits() {
        let t = FakeTransport()
        let v = make(transport: t)
        v.track("a")
        let done = expectation(description: "background")
        v.didEnterBackground { done.fulfill() }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(t.requests.count, 1)
        XCTAssertTrue(v.queued.isEmpty)
    }

    func testPropertiesBecomeJSONOrAreLeftOut() {
        let date = Date(timeIntervalSince1970: 0)
        XCTAssertEqual(Vedulo.clean(["at": date, "link": URL(string: "https://a.b/c")!]) as NSDictionary?,
                       ["at": "1970-01-01T00:00:00.000Z", "link": "https://a.b/c"])
        XCTAssertNil(Vedulo.clean(["bad": NSObject()]))
        let v = make()
        v.track("still_sent", properties: ["bad": NSObject()])
        XCTAssertEqual(v.queued.count, 1)
    }

    /// Decision 0003, for phones: the SDK sends only what the app passes in.
    func testItNeverReadsTheScreenOrTheAdvertisingId() throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/Vedulo")
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
        XCTAssertFalse(files.isEmpty)
        let forbidden = ["UIView", "UIWindow", "keyWindow", "UITextField", "UITextView", "UITouch", "UIGestureRecognizer", "UIResponder",
                         "subviews", "accessibilityLabel", "UIPasteboard", "UIScreen", "snapshot", "method_exchangeImplementations",
                         "ASIdentifierManager", "AdSupport", "AppTrackingTransparency", "advertisingIdentifier", "identifierForVendor"]
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            for word in forbidden { XCTAssertFalse(text.contains(word), "\(file.lastPathComponent) uses \(word)") }
            XCTAssertFalse(text.range(of: oldNames, options: [.regularExpression, .caseInsensitive]) != nil, "only Vedulo names")
        }
    }
}

extension ISO8601DateFormatter {
    static let withFractions: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
