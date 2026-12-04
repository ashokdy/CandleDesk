import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

public enum NetworkError: Error, Equatable, Sendable {
    case invalidRequest, invalidResponse, http(Int), timeout, unsupportedFrame
}

public enum HTTPMethod: String, Sendable {
    case get = "GET", post = "POST", put = "PUT", patch = "PATCH", delete = "DELETE"
}

public protocol APIRequest: Sendable {
    associatedtype Response: Decodable & Sendable
    var path: String { get }
    var method: HTTPMethod { get }
    var queryItems: [URLQueryItem] { get }
    var headers: [String: String] { get }
    var body: Data? { get }
    var timeout: TimeInterval { get }
}

public extension APIRequest {
    var method: HTTPMethod { .get }
    var queryItems: [URLQueryItem] { [] }
    var headers: [String: String] { [:] }
    var body: Data? { nil }
    var timeout: TimeInterval { 10 }

    func urlRequest(baseURL: URL) throws -> URLRequest {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              components.scheme == "https", components.host != nil,
              path.hasPrefix("/"), !path.hasPrefix("//") else { throw NetworkError.invalidRequest }
        let prefix = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components.path = (prefix.isEmpty ? "" : "/" + prefix) + path
        components.queryItems = queryItems.isEmpty ? nil : queryItems
        guard let url = components.url else { throw NetworkError.invalidRequest }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method.rawValue
        request.allHTTPHeaderFields = headers
        request.httpBody = body
        return request
    }
}

public struct HTTPClient: Sendable {
    public typealias Validator = @Sendable (HTTPURLResponse, Data) throws -> Void
    private let baseURL: URL
    private let session: URLSession
    private let validate: Validator

    public init(baseURL: URL, session: URLSession = .shared,
                validate: @escaping Validator = { response, _ in
                    guard (200..<300).contains(response.statusCode) else {
                        throw NetworkError.http(response.statusCode)
                    }
                }) {
        self.baseURL = baseURL
        self.session = session
        self.validate = validate
    }

    public func send<Request: APIRequest>(_ endpoint: Request) async throws -> Request.Response {
        let (data, response) = try await session.data(for: endpoint.urlRequest(baseURL: baseURL))
        guard let response = response as? HTTPURLResponse else { throw NetworkError.invalidResponse }
        try validate(response, data)
        return try JSONDecoder().decode(Request.Response.self, from: data)
    }
}
