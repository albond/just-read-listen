// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/_exceptions.py (APIError, APIStatusError, APIConnectionError,
// APITimeoutError, create_api_error_from_http).

import Foundation

/// `APIError` and its subclasses as one value. `kind` says which class it is upstream.
public struct APIError: Error, Sendable, CustomStringConvertible, CustomDebugStringConvertible, LocalizedError {
    public enum Kind: Sendable, Hashable {
        /// `APIError`.
        case api
        /// `APIStatusError`: the service answered with a 4xx or 5xx.
        case status(code: Int, requestID: String?)
        /// `APIConnectionError`.
        case connection
        /// `APITimeoutError`, a kind of connection error.
        case timeout
    }

    public var kind: Kind
    public var message: String
    /// The answer's body, when there was one.
    public var body: String?
    public var retryable: Bool
    /// Upstream's `__cause__`: the error this one was raised from.
    public var cause: (any Error)?
    /// Seconds the service asked to wait (`Retry-After`). Not upstream: the app honours it as the retry wait.
    public var retryAfter: Double?

    /// `APIError(message, body=, retryable=True)`.
    public init(_ message: String, body: String? = nil, retryable: Bool = true, cause: (any Error)? = nil) {
        self.kind = .api
        self.message = message
        self.body = body
        self.retryable = retryable
        self.cause = cause
    }

    /// `APIStatusError(message, status_code=, request_id=, body=, retryable=)`. A 4xx is never retryable,
    /// except 408, 429 and 499, whatever the caller passes.
    public static func status(_ message: String, statusCode: Int = -1, requestID: String? = nil, body: String? = nil,
                              retryable: Bool? = nil, cause: (any Error)? = nil) -> APIError {
        var retry = retryable ?? true
        if (400..<500).contains(statusCode) && ![408, 429, 499].contains(statusCode) {
            retry = false
        }
        var error = APIError(message, body: body, retryable: retry, cause: cause)
        error.kind = .status(code: statusCode, requestID: requestID)
        return error
    }

    /// `APIConnectionError(message="Connection error.", retryable=True)`.
    public static func connection(_ message: String = "Connection error.", retryable: Bool = true, cause: (any Error)? = nil) -> APIError {
        var error = APIError(message, retryable: retryable, cause: cause)
        error.kind = .connection
        return error
    }

    /// `APITimeoutError(message="Request timed out.", retryable=True)`.
    public static func timeout(_ message: String = "Request timed out.", retryable: Bool = true, cause: (any Error)? = nil) -> APIError {
        var error = APIError(message, retryable: retryable, cause: cause)
        error.kind = .timeout
        return error
    }

    public var statusCode: Int? {
        if case .status(let code, _) = kind { return code }
        return nil
    }

    public var isConnectionError: Bool {
        switch kind {
        case .connection, .timeout: true
        default: false
        }
    }

    /// The upstream class name.
    public var className: String {
        switch kind {
        case .api: "APIError"
        case .status: "APIStatusError"
        case .connection: "APIConnectionError"
        case .timeout: "APITimeoutError"
        }
    }

    /// `str(error)`.
    public var description: String {
        switch kind {
        case .api:
            return message
        case .status(let code, let requestID):
            var parts = ["message=\(PyString.repr(message))", "status_code=\(code)", "retryable=\(retryable ? "True" : "False")"]
            if let requestID, !requestID.isEmpty { parts.append("request_id=\(requestID)") }
            if let body, !body.isEmpty { parts.append("body=\(body)") }
            return parts.joined(separator: ", ")
        case .connection, .timeout:
            return connectionDescription
        }
    }

    /// `APIConnectionError.__str__`: the message, and the root of the cause chain when there is one. The walk
    /// stops after 10 causes. Swift values cannot form a cycle, so upstream's repeat check is not needed.
    private var connectionDescription: String {
        var root: (any Error)?
        var cause = self.cause
        for _ in 0..<10 {
            guard let current = cause else { break }
            root = current
            cause = (current as? APIError)?.cause
        }
        guard let root else { return message }
        let rootMessage: String
        let typeName: String
        if let api = root as? APIError {
            typeName = api.className
            // our own type is named by its message, as upstream does
            rootMessage = api.isConnectionError ? api.message : api.description
        } else {
            typeName = String(describing: type(of: root))
            rootMessage = Self.text(of: root)
        }
        var detail = typeName
        if !rootMessage.isEmpty { detail += ": \(rootMessage)" }
        return "\(message) (caused by \(detail))"
    }

    private static func text(of error: any Error) -> String {
        if let localized = error as? LocalizedError, let text = localized.errorDescription { return text }
        if type(of: error) is NSError.Type { return (error as NSError).localizedDescription }
        return String(describing: error)
    }

    /// `repr(error)`.
    public var debugDescription: String {
        let r = retryable ? "True" : "False"
        let b = body.map { PyString.repr($0) } ?? "None"
        switch kind {
        case .status(let code, let requestID):
            return "APIStatusError(\(PyString.repr(message)), status_code=\(code), request_id=\(requestID.map { PyString.repr($0) } ?? "None"), body=\(b), retryable=\(r))"
        default:
            return "\(className)(\(PyString.repr(message)), body=\(b), retryable=\(r))"
        }
    }

    public var errorDescription: String? { description }

    /// `create_api_error_from_http(message, status=, request_id=, body=)`: the reason phrase, and the message too
    /// when it says more.
    public static func fromHTTP(_ message: String = "", status: Int, requestID: String? = nil, body: String? = nil) -> APIError {
        let reason = httpReasonPhrases[status] ?? "HTTP \(status)"
        let display = !message.isEmpty && message != reason ? "\(message) (\(status) \(reason))" : "\(reason) (\(status))"
        return .status(display, statusCode: status, requestID: requestID, body: body)
    }

    /// Python's `http.HTTPStatus` phrases (Python 3.13 names, where 413, 414, 416 and 422 were renamed).
    public static let httpReasonPhrases: [Int: String] = [
        100: "Continue", 101: "Switching Protocols", 102: "Processing", 103: "Early Hints",
        200: "OK", 201: "Created", 202: "Accepted", 203: "Non-Authoritative Information", 204: "No Content",
        205: "Reset Content", 206: "Partial Content", 207: "Multi-Status", 208: "Already Reported", 226: "IM Used",
        300: "Multiple Choices", 301: "Moved Permanently", 302: "Found", 303: "See Other", 304: "Not Modified",
        305: "Use Proxy", 307: "Temporary Redirect", 308: "Permanent Redirect",
        400: "Bad Request", 401: "Unauthorized", 402: "Payment Required", 403: "Forbidden", 404: "Not Found",
        405: "Method Not Allowed", 406: "Not Acceptable", 407: "Proxy Authentication Required", 408: "Request Timeout",
        409: "Conflict", 410: "Gone", 411: "Length Required", 412: "Precondition Failed", 413: "Content Too Large",
        414: "URI Too Long", 415: "Unsupported Media Type", 416: "Range Not Satisfiable", 417: "Expectation Failed",
        418: "I'm a Teapot", 421: "Misdirected Request", 422: "Unprocessable Content", 423: "Locked",
        424: "Failed Dependency", 425: "Too Early", 426: "Upgrade Required", 428: "Precondition Required",
        429: "Too Many Requests", 431: "Request Header Fields Too Large", 451: "Unavailable For Legal Reasons",
        500: "Internal Server Error", 501: "Not Implemented", 502: "Bad Gateway", 503: "Service Unavailable",
        504: "Gateway Timeout", 505: "HTTP Version Not Supported", 506: "Variant Also Negotiates",
        507: "Insufficient Storage", 508: "Loop Detected", 510: "Not Extended", 511: "Network Authentication Required",
    ]
}
