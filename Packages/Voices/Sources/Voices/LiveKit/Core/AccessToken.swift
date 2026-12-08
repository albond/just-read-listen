// Adapted from LiveKit Agents (https://github.com/livekit/agents), Apache License 2.0; modified.
// Also adapted from the LiveKit Python SDK (https://github.com/livekit/python-sdks), Apache License 2.0; modified.
// Source: livekit-agents/livekit/agents/inference/_utils.py (create_access_token) and the livekit-api package it
// calls (python-sdks: livekit/api/access_token.py, Claims.asdict, AccessToken.to_jwt). The JWT itself is written
// from the standard (RFC 7519, HS256) the way PyJWT writes it; no PyJWT code is translated.

import CryptoKit
import Foundation

/// `create_access_token(api_key, api_secret, ttl=600)`: a LiveKit token with the identity "agent" and the
/// inference grant, signed with HS256.
///
/// The claims are `Claims.asdict()` (only the inference grant is set, empty values are left out), then `sub`,
/// `iss`, `nbf` and `exp` in that order. PyJWT writes the header with sorted keys and both parts with
/// `separators=(",", ":")`; each part is base64url without padding.
public enum LiveKitAccessToken {
    public enum Failure: Error, Sendable, Hashable, CustomStringConvertible {
        case missingKeyOrSecret
        public var description: String { "api_key and api_secret must be set" }
    }

    /// The default `ttl` of `create_access_token`, in seconds.
    public static let defaultTTL: Double = 600

    public static func create(apiKey: String, apiSecret: String, ttl: Double = defaultTTL,
                              now: Date = Date()) throws(Failure) -> String {
        guard !apiKey.isEmpty, !apiSecret.isEmpty else { throw .missingKeyOrSecret }
        // calendar.timegm(utctimetuple()) drops the fraction of a second
        let nbf = Int(now.timeIntervalSince1970.rounded(.down))
        let exp = Int((now.timeIntervalSince1970 + ttl).rounded(.down))
        let header: PyJSON = .object([("alg", "HS256"), ("typ", "JWT")])
        let claims: PyJSON = .object([
            ("inference", .object([("perform", true)])),
            ("sub", .string("agent")),
            ("iss", .string(apiKey)),
            ("nbf", .int(nbf)),
            ("exp", .int(exp)),
        ])
        let signingInput = base64URL(header.data(.compactASCII)) + "." + base64URL(claims.data(.compactASCII))
        let signature = HMAC<SHA256>.authenticationCode(for: Data(signingInput.utf8), using: SymmetricKey(data: Data(apiSecret.utf8)))
        return signingInput + "." + base64URL(Data(signature))
    }

    /// `base64.urlsafe_b64encode(data).replace(b"=", b"")`.
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
