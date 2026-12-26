import HTTPTypes
import JavaScriptEventLoop
import JavaScriptKit
import Testing

@testable import CloudflareWorkers

/// Waits for the client to leave.
struct Watching: Worker {
  func fetch(_ request: Request, env: Env, context: ExecutionContext) async throws -> Response {
    Response("\(request.signal?.isAborted.description ?? "none")")
  }
}

@Suite struct AbortSignals {
  @Test func callsEveryListenerOnce() throws {
    let controller = try AbortController()
    var calls: [String] = []
    try controller.signal.onAbort { calls.append("a") }
    try controller.signal.onAbort { calls.append("b") }
    #expect(!controller.signal.isAborted)
    #expect(calls.isEmpty)
    try controller.abort()
    try controller.abort()
    #expect(controller.signal.isAborted)
    #expect(calls == ["a", "b"])
    try controller.signal.onAbort { calls.append("late") }
    #expect(calls == ["a", "b", "late"])
  }

  @Test func followsAnyOfTheSignals() throws {
    let (first, second) = (try AbortController(), try AbortController())
    let either = try AbortSignal.any([first.signal, second.signal])
    #expect(!either.isAborted)
    try second.abort()
    #expect(either.isAborted)
    #expect(!first.signal.isAborted)
    #expect(try !AbortSignal.any([]).isAborted)
  }

  // ランタイムは、受け取ったリクエストの signal をそのまま渡しても無視する。
  @Test func wrapsTheSignalForTheRuntime() async throws {
    let service = evaluate("{ async fetch(request, options) { this.signal = options.signal; options.signal?.throwIfAborted(); return new Response('ok'); } }")
    let fetcher = Fetcher(object: service)
    let request = try Request(url: "https://w.test/")
    _ = try await fetcher.fetch(request)
    #expect(service.signal.isUndefined)

    let controller = try AbortController()
    #expect(try await fetcher.fetch(request, signal: controller.signal).text == "ok")
    #expect(service.signal.object != controller.signal.object)
    try controller.abort()
    #expect(service.signal.object?.aborted.boolean == true)
    await #expect { try await fetcher.fetch(request, timeout: .seconds(60), signal: controller.signal) } throws: { error in
      guard case .javaScript("AbortError", _)? = error as? WorkersError else { return false }
      return true
    }
  }

  @Test func givesTheSignalOfTheRequest() async throws {
    let fetch = Watching.handlers(for: Watching())["fetch"].function!
    let context = JSObject()
    for (request, expected) in [("new Request('https://w.test/')", "false"), ("new Request('https://w.test/', { signal: AbortSignal.abort() })", "true")] {
      let response = try await JSPromise(from: fetch(evaluate(request), JSObject(), context))!.value().object!
      #expect(try await Response(response).text == expected)
    }
    #expect(try Request(url: "https://w.test/").signal == nil)
  }
}
