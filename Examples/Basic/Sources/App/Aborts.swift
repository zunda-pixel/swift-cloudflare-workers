import CloudflareWorkers

/// Returns one line for each check, which `test.mjs` compares.
func checkAbort(_ request: Request, context: ExecutionContext) async throws -> String {
  let upstream = try Request(url: request.query("url") ?? "")
  let silent = try Request(url: request.query("silent") ?? "")
  func fetch(_ request: Request, _ signal: AbortSignal, timeout: Duration? = nil) async -> String {
    do {
      return "\(try await Fetcher.global.fetch(request, timeout: timeout, signal: signal).status.code)"
    } catch .javaScript(let name, _) {
      return name
    } catch {
      return "\(error)"
    }
  }

  let unused = try AbortController()
  var lines = [
    "finished \(await fetch(upstream, unused.signal, timeout: .seconds(10)))",
    "late \(await fetch(silent, unused.signal, timeout: .milliseconds(10)))",
  ]

  let controller = try AbortController()
  var calls = 0
  try controller.signal.onAbort { calls += 1 }
  try context.waitUntil {
    // The other request is on its way when this one has an answer.
    _ = try await Fetcher.global.fetch(upstream)
    try controller.abort()
    try controller.abort()
  }
  lines.append("aborted \(await fetch(silent, controller.signal, timeout: .seconds(10))) \(controller.signal.isAborted) \(calls)")
  lines.append("already \(await fetch(silent, controller.signal))")

  let opened = try AbortController()
  let response = try await Fetcher.global.open(try Request(url: request.query("open") ?? ""), signal: opened.signal)
  try opened.abort()
  do {
    lines.append("body \(try await response.body().count)")
  } catch .javaScript(let name, _) {
    lines.append("body \(name)")
  }
  return lines.joined(separator: "\n")
}

/// Sends until the client leaves, and then stops a request that it had started for this client.
func watchClient(_ request: Request, env: Env, context: ExecutionContext) throws -> Response {
  guard let signal = request.signal else { return Response(status: .internalServerError) }
  let cache = try env.kv(.cache)
  try signal.onAbort {
    // `signal` must not be used here, or it is never freed.
    try? context.waitUntil { try await cache.put("client-left", "yes") }
  }
  let upstream = try Request(url: request.query("url") ?? "")
  try context.waitUntil {
    do throws(WorkersError) {
      _ = try await Fetcher.global.fetch(upstream, signal: signal)
    } catch .javaScript(let name, _) {
      try await cache.put("client-left-fetch", name)
    }
  }
  return Response(stream: try ByteStream { writer in
    while true { try await writer.write([UInt8](repeating: 0, count: 100_000)) }
  })
}
