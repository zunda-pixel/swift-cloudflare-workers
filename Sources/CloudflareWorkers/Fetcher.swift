import JavaScriptKit

/// Sends requests to the internet or to another Worker.
public struct Fetcher {
  let object: JSObject

  /// The global `fetch`.
  public static var global: Fetcher { Fetcher(object: .global) }

  /// - Parameters:
  ///   - timeout: The time for the whole exchange, including the body. After it, this throws `TimeoutError` as `.javaScript`.
  ///   - maximumBodySize: The longest response body to read, in bytes. A longer one throws `.bodyTooLarge`.
  ///   - followsRedirects: Follows up to 20 redirects. By default the redirect itself is returned. Statuses 301, 302 and 303
  ///     turn a `POST` into a `GET` without its body. The headers of the request, except `Authorization`, go to every address
  ///     on the way, so leave it off when they hold a secret, or when the URL comes from a user.
  ///   - cf: Features of Cloudflare for this request, as a JSON object, such as `{"cacheTtl":300}`.
  ///     See [the list](https://developers.cloudflare.com/workers/runtime-apis/request/#the-cf-property-requestinitcfproperties).
  ///   - signal: Stops the exchange, including the body, when it is aborted. This throws `AbortError` as `.javaScript` then. Give
  ///     it `Request.signal` to stop when your own client leaves.
  public func fetch(
    _ request: Request,
    timeout: Duration? = nil,
    maximumBodySize: Int? = nil,
    followsRedirects: Bool = false,
    cf: String? = nil,
    signal: AbortSignal? = nil
  ) async throws(WorkersError) -> Response {
    try await Response(
      await open(request, timeout: timeout, followsRedirects: followsRedirects, cf: cf, signal: signal), maximumBodySize: maximumBodySize)
  }

  /// Returns as soon as the status and the headers arrive, so you can use them even if the body breaks off.
  ///
  /// Then call `IncomingResponse.body` or `cancel`. `timeout` includes the time until the body is read. The other parameters
  /// are those of `fetch`.
  public func open(
    _ request: Request, timeout: Duration? = nil, followsRedirects: Bool = false, cf: String? = nil, signal: AbortSignal? = nil
  ) async throws(WorkersError) -> IncomingResponse {
    var signals: [AbortSignal] = []
    if let timeout { signals.append(try .timeout(timeout)) }
    if let signal { signals.append(signal) }
    // The runtime ignores the signal of an incoming request here, unless it is wrapped or the Worker has the compatibility
    // flag `request_signal_passthrough`.
    let combined = signals.isEmpty ? nil : try AbortSignal.any(signals)
    let options = makeObject([
      "signal": combined?.object, "redirect": followsRedirects ? "follow" : nil, "cf": try cf.map(parseJSON),
    ])
    guard let response = try await object.callAsync("fetch", [request.jsObject(), options]).object else {
      throw .unexpectedValue("fetch")
    }
    return try IncomingResponse(response)
  }
}

extension Duration {
  var milliseconds: Double {
    max(0, Double(components.seconds) * 1_000 + (Double(components.attoseconds) / 1e15).rounded(.up))
  }
}
