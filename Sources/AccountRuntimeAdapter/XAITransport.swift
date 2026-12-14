import Foundation

/// Each read owns its ephemeral session; cancellation never affects another caller.
enum XAITransport {
    static func live(maximumBytes: Int) -> XAIModelsClient.Transport {
        { request in
            do {
                return try await read(request, maximumBytes: maximumBytes)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                throw ProviderBudgetError.response("xAI")
            }
        }
    }

    private static func read(_ request: URLRequest, maximumBytes: Int) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        guard maximumBytes > 0, request.httpMethod == "GET", let url = request.url, let host = url.host,
              url.scheme == "https", ["api.x.ai", "management-api.x.ai"].contains(host),
              url.user == nil, url.password == nil, url.port == nil else {
            throw Failure.invalidRequest
        }
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: (Data, URLResponse).self) { group in
                group.addTask { try await streamed(request, session: session, maximumBytes: maximumBytes) }
                group.addTask {
                    try await Task.sleep(for: .seconds(12))
                    throw Failure.deadlineReached
                }
                defer {
                    group.cancelAll()
                    session.invalidateAndCancel()
                }
                guard let result = try await group.next() else { throw Failure.invalidResponse }
                try Task.checkCancellation()
                return result
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    private static func streamed(
        _ request: URLRequest, session: URLSession, maximumBytes: Int,
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse, http.url == request.url else {
            throw Failure.invalidResponse
        }
        // Do not consume provider error bodies; the client maps the status to a stable error.
        guard http.statusCode == 200 else { return (Data(), response) }
        guard response.expectedContentLength <= Int64(maximumBytes) else { throw Failure.responseTooLarge }
        var data = Data(capacity: min(maximumBytes, 4096))
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < maximumBytes else { throw Failure.responseTooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, response)
    }

    private static func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 10
        configuration.timeoutIntervalForResource = 12
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    private enum Failure: Error {
        case invalidRequest, invalidResponse, responseTooLarge, deadlineReached
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _: URLSession, task _: URLSessionTask, willPerformHTTPRedirection _: HTTPURLResponse,
            newRequest _: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void,
        ) {
            completionHandler(nil)
        }
    }
}
