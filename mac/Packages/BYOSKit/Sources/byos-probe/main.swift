// Checks the real provider endpoints without any credentials:
//   - each OAuth authorize URL the hub builds is fetched (status and final host), and the sign-in is then abandoned;
//   - xAI's device-code request returns a real user code and verification URL, and the request is then abandoned;
//   - each key provider's model list rejects a bogus key, and the hub reports that as auth-failed.
// Nothing here signs in, and no real secret is used or printed.
import BYOSKit
import Foundation

final class Capture: @unchecked Sendable {
    private let lock = NSLock()
    private var value: (URL, String?)?
    func set(_ url: URL, _ code: String?) { lock.withLock { if value == nil { value = (url, code) } } }
    var current: (URL, String?)? { lock.withLock { value } }
}

final class FollowRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var hops: [String] = []
    var chain: [String] { lock.withLock { hops } }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        lock.withLock { hops.append("\(response.statusCode) -> \(request.url?.host ?? "?")") }
        return request
    }
}

func get(_ url: URL, headers: [String: String] = [:]) async -> (status: Int, host: String, hops: [String]) {
    let delegate = FollowRedirects()
    let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
    defer { session.finishTasksAndInvalidate() }
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15",
                     forHTTPHeaderField: "User-Agent")
    for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
    do {
        let (_, response) = try await session.data(for: request)
        let http = response as? HTTPURLResponse
        return (http?.statusCode ?? -1, http?.url?.host ?? "?", delegate.chain)
    } catch {
        return (-1, "error: \((error as NSError).localizedDescription)", delegate.chain)
    }
}

/// Starts a sign-in, waits for the URL it reports, then cancels it.
func authorizeURL(_ hub: BYOSHub, _ provider: String) async -> (URL, String?, String)? {
    let capture = Capture()
    let task = Task { try await hub.signIn(provider: provider) { url, code in capture.set(url, code) } }
    let start = Date()
    while capture.current == nil, Date().timeIntervalSince(start) < 30 { try? await Task.sleep(nanoseconds: 50_000_000) }
    task.cancel()
    let outcome: String
    switch await task.result {
    case .success(let s): outcome = s.awaitingCode ? "returned awaiting a pasted code (loopback port unavailable)" : "finished (unexpected)"
    case .failure(let e as BYOSError): outcome = "abandoned: \(e.code)"
    case .failure(let e): outcome = "abandoned: \(e)"
    }
    guard let (url, code) = capture.current else { print("  no URL reported; \(outcome)"); return nil }
    return (url, code, outcome)
}

let hub = BYOSHub(configuration: BYOSConfiguration(secretStore: InMemorySecretStore()))
var failures = 0

print("== OAuth authorize URLs ==")
for provider in ["chatgpt", "claude"] {
    print("[\(provider)]")
    guard let (url, _, outcome) = await authorizeURL(hub, provider) else { failures += 1; continue }
    let redirect = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "redirect_uri" }?.value ?? "?"
    print("  authorize URL: \(url.host ?? "?")\(url.path), redirect_uri \(redirect)  (\(outcome))")
    let r = await get(url)
    print("  GET -> \(r.status), final host \(r.host)\(r.hops.isEmpty ? "" : ", redirects: \(r.hops.joined(separator: "; "))")")
    if r.status < 0 || r.status >= 500 { failures += 1 }
}

print("== Grok device code ==")
if let (url, code, outcome) = await authorizeURL(hub, "grok") {
    let codeOK = code.map { !$0.isEmpty } ?? false
    print("  verification URL: \(url.host ?? "?")\(url.path), user code present: \(codeOK) (\(code?.count ?? 0) chars)  (\(outcome))")
    if !codeOK || url.scheme != "https" { failures += 1 }
    let page = await get(url)
    print("  GET verification URL -> \(page.status), final host \(page.host)")
} else {
    failures += 1
}

print("== Key providers with a bogus key ==")
let bogus = "byos-probe-not-a-real-key-\(UUID().uuidString.prefix(8))"
let raw: [(String, String, [String: String])] = [
    ("claudeAPI", "https://api.anthropic.com/v1/models?limit=100", ["x-api-key": bogus, "anthropic-version": "2023-06-01"]),
    ("openrouter", "https://openrouter.ai/api/v1/models", ["Authorization": "Bearer \(bogus)"]),
    ("grok", "https://api.x.ai/v1/models", ["Authorization": "Bearer \(bogus)"]),
    ("groq", "https://api.groq.com/openai/v1/models", ["Authorization": "Bearer \(bogus)"]),
    ("huggingface", "https://router.huggingface.co/v1/models", ["Authorization": "Bearer \(bogus)"]),
]
for (provider, endpoint, headers) in raw {
    let r = await get(URL(string: endpoint)!, headers: headers)
    let hubResult: String
    do {
        let s = try await hub.signIn(provider: provider, apiKey: bogus)
        hubResult = "ACCEPTED (ready=\(s.ready))"
        failures += 1
    } catch let e as BYOSError {
        let leaked = e.message.contains(bogus)
        hubResult = "\(e.code): \(e.message)\(leaked ? "  [KEY LEAKED]" : "")"
        if e.code != "auth-failed" || !e.message.contains("did not accept that key") || leaked { failures += 1 }
    } catch {
        hubResult = "\(error)"
        failures += 1
    }
    print("[\(provider)] raw GET /models -> \(r.status)")
    print("  hub signIn -> \(hubResult)")
}
for (name, endpoint) in [("openrouter /key", "https://openrouter.ai/api/v1/key"), ("huggingface whoami-v2", "https://huggingface.co/api/whoami-v2")] {
    print("[\(name)] raw GET -> \(await get(URL(string: endpoint)!, headers: ["Authorization": "Bearer \(bogus)"]).status)")
}

print(failures == 0 ? "ALL PROBES PASSED" : "\(failures) PROBE(S) FAILED")
exit(failures == 0 ? 0 : 1)
