import CloudflareWorkers

struct NotAllowed: Error {}

@main
struct App: Worker {
  static var durableObjects: [String: any DurableObject.Type] { ["Counter": Counter.self] }
  static var workflows: [String: any Workflow.Type] { ["Signup": Signup.self] }

  func maximumBodySize(for request: HTTPRequest) -> Int? { 200_000 }

  func streamsBody(of request: HTTPRequest) -> Bool { request.path?.hasPrefix("/stream/") == true }

  func fetch(_ request: Request, env: Env, context: ExecutionContext) async throws -> Response {
    switch (request.method, request.path) {
    case (.get, "/"):
      return Response("\(try env.string("GREETING")), \(request.query("name") ?? "world")")

    case (.get, "/variables"):
      return Response(env.variables.keys.sorted().joined(separator: ","))

    case (.get, "/kv"):
      let key = request.query("key") ?? "default"
      guard let value = try await env.kv(.cache).get(key) else { return Response("Not Found", status: .notFound) }
      return Response(value)

    case (.put, "/kv"):
      try await env.kv(.cache).put(request.query("key") ?? "default", request.text, expirationTTL: 60)
      return Response(status: .noContent)

    case (.get, "/kv/metadata"):
      return Response(try await checkKV(env.kv(.cache)))

    case (.post, "/echo"):
      return Response(headers: request.headers, body: request.body)

    case (.get, "/proxy"):
      let upstream = try Request(url: request.query("url") ?? "")
      return try await Fetcher.global.fetch(upstream)

    case (.get, "/follow"):
      let upstream = try Request(url: request.query("url") ?? "")
      return try await Fetcher.global.fetch(upstream, followsRedirects: true, cf: #"{"cacheTtl":0}"#)

    case (.get, "/cache"):
      let cache = try Cache.default
      let key = try Request(url: "https://cache.local/\(request.query("key") ?? "")")
      if let stored = try await cache.match(key) { return Response("stored \(stored.text)") }
      var response = Response("値")
      response.headers[.cacheControl] = "max-age=60"
      try await cache.put(key, response)
      let other = try await Cache.named("other").match(key)
      let part = try await cache.match(Request(url: key.url, headers: [.range: "bytes=0-1"]))
      return Response("new \(other == nil) \(part?.status.code ?? 0) \(part?.body.count ?? 0)")

    case (.get, "/client"):
      try context.passThroughOnException()
      return Response("\(request.cf != nil) \((request.cf?.colo ?? "").isEmpty)")

    case (.get, "/later"):
      let cache = try env.kv(.cache)
      let id = request.query("id") ?? ""
      try context.waitUntil { try await cache.put("later-\(id)", "done \(id)") }
      return Response("accepted \(id)")

    case (.post, "/jobs/batch"):
      let names = request.text.split(separator: ",").map { String($0) }
      try await env.queue(.jobs).sendBatch(names.map { OutgoingMessage(.text($0), delaySeconds: 1) })
      return Response("queued", status: .accepted)

    case (.post, "/jobs"):
      try await env.queue(.jobs).send(.text(request.text))
      return Response("queued", status: .accepted)

    case (.get, "/count/socket"), (.post, "/count"), (.post, "/count/fail"), (.post, "/count/later"), (.post, "/count/trap"), (.get, "/count"):
      let counter = try env.durableObjects(.counters).object(named: request.query("name") ?? "default")
      return try await counter.fetch(request)

    case (.post, "/stream/count"):
      return try await env.durableObjects(.counters).object(named: "stream").open(request).response

    case (.get, "/count/storage"):
      return try await env.durableObjects(.counters).object(named: "storage", locationHint: "weur").fetch(request)

    case (.get, "/count/ids"):
      let counters = try env.durableObjects(.counters)
      let named = try counters.id(named: "a")
      let unique = try counters.newUniqueID()
      let byID = try await counters.object(counters.id(from: unique.string)).fetch(Request(url: "https://counter/count"))
      let isInvalid = (try? counters.id(from: "zz")) == nil
      return Response("\(try counters.id(from: named.string) == named) \(named.string.count) \(unique != named) \(byID.text) \(isInvalid)")

    case (.get, "/limited"):
      return Response(status: try await env.rateLimiter(.limiter).allows(request.query("key") ?? "") ? .ok : .tooManyRequests)

    case (.get, "/abort"):
      return Response(try await checkAbort(request, context: context))

    case (.get, "/watched"):
      return try watchClient(request, env: env, context: context)

    case (.get, "/slow"):
      let upstream = try Request(url: request.query("url") ?? "")
      return try await Fetcher.global.fetch(upstream, timeout: .milliseconds(10), maximumBodySize: 100)

    case (.get, "/d1"):
      return Response(try await checkD1(env.d1(.main)))

    case (.get, "/r2"):
      return Response(try await checkR2(env.r2(.files)))

    case (.get, "/file"):
      return try await serve("range", from: env.r2(.files), to: request)

    case (.get, "/bindings"):
      try env.analytics("REQUESTS").write(index: "a", blobs: [request.path], doubles: [1])
      let postgres = try env.hyperdrive("POSTGRES")
      let asset = try await env.service("ASSETS").fetch(Request(url: "https://assets.local/hello.txt"))
      let none = try await env.service("ASSETS").fetch(Request(url: "https://assets.local/none.txt"))
      return Response(
        "\(try env.json("LIMITS")) \(try !env.version("VERSION").id.isEmpty) \(postgres.user) \(postgres.database) \(postgres.port > 0) \(asset.status.code) \(asset.text) \(none.status.code)")

    case (.post, "/mail"):
      var message = EmailMessage(from: EmailAddress("app@example.com", name: "アプリ"), subject: "件名", text: request.text)
      message.attachments = [.init(filename: "a.txt", contentType: "text/plain", content: request.body)]
      try await env.email("MAIL").send(message, to: ["user@example.com"])
      return Response("sent")

    case (.post, "/signup"):
      let instance = try await env.workflow("SIGNUP").create(id: request.query("id"), payload: "\"\(request.text)\"")
      return Response(instance.id, status: .accepted)

    case (.post, "/signup/confirm"):
      try await env.workflow("SIGNUP").instance(request.query("id") ?? "").send(type: "confirmed", payload: #"{"ok":true}"#)
      return Response("sent")

    case (.post, "/signup/pause"):
      try await env.workflow("SIGNUP").instance(request.query("id") ?? "").pause()
      return Response("paused")

    case (.post, "/signup/resume"):
      try await env.workflow("SIGNUP").instance(request.query("id") ?? "").resume()
      return Response("resumed")

    case (.get, "/signup"):
      let status = try await env.workflow("SIGNUP").instance(request.query("id") ?? "").status()
      return Response("\(status.name) \(status.output ?? "-") \(status.error ?? "-")")

    case (.post, "/form"), (.post, "/stream/form"):
      return try await answerForm(request)

    case (.post, "/stream/invert"):
      guard let source = request.stream else { return Response(status: .badRequest) }
      return Response(stream: try ByteStream { writer in
        for try await part in source { try await writer.write(part.map { ~$0 }) }
      })

    case (_, "/stream/later"), (_, "/stream/broken"), (_, "/stream/endless"), (_, "/stream/left"), (_, "/stream/short"), (_, "/stream/file"):
      return try await answerWithStream(request, env: env, context: context)

    case (.get, "/socket"):
      return try Response.webSocket(for: request) { socket, messages in
        for try await message in messages {
          if message == .text("stop") { return }
          if message == .text("fail") { throw NotAllowed() }
          try socket.send(message)
        }
        let cache = try env.kv(.cache)
        try context.waitUntil { try await cache.put("socket", "\(messages.close?.code ?? 0) \(messages.close?.reason ?? "")") }
      }

    case (.get, "/socket/client"):
      let socket = try await Fetcher.global.webSocket(Request(url: request.query("url") ?? ""))
      let messages = try socket.accept()
      try socket.send("一")
      try socket.send([0, 255])
      var answers: [WebSocketMessage] = []
      for try await message in messages {
        answers.append(message)
        if answers.count == 2 { try socket.send("stop") }
      }
      return Response("\(answers == [.text("一"), .bytes([0, 255])]) \(messages.close?.code ?? 0)")

    case (.post, "/tcp"):
      let socket = try TCPSocket.connect(host: "127.0.0.1", port: Int(request.query("port") ?? "") ?? 0)
      try await socket.opened()
      try await socket.write(request.body)
      var answer: [UInt8] = []
      while answer.count < request.body.count, let part = try await socket.read() { answer += part }
      try await socket.write("end")
      try await socket.finishWriting()
      while let part = try await socket.read() { answer += part }
      socket.close()
      return Response(body: answer)

    case (.post, "/tcp/stream"):
      let socket = try TCPSocket.connect(host: "127.0.0.1", port: Int(request.query("port") ?? "") ?? 0)
      try await socket.write(request.body)
      try await socket.finishWriting()
      return Response(stream: try await socket.stream())

    case (.get, "/tcp/refused"):
      var results: [String] = []
      let reading = try TCPSocket.connect(host: "127.0.0.1", port: 1)
      for _ in 0..<2 { do { results.append("\(try await reading.read()?.count ?? -1)") } catch { results.append("read") } }
      let passing = try TCPSocket.connect(host: "127.0.0.1", port: 1)
      // The connection has failed when this looks at it.
      _ = try await env.kv(.cache).get("none")
      do {
        _ = try await passing.stream()
        results.append("stream")
      } catch {
        results.append("failed")
      }
      return Response(results.joined(separator: " "))

    case (.get, "/page"):
      return try await rewrite(request.query("url") ?? "", name: request.query("name") ?? "", cache: env.kv(.cache))

    case (.get, "/page/empty"):
      return try HTMLRewriter().onEnd { try $0.append("end") }.transform(Response("", contentType: "text/html"))

    case (.get, "/page/broken"):
      return try breakPage()

    case (.get, "/page/invalid"):
      do {
        _ = try HTMLRewriter().onElement("a:hover") { _ in }
        return Response("accepted")
      } catch {
        return Response("refused")
      }

    case (.get, "/rpc"):
      return Response(try await checkRPC(env))

    case (.post, "/stream/image"):
      guard let (first, second) = try request.stream?.tee() else { return Response(status: .badRequest) }
      let images = try env.images("IMAGES")
      let info: Images.Info
      do {
        info = try await images.info(first)
      } catch {
        await second.cancel()
        throw error
      }
      let image = try await images.input(second).resized(width: 2).transformed(#"{"rotate":90}"#).output("image/webp")
      let headers: HTTPFields = [.contentType: image.contentType, .eTag: "\"\(info.format) \(info.width ?? 0)x\(info.height ?? 0)\""]
      return Response(headers: headers, stream: image.stream)

    case (.get, "/browser"):
      do {
        // This browser runs only at Cloudflare, so the test needs no Chrome.
        return Response("\(try await env.browser("BROWSER").run(.markdown, #"{"html":"<p>a</p>","browser":"kitesurf"}"#).status.code)")
      } catch .javaScript(_, let message) {
        return Response(message)
      }

    case (.get, "/isolate"):
      return Response(isolateID)

    case (.post, "/trap"):
      try await trap(request.query("kind"), env: env)
      return Response("not trapped")

    case (.get, "/fail"):
      throw NotAllowed()

    default:
      return Response("Not Found", status: .notFound)
    }
  }

  func queue(_ batch: MessageBatch, env: Env, context: ExecutionContext) async throws {
    let cache = try env.kv(.cache)
    for message in batch.messages {
      guard case .text(let name) = message.content else { continue }
      let job = Job(name)
      if job == .flaky && message.attempts == 1 {
        try message.retry()
        continue
      }
      try await cache.put("job-\(job.name)", "attempt \(message.attempts)")
    }
  }

  func email(_ email: IncomingEmail, env: Env, context: ExecutionContext) async throws {
    let subject = email.headers[HTTPField.Name("Subject")!] ?? ""
    if subject == "spam" { return try email.reject("no spam") }
    // An error would only make the sender try again.
    guard email.size <= 10_000 else { return try email.reject("too long") }
    let content = try await email.content()
    try await env.kv(.cache).put(
      "email", "\(email.from) \(email.to) \(subject) \(email.size == Int64(content.count)) \(content.suffix(6) == Array("本文".utf8)[...])")
  }

  func tail(_ events: [TailEvent], env: Env, context: ExecutionContext) async throws {
    for event in events where event.outcome != "ok" { Console.error(try event.json()) }
  }

  func rpc(_ call: RPCCall, env: Env, context: ExecutionContext) async throws -> RPCValue {
    switch (call.entrypoint, call.method) {
    case ("Tools", "echo"): return .array([.number(Double(call.arguments.count))] + call.arguments)
    case ("Tools", "fail"): throw WorkersError.javaScript(name: "NotFound", message: call[0].text ?? "none")
    default: throw WorkersError.unhandledEvent("rpc \(call.method)")
    }
  }

  func scheduled(_ event: ScheduledEvent, env: Env, context: ExecutionContext) async throws {
    try event.noRetry()
    try await env.kv(.cache).put("cron", event.cron)
  }
}

extension KVNamespace.Name {
  static let cache: Self = "CACHE"
}

extension D1Database.Name {
  static let main: Self = "DB"
}

extension R2Bucket.Name {
  static let files: Self = "FILES"
}

extension DurableObjectNamespace.Name {
  static let counters: Self = "COUNTERS"
}

extension RateLimiter.Name {
  static let limiter: Self = "LIMITER"
}

extension Queue.Name {
  static let jobs: Self = "JOBS"
}

struct Job: ExpressibleByStringLiteral, Equatable {
  let name: String

  init(_ name: String) { self.name = name }
  init(stringLiteral value: String) { name = value }

  static let flaky: Job = "flaky"
}
