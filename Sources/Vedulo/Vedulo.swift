import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Network)
import Network
#endif

/// Vedulo for iOS. Sends only what your app passes in: it never reads the screen, views, text fields, touches or the
/// advertising id. Events wait in a queue on disk while offline and go in batches, retried until the server has them.
///
/// ```swift
/// let vedulo = Vedulo(key: "vd_pub_...", host: URL(string: "https://vedulo.com")!)
/// vedulo.screen("Home")
/// vedulo.track("project_created", properties: ["template": "blank"])
/// vedulo.identify("user-123", traits: ["plan": "pro"])
/// vedulo.reset() // on sign-out
/// ```
///
/// Safe to call from any thread: every piece of its state lives on one serial queue of its own.
public final class Vedulo: @unchecked Sendable {
    public struct Configuration {
        /// The project's public key (vd_pub_...). It can only add events, so it is safe in an app.
        public var key: String
        public var host: URL
        /// Send app_installed, app_updated, app_opened and app_backgrounded. Off unless you turn it on.
        public var trackLifecycle = false
        /// Send as soon as this many events wait.
        public var flushAt = 20
        /// Otherwise send this long after the first waiting event.
        public var flushInterval: TimeInterval = 5
        /// At most this many events wait on the device; past it the oldest go first.
        public var maxQueue = 1000
        /// Your app's version. Read from the bundle when left out.
        public var appVersion: String?

        public init(key: String, host: URL, trackLifecycle: Bool = false) {
            self.key = key
            self.host = host
            self.trackLifecycle = trackLifecycle
        }
    }

    /// The client made by `setup`, for apps that want one everywhere.
    public static var shared: Vedulo? { holder.get() }

    /// Makes the client and keeps it as `shared`. Call once; a second call returns the first client.
    @discardableResult
    public static func setup(_ configuration: Configuration) -> Vedulo {
        holder.setOnce { Vedulo(configuration) }
    }

    private static let holder = Holder()

    static let anonKey = "vedulo_anon", userKey = "vedulo_user", groupKey = "vedulo_group", queueKey = "vedulo_queue",
        versionKey = "vedulo_version", optOutKey = "vedulo_opt_out"
    static let maxBatch = 500
    static let maxBackoff: TimeInterval = 300

    private let config: Configuration
    private let platform: String
    private var context: [String: String]
    private let storage: VeduloStorage
    private let transport: VeduloTransport
    private let now: () -> Date
    private let newId: () -> String
    private let q = DispatchQueue(label: "com.vedulo.client")
    private let url: URL

    private var queue: [[String: Any]] = []
    private var anonymousId: String
    private var userId: String?
    private var groupId: String?
    private var currentScreen: String?
    private var optedOut = false
    private var sending = false
    private var dirty = false
    private var failures = 0
    private var timer: DispatchWorkItem?
    private var waiters: [@Sendable () -> Void] = []
    private var wasOnline = true
    private var observers: [NSObjectProtocol] = []
    #if canImport(Network)
    private var monitor: AnyObject?
    #endif

    public convenience init(key: String, host: URL, trackLifecycle: Bool = false) {
        self.init(Configuration(key: key, host: host, trackLifecycle: trackLifecycle))
    }

    public convenience init(_ configuration: Configuration, storage: VeduloStorage = VeduloFileStorage(), transport: VeduloTransport = VeduloURLSessionTransport()) {
        self.init(configuration, platform: Device.platform, context: Device.context(), storage: storage, transport: transport,
                  now: Date.init, newId: { UUID().uuidString.lowercased() }, observeSystem: true)
    }

    /// Everything a test needs to fix: the device, the clock and the ids.
    init(_ configuration: Configuration, platform: String, context: [String: String], storage: VeduloStorage, transport: VeduloTransport,
         now: @escaping () -> Date, newId: @escaping () -> String, observeSystem: Bool) {
        var config = configuration
        config.appVersion = config.appVersion ?? Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
        self.config = config
        self.platform = platform
        self.context = context
        self.storage = storage
        self.transport = transport
        self.now = now
        self.newId = newId
        var base = config.host.absoluteString
        while base.hasSuffix("/") { base.removeLast() }
        url = URL(string: base + "/v1/events")!

        // Loaded before anything else can run, so call order holds from the first line.
        let storedAnon = storage.get(Self.anonKey)
        anonymousId = storedAnon ?? newId()
        if storedAnon == nil { storage.set(Self.anonKey, anonymousId) }
        userId = storage.get(Self.userKey)
        groupId = storage.get(Self.groupKey)
        optedOut = storage.get(Self.optOutKey) == "1"
        if let saved = storage.get(Self.queueKey)?.data(using: .utf8),
           let list = try? JSONSerialization.jsonObject(with: saved) as? [[String: Any]] {
            queue = list
        }

        if config.trackLifecycle { started(firstOnDevice: storedAnon == nil) }
        if observeSystem { observe() }
        if !queue.isEmpty { q.async { self.schedule(after: 0) } }
        Device.refine { [weak self] device in
            guard let self else { return }
            self.q.async { self.context["device"] = device }
        }
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        #if canImport(Network)
        if #available(iOS 12.0, macOS 10.14, tvOS 12.0, *) { (monitor as? NWPathMonitor)?.cancel() }
        #endif
    }

    // MARK: What the app calls

    /// Something that happened. `revenue` is money this event brought in; a purchase is better sent from your server,
    /// where nobody can forge it (see the README).
    public func track(_ event: String, properties: [String: Any]? = nil, revenue: Double? = nil) {
        let props = Props(Self.clean(properties))
        q.async { self.enqueue(self.build(event, properties: props.value, revenue: revenue)) }
    }

    /// A screen your app shows, by the name you give it. Events after it carry it, as events on a web page carry the page.
    public func screen(_ name: String, properties: [String: Any]? = nil) {
        let props = Props(Self.clean(properties))
        q.async {
            self.currentScreen = name
            self.enqueue(self.build("screen_viewed", properties: props.value))
        }
    }

    /// Who this is, on sign-in. Everything this device did before joins them. Traits describe the person: plan, role.
    public func identify(_ userId: String, traits: [String: Any]? = nil) {
        let props = Props(Self.clean(traits))
        q.async {
            self.userId = userId
            self.storage.set(Self.userKey, userId)
            self.enqueue(self.build("$identify", properties: props.value))
        }
    }

    /// The account (a company, a team) this person is using now.
    public func group(_ groupId: String, traits: [String: Any]? = nil) {
        let props = Props(Self.clean(traits))
        q.async {
            self.groupId = groupId
            self.storage.set(Self.groupKey, groupId)
            self.enqueue(self.build("$group", properties: props.value))
        }
    }

    /// Call on sign-out, so the next person on this device starts fresh.
    public func reset() {
        q.async {
            self.userId = nil
            self.groupId = nil
            self.anonymousId = self.newId()
            self.storage.remove(Self.userKey)
            self.storage.remove(Self.groupKey)
            self.storage.set(Self.anonKey, self.anonymousId)
        }
    }

    /// Sends nothing more, and drops what waits, until `optIn`. Remembered across starts.
    public func optOut() {
        q.async {
            self.optedOut = true
            self.queue = []
            self.storage.set(Self.optOutKey, "1")
            self.persist()
            self.cancelTimer()
        }
    }

    public func optIn() {
        q.async {
            self.optedOut = false
            self.storage.remove(Self.optOutKey)
        }
    }

    /// Sends what waits now. `completion` runs when this attempt is over, sent or not.
    public func flush(completion: (@Sendable () -> Void)? = nil) {
        q.async { self.send(completion) }
    }

    /// Who this device is to Vedulo, to pass to your server so its events join the same person.
    public var anonymousID: String { q.sync { anonymousId } }

    /// What waits to be sent, for tests.
    var queued: [[String: Any]] { q.sync { queue } }

    /// Waits for everything already asked, and the write it leads to, for tests.
    func settle() { q.sync {}; q.sync {} }

    // MARK: Inside

    private func build(_ event: String, properties: [String: Any]?, revenue: Double? = nil) -> [String: Any] {
        var e: [String: Any] = [
            "event": event,
            "event_id": newId(),
            "timestamp": Self.iso(now()),
            "platform": platform,
            "anonymous_id": anonymousId,
            "context": context,
        ]
        e["user_id"] = userId
        e["group_id"] = groupId
        e["app_version"] = config.appVersion
        e["screen"] = currentScreen
        e["properties"] = properties
        e["revenue"] = revenue
        return e
    }

    private func enqueue(_ event: [String: Any]) {
        if optedOut { return }
        queue.append(event)
        // When it is full the oldest go first: recent activity is what people ask about.
        if queue.count > config.maxQueue { queue.removeFirst(queue.count - config.maxQueue) }
        persistSoon()
        if queue.count >= config.flushAt { send(nil) } else { schedule(after: config.flushInterval) }
    }

    /// One write for a burst of events, not one per event: the queue can be a thousand events long.
    private func persistSoon() {
        if dirty { return }
        dirty = true
        q.async { if self.dirty { self.persist() } }
    }

    private func persist() {
        dirty = false
        if let data = try? JSONSerialization.data(withJSONObject: queue), let text = String(data: data, encoding: .utf8) {
            storage.set(Self.queueKey, text)
        }
    }

    private func schedule(after seconds: TimeInterval) {
        guard timer == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.timer = nil
            self?.send(nil)
        }
        timer = item
        q.asyncAfter(deadline: .now() + seconds, execute: item)
    }

    private func cancelTimer() {
        timer?.cancel()
        timer = nil
    }

    private func finish() {
        let done = waiters
        waiters = []
        done.forEach { $0() }
    }

    private func send(_ done: (@Sendable () -> Void)?) {
        if let done { waiters.append(done) }
        if sending { return }
        guard !queue.isEmpty, !optedOut else { return finish() }
        cancelTimer()
        sending = true
        let batch = Array(queue.prefix(Self.maxBatch))
        let ids = Set(batch.compactMap { $0["event_id"] as? String })
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.key)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["sent_at": Self.iso(now()), "events": batch])
        transport.send(request) { [weak self] res in
            guard let self else { return }
            self.q.async {
                self.sending = false
                let status = res.status ?? 0
                let done = (200..<300).contains(status) || ((400..<500).contains(status) && status != 408 && status != 429)
                if done {
                    // Stored, or refused for good: a 4xx will not change its mind, and retrying would fill the queue.
                    self.queue.removeAll { ($0["event_id"] as? String).map(ids.contains) ?? false }
                    self.failures = 0
                    self.persist()
                    if self.queue.isEmpty { self.finish() } else { self.send(nil) }
                } else {
                    // Sent again later unchanged, with the same event ids, so the server counts it once.
                    self.failures += 1
                    self.schedule(after: res.retryAfter ?? min(pow(2, Double(self.failures)), Self.maxBackoff))
                    self.finish()
                }
            }
        }
    }

    // MARK: The app's life, only if asked

    private func started(firstOnDevice: Bool) {
        let version = config.appVersion ?? "unknown"
        let before = storage.get(Self.versionKey)
        q.async {
            if before == nil && firstOnDevice {
                self.enqueue(self.build("app_installed", properties: ["version": version]))
            } else if let before, before != version {
                self.enqueue(self.build("app_updated", properties: ["version": version, "previous_version": before]))
            }
            self.storage.set(Self.versionKey, version)
            self.enqueue(self.build("app_opened", properties: ["version": version, "from_background": false]))
        }
    }

    /// The app went to the background: say so if asked, and send what waits while there is still time.
    func didEnterBackground(_ done: (@Sendable () -> Void)? = nil) {
        q.async {
            if self.config.trackLifecycle { self.enqueue(self.build("app_backgrounded", properties: nil)) }
            self.send(done)
        }
    }

    func willEnterForeground() {
        q.async {
            if self.config.trackLifecycle {
                self.enqueue(self.build("app_opened", properties: ["version": self.config.appVersion ?? "unknown", "from_background": true]))
            }
            self.send(nil)
        }
    }

    private func observe() {
        #if canImport(UIKit) && !os(watchOS)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] note in
            // Asks iOS for a little time to finish the send. The application comes with the notification, so this works in extensions too.
            guard let self else { return }
            let object = Unchecked(note.object)
            MainActor.assumeIsolated {
                guard let app = object.value as? UIApplication else { return self.didEnterBackground() }
                let task = BackgroundTask(app)
                self.didEnterBackground { DispatchQueue.main.async { MainActor.assumeIsolated { task.end() } } }
            }
        })
        observers.append(center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
            self?.willEnterForeground()
        })
        #endif
        #if canImport(Network)
        if #available(iOS 12.0, macOS 10.14, tvOS 12.0, *) {
            // Back online: send what waited, rather than wait for the next backoff.
            let m = NWPathMonitor()
            // Runs on q, as everything else that touches state.
            m.pathUpdateHandler = { [weak self] path in
                guard let self else { return }
                let online = path.status == .satisfied
                if online && !self.wasOnline { self.send(nil) }
                self.wasOnline = online
            }
            m.start(queue: q)
            monitor = m
        }
        #endif
    }

    // MARK: Helpers

    /// ISO8601DateFormatter is safe to share between threads (Apple's thread-safety summary), though not marked Sendable.
    private struct ISO: @unchecked Sendable {
        let formatter: ISO8601DateFormatter = {
            let f = ISO8601DateFormatter()
            f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            f.timeZone = TimeZone(identifier: "UTC")
            return f
        }()
    }

    private static let isoFormatter = ISO()

    static func iso(_ date: Date) -> String { isoFormatter.formatter.string(from: date) }

    /// Properties become JSON: dates as ISO 8601, URLs as text. Anything JSON cannot hold drops the properties, never the event.
    static func clean(_ properties: [String: Any]?) -> [String: Any]? {
        guard let properties else { return nil }
        func fix(_ v: Any) -> Any {
            switch v {
            case let d as Date: return iso(d)
            case let u as URL: return u.absoluteString
            case let m as [String: Any]: return m.mapValues(fix)
            case let a as [Any]: return a.map(fix)
            default: return v
            }
        }
        let fixed = properties.mapValues(fix)
        guard JSONSerialization.isValidJSONObject(fixed) else {
            #if DEBUG
            print("Vedulo: properties dropped, they hold something JSON cannot: \(properties)")
            #endif
            return nil
        }
        return fixed
    }
}

/// What the SDK says about the device: the OS and its version, phone or tablet, the locale. Nothing else.
enum Device {
    static var platform: String {
        #if os(iOS)
        return "ios"
        #elseif os(tvOS)
        return "tvos"
        #else
        return "macos"
        #endif
    }

    static func context() -> [String: String] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let version = v.patchVersion > 0 ? "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)" : "\(v.majorVersion).\(v.minorVersion)"
        #if os(iOS)
        let os = "iOS"
        #elseif os(tvOS)
        let os = "tvOS"
        #else
        let os = "macOS"
        #endif
        let locale = Locale.preferredLanguages.first ?? Locale.current.identifier.replacingOccurrences(of: "_", with: "-")
        return ["device": platform == "macos" ? "desktop" : platform == "tvos" ? "tv" : "mobile", "os": "\(os) \(version)", "locale": locale]
    }

    /// An iPad says tablet. UIKit answers this only on the main thread, so it may arrive a moment after start.
    static func refine(_ set: @escaping @Sendable (String) -> Void) {
        #if os(iOS)
        let ask = { MainActor.assumeIsolated { UIDevice.current.userInterfaceIdiom == .pad } }
        if Thread.isMainThread {
            if ask() { set("tablet") }
        } else {
            DispatchQueue.main.async { if ask() { set("tablet") } }
        }
        #endif
    }
}

/// Properties on their way to Vedulo's queue. JSON values only (see `clean`), so nothing in them is shared or changed.
struct Props: @unchecked Sendable {
    let value: [String: Any]?
    init(_ value: [String: Any]?) { self.value = value }
}

/// A value handed to the main actor on the main queue it already came from.
struct Unchecked<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

/// The client `setup` made, behind a lock.
private final class Holder: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Vedulo?

    func get() -> Vedulo? {
        lock.lock(); defer { lock.unlock() }
        return value
    }

    func setOnce(_ make: () -> Vedulo) -> Vedulo {
        lock.lock(); defer { lock.unlock() }
        if let value { return value }
        let made = make()
        value = made
        return made
    }
}

#if canImport(UIKit) && !os(watchOS)
/// A little time from iOS to finish sending after the app leaves the screen, ended when the send is over or the time is up.
@MainActor
private final class BackgroundTask: @unchecked Sendable {
    private let app: UIApplication
    private var id = UIBackgroundTaskIdentifier.invalid

    init(_ app: UIApplication) {
        self.app = app
        id = app.beginBackgroundTask(withName: "vedulo.flush") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        app.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
