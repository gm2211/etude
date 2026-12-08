import CryptoKit
import Foundation
import Security

/// Verifies an OpenID id_token against a JWKS: RS256 or ES256, issuer, audience, expiry, issued-at and subject
/// (what `jose.jwtVerify` checks for the ChatGPT sign-in). Any failure throws.
enum JWT {
    struct Invalid: Error {}

    static func verify(_ token: String, jwks: [Any], issuer: String, audience: String, nowMs: Double) throws -> [String: Any] {
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let headerData = Data(base64URL: String(parts[0])), let header = JS.record(JS.parse(headerData)),
              let payloadData = Data(base64URL: String(parts[1])), let payload = JS.record(JS.parse(payloadData)),
              let signature = Data(base64URL: String(parts[2])),
              let alg = header["alg"] as? String, alg == "RS256" || alg == "ES256",
              header["crit"] == nil
        else { throw Invalid() }
        let signingInput = Data("\(parts[0]).\(parts[1])".utf8)
        let kid = header["kid"] as? String
        var verified = false
        for case let key as [String: Any] in jwks {
            if let kid, key["kid"] as? String != kid { continue }
            if let a = key["alg"], a as? String != alg { continue }
            if let use = key["use"], use as? String != "sig" { continue }
            if (try? check(signature, signingInput, key: key, alg: alg)) == true {
                verified = true
                break
            }
        }
        guard verified else { throw Invalid() }

        let now = (nowMs / 1000).rounded(.down)
        guard payload["iss"] as? String == issuer else { throw Invalid() }
        if let aud = payload["aud"] as? String {
            guard aud == audience else { throw Invalid() }
        } else if let auds = payload["aud"] as? [Any] {
            guard auds.contains(where: { $0 as? String == audience }) else { throw Invalid() }
        } else { throw Invalid() }
        guard let exp = JS.finite(payload["exp"]), exp > now else { throw Invalid() }
        guard JS.finite(payload["iat"]) != nil else { throw Invalid() }
        if payload["nbf"] != nil {
            guard let nbf = JS.finite(payload["nbf"]), nbf <= now else { throw Invalid() }
        }
        guard payload["sub"] != nil else { throw Invalid() }
        return payload
    }

    private static func check(_ signature: Data, _ input: Data, key: [String: Any], alg: String) throws -> Bool {
        if alg == "ES256" {
            guard key["kty"] as? String == "EC", key["crv"] as? String == "P-256",
                  let x = (key["x"] as? String).flatMap({ Data(base64URL: $0) }), x.count == 32,
                  let y = (key["y"] as? String).flatMap({ Data(base64URL: $0) }), y.count == 32,
                  signature.count == 64 else { return false }
            let pub = try P256.Signing.PublicKey(rawRepresentation: x + y)
            let sig = try P256.Signing.ECDSASignature(rawRepresentation: signature)
            return pub.isValidSignature(sig, for: input)
        }
        guard key["kty"] as? String == "RSA",
              let n = (key["n"] as? String).flatMap({ Data(base64URL: $0) }),
              let e = (key["e"] as? String).flatMap({ Data(base64URL: $0) }) else { return false }
        let modulus = n.drop(while: { $0 == 0 })
        guard modulus.count * 8 >= 2048 else { return false }
        let der = DER.sequence(DER.integer(Data(modulus)) + DER.integer(e))
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
                                    kSecAttrKeyClass as String: kSecAttrKeyClassPublic]
        guard let pub = SecKeyCreateWithData(der as CFData, attrs as CFDictionary, nil) else { return false }
        return SecKeyVerifySignature(pub, .rsaSignatureMessagePKCS1v15SHA256, input as CFData, signature as CFData, nil)
    }
}

/// Just enough DER to build a PKCS#1 RSAPublicKey.
enum DER {
    static func length(_ n: Int) -> Data {
        if n < 0x80 { return Data([UInt8(n)]) }
        var bytes: [UInt8] = []
        var v = n
        while v > 0 { bytes.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
        return Data([0x80 | UInt8(bytes.count)] + bytes)
    }

    static func integer(_ magnitude: Data) -> Data {
        var m = Data(magnitude.drop(while: { $0 == 0 }))
        if m.isEmpty { m = Data([0]) }
        if m[m.startIndex] & 0x80 != 0 { m.insert(0, at: m.startIndex) }
        return Data([0x02]) + length(m.count) + m
    }

    static func sequence(_ content: Data) -> Data { Data([0x30]) + length(content.count) + content }
}
