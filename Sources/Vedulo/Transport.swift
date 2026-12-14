import Foundation

/// What came back from a send: the HTTP status, or nil when the network failed, and how long the server asked to wait.
public struct VeduloResponse: Sendable {
    public let status: Int?
    public let retryAfter: TimeInterval?
    public init(status: Int?, retryAfter: TimeInterval? = nil) {
        self.status = status
        self.retryAfter = retryAfter
    }
}

/// Sends one prepared request. The default uses URLSession; tests pass their own.
public protocol VeduloTransport: AnyObject {
    func send(_ request: URLRequest, completion: @escaping @Sendable (VeduloResponse) -> Void)
}

public final class VeduloURLSessionTransport: VeduloTransport, @unchecked Sendable {
    private let session: URLSession

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 30
            // Fail at once when offline: the batch stays in the queue and goes when the network is back.
            config.waitsForConnectivity = false
            self.session = URLSession(configuration: config)
        }
    }

    public func send(_ request: URLRequest, completion: @escaping @Sendable (VeduloResponse) -> Void) {
        session.dataTask(with: request) { _, response, error in
            guard error == nil, let http = response as? HTTPURLResponse else {
                completion(VeduloResponse(status: nil))
                return
            }
            let after = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init)
            completion(VeduloResponse(status: http.statusCode, retryAfter: after))
        }.resume()
    }
}
