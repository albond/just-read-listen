import CryptoKit
import Foundation

/// Signs requests to AWS the way its services expect (Signature Version 4), so the app can reach Amazon Polly
/// with the user's own access key and nothing else in between.
public struct SigV4: Sendable {
    public var accessKeyID: String
    public var secretKey: String
    public var region: String
    public var service: String

    public init(accessKeyID: String, secretKey: String, region: String, service: String) {
        self.accessKeyID = accessKeyID
        self.secretKey = secretKey
        self.region = region
        self.service = service
    }

    /// The request with `Host`, `X-Amz-Date` and `Authorization` added. The signed headers are host, x-amz-date and
    /// content-type when the request has one. The body is signed as it is, so it must not change afterwards.
    public func signed(_ request: URLRequest, date: Date = Date()) -> URLRequest {
        var request = request
        let parts = authorization(method: request.httpMethod ?? "GET", url: request.url, contentType: request.value(forHTTPHeaderField: "Content-Type"),
                                  body: request.httpBody ?? Data(), date: date)
        request.setValue(parts.host, forHTTPHeaderField: "Host")
        request.setValue(parts.amzDate, forHTTPHeaderField: "X-Amz-Date")
        request.setValue(parts.authorization, forHTTPHeaderField: "Authorization")
        return request
    }

    /// The pieces of a signature, kept apart so each step can be checked against AWS's published examples.
    public struct Signature: Sendable, Hashable {
        public var host: String
        public var amzDate: String
        public var canonicalRequest: String
        public var stringToSign: String
        public var signature: String
        public var authorization: String
    }

    public func authorization(method: String, url: URL?, contentType: String?, body: Data, date: Date) -> Signature {
        let components = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }
        var host = components?.host?.lowercased() ?? ""
        if let port = components?.port { host += ":\(port)" }
        let amzDate = Self.stamp(date, format: "yyyyMMdd'T'HHmmss'Z'")
        let day = String(amzDate.prefix(8))

        // The path, each piece encoded once; an empty path is "/".
        let rawPath = components?.percentEncodedPath ?? ""
        let path = rawPath.isEmpty ? "/" : rawPath.split(separator: "/", omittingEmptySubsequences: false)
            .map { Self.encode($0.removingPercentEncoding ?? String($0)) }
            .joined(separator: "/")

        // The query, names and values encoded and sorted by name, then by value.
        let pairs: [(name: String, value: String)] = (components?.queryItems ?? []).map { item in
            (Self.encode(item.name), Self.encode(item.value ?? ""))
        }
        let sortedPairs = pairs.sorted { left, right in
            left.name == right.name ? left.value < right.value : left.name < right.name
        }
        let query = sortedPairs.map { "\($0.name)=\($0.value)" }.joined(separator: "&")

        var headers: [(String, String)] = [("host", host), ("x-amz-date", amzDate)]
        if let contentType { headers.append(("content-type", Self.trim(contentType))) }
        headers.sort { $0.0 < $1.0 }
        let canonicalHeaders = headers.map { "\($0.0):\($0.1)\n" }.joined()
        let signedHeaders = headers.map(\.0).joined(separator: ";")

        let canonicalRequest = [method.uppercased(), path, query, canonicalHeaders, signedHeaders, Self.hex(SHA256.hash(data: body))]
            .joined(separator: "\n")
        let scope = "\(day)/\(region)/\(service)/aws4_request"
        let stringToSign = ["AWS4-HMAC-SHA256", amzDate, scope, Self.hex(SHA256.hash(data: Data(canonicalRequest.utf8)))]
            .joined(separator: "\n")

        let dateKey = Self.hmac(key: Data("AWS4\(secretKey)".utf8), day)
        let regionKey = Self.hmac(key: dateKey, region)
        let serviceKey = Self.hmac(key: regionKey, service)
        let signingKey = Self.hmac(key: serviceKey, "aws4_request")
        let signature = Self.hex(Self.hmac(key: signingKey, stringToSign))

        let authorization = "AWS4-HMAC-SHA256 Credential=\(accessKeyID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        return Signature(host: host, amzDate: amzDate, canonicalRequest: canonicalRequest, stringToSign: stringToSign,
                         signature: signature, authorization: authorization)
    }

    /// Encodes everything except letters, digits and `-._~`, as AWS asks.
    static func encode(_ text: String) -> String {
        var allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789")
        allowed.insert(charactersIn: "-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
    }

    /// A header value with the spaces around it removed and runs of spaces inside made one.
    static func trim(_ value: String) -> String {
        value.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func stamp(_ date: Date, format: String = "yyyyMMdd'T'HHmmss'Z'") -> String {
        if format == "yyyyMMdd'T'HHmmss'Z'" {
            var seconds = time_t(floor(date.timeIntervalSince1970))
            var utc = tm()
            gmtime_r(&seconds, &utc)
            return String(
                format: "%04d%02d%02dT%02d%02d%02dZ",
                Int(utc.tm_year) + 1900,
                Int(utc.tm_mon) + 1,
                Int(utc.tm_mday),
                Int(utc.tm_hour),
                Int(utc.tm_min),
                Int(utc.tm_sec)
            )
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = format
        return formatter.string(from: date)
    }

    static func hmac(key: Data, _ text: String) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key)))
    }

    static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }
}
