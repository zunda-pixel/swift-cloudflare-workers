public import HTTPTypes
import JavaScriptKit

/// An HTTP request. Its body is in memory, unless there is a `stream`.
public struct Request: Sendable {
  public var head: HTTPRequest
  public var body: [UInt8]
  /// The body in parts, instead of `body`. The Worker gets one where `Worker.streamsBody` asks for it.
  public var stream: ByteStream?
  /// What Cloudflare knows about the client. `nil` for a request that you made.
  ///
  /// Another Worker that calls this one can leave it out or write anything into it.
  public var cf: CloudflareProperties?

  /// Aborted when the client leaves while your code still works on the response: before `fetch` has returned, or while the
  /// closure of a `ByteStream` writes. `nil` for a request you make.
  ///
  /// It is not aborted while the runtime sends a body that is in memory or that you pass on from elsewhere.
  ///
  /// It needs `compatibility_date` 2026-11-17 or later, or the flag `enable_request_signal`. Without them it is never aborted.
  /// Sending this request on does not send the signal on. Give it to `Fetcher.fetch`.
  public var signal: AbortSignal?

  public init(head: HTTPRequest, body: [UInt8] = []) {
    self.head = head
    self.body = body
  }

  public init(method: HTTPRequest.Method = .get, url: String, headers: HTTPFields = [:], body: [UInt8] = []) throws(WorkersError) {
    let parsed: JSObject
    do {
      parsed = try JSObject.global.URL.function!.throws.new(url)
    } catch {
      throw WorkersError((error as? JSException)?.thrownValue ?? .undefined)
    }
    head = HTTPRequest(
      method: method,
      scheme: parsed.protocol.string.map { String($0.dropLast()) },
      authority: parsed.host.string,
      path: (parsed.pathname.string ?? "/") + (parsed.search.string ?? ""),
      headerFields: headers)
    self.body = body
  }

  public var method: HTTPRequest.Method { head.method }
  public var headers: HTTPFields { head.headerFields }
  public var text: String { String(decoding: body, as: UTF8.self) }
  public var url: String { "\(head.scheme ?? "https")://\(head.authority ?? "")\(head.path ?? "/")" }

  /// The path without the query, still percent-encoded.
  public var path: String {
    let path = head.path ?? "/"
    return String(path.prefix { $0 != "?" })
  }

  /// The decoded value of a query parameter.
  public func query(_ name: String) -> String? {
    guard let url = try? JSObject.global.URL.function!.throws.new(url) else { return nil }
    return try? url.searchParams.object?.call("get", [name]).string
  }

  init(_ object: JSObject) async throws(WorkersError) {
    self.init(head: try Self.head(of: object), body: try await readBody(of: object, limit: nil))
  }

  static func head(of object: JSObject) throws(WorkersError) -> HTTPRequest {
    guard let url = object.url.string, let method = object.method.string.flatMap({ HTTPRequest.Method($0) }),
      let headers = object.headers.object
    else { throw .unexpectedValue("Request") }
    return try Request(method: method, url: url, headers: HTTPFields(headers)).head
  }

  func jsObject() throws(WorkersError) -> JSObject {
    let options = makeObject([
      "method": head.method.rawValue,
      "headers": head.headerFields.jsArray(),
      "body": stream?.object.jsValue ?? (body.isEmpty ? nil : JSUint8Array(body).jsValue),
      "duplex": stream == nil ? nil : "half",
      "redirect": "manual",
    ])
    do {
      return try JSObject.global.Request.function!.throws.new(url, options)
    } catch {
      throw WorkersError((error as? JSException)?.thrownValue ?? .undefined)
    }
  }
}
