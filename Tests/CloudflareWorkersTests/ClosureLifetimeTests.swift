import JavaScriptEventLoop
import JavaScriptKit
import Testing

@testable import CloudflareWorkers

/// Frees what JavaScript can no longer reach, and runs the finalizers.
private func collectGarbage() async throws {
  _ = try await JSPromise(evaluate("""
    (async () => {
      process.getBuiltinModule("v8").setFlagsFromString("--expose-gc");
      const gc = process.getBuiltinModule("vm").runInNewContext("gc");
      for (let i = 0; i < 5; i++) { await new Promise((done) => setTimeout(done, 1)); gc(); }
      await new Promise((done) => setTimeout(done, 1));
    })()
    """))!.value()
}

private final class Marker {
  let onEnd: () -> Void
  init(_ onEnd: @escaping () -> Void) { self.onEnd = onEnd }
  deinit { onEnd() }
}

// ほかのテストも同時に関数を作るので、全体の数ではなく、1 つずつ解放されたかで確かめる。
@Suite struct ClosureLifetimes {
  // JavaScriptKit 0.65.0 までは、呼ばれなかったほうの関数が残り、await のたびにメモリーが増えた。
  @Test func freesBothFunctionsOfAnAwait() async throws {
    let object = evaluate("""
      { refs: [], watch(p) { p.then = (a, b) => { this.refs.push(new WeakRef(a), new WeakRef(b)); return Promise.prototype.then.call(p, a, b); }; return p; },
        ok() { return this.watch(Promise.resolve(1)); }, fail() { return this.watch(Promise.reject(new Error("x"))); },
        left() { return this.refs.filter((r) => r.deref()).length; } }
      """)
    let value = try await object.callAsync("ok")
    #expect(value.number == 1)
    await #expect(throws: WorkersError.javaScript(name: "Error", message: "x")) { _ = try await object.callAsync("fail") }
    try await collectGarbage()
    #expect(object.refs.length.number == 4)
    #expect(object.left!().number == 0)
  }

  @Test func freesWhatNeverRan() async throws {
    var ended = 0
    let refusing = evaluate("{ storage: {}, blockConcurrencyWhile: async () => { throw new Error('no'); } }")
    func block() async throws {
      let marker = Marker { ended += 1 }
      let state = try DurableObjectState(object: refusing, transact: evaluate("{ f() { throw new Error('no'); } }")["f"].function!)
      await #expect(throws: WorkersError.self) { try await state.blockConcurrency { withExtendedLifetime(marker) {} } }
      #expect(throws: WorkersError.javaScript(name: "Error", message: "no")) { try state.storage.transaction { withExtendedLifetime(marker) {} } }
    }
    try await block()
    try await collectGarbage()
    #expect(ended == 1)
  }

  // ほとんどのリクエストでは、切断が起きないまま終わる。
  @Test func freesAListenerOfASignalThatWasNeverAborted() async throws {
    var ended = 0
    func watch() throws {
      let marker = Marker { ended += 1 }
      let request = evaluate("new Request('https://w.test/')")
      try AbortSignal(request.signal.object!).onAbort { withExtendedLifetime(marker) {} }
    }
    try watch()
    #expect(ended == 0)
    try await collectGarbage()
    #expect(ended == 1)
  }

  // 追い出された Durable Object は、JavaScript がハンドラーを手放したら解放する。
  @Test func freesADurableObjectThatJavaScriptDropped() async throws {
    var ended = 0
    let holder = JSObject()
    func start(_ name: String) {
      let object = Watched(state: nil)
      object.marker = Marker { ended += 1 }
      holder[name] = .object(handlers(for: object, named: name))
    }
    start("a")
    start("b")
    holder["b"] = .undefined
    try await collectGarbage()
    #expect(ended == 1)
    let response = try await holder["a"].object!.callAsync("fetch", [evaluate("new Request('https://a.test/')")])
    #expect(response.object?["status"].number == 200)
    holder["a"] = .undefined
    try await collectGarbage()
    #expect(ended == 2)
  }
}

private final class Watched: DurableObject {
  var marker: Marker?

  init(state: DurableObjectState?) {}
  convenience init(state: DurableObjectState, env: Env) { self.init(state: state) }
  func fetch(_ request: Request) async throws -> Response { Response("") }
}
