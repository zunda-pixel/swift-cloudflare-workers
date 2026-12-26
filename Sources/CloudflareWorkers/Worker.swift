public import HTTPTypes
import JavaScriptEventLoop
import JavaScriptKit

/// The entry point of a Worker. Mark the conforming type with `@main`.
public protocol Worker: Sendable {
  init()

  /// The Durable Objects of this Worker, by the class name in `wrangler.jsonc`.
  static var durableObjects: [String: any DurableObject.Type] { get }

  /// The workflows of this Worker, by the class name in `wrangler.jsonc`.
  static var workflows: [String: any Workflow.Type] { get }

  /// The longest body to read for this request, in bytes. `nil` means no limit, which is the default.
  ///
  /// This runs before the body is read. For a longer body, `responseToOversizedBody` answers instead of `fetch`.
  func maximumBodySize(for request: HTTPRequest) -> Int?

  /// The response to a request whose body is longer than `maximumBodySize`. The default is status 413 in plain text.
  func responseToOversizedBody(for request: HTTPRequest) -> Response

  /// The response to a request whose body cannot be read, for example because the client disconnected. The default is
  /// status 500 in plain text, after logging `error`.
  func responseToUnreadableBody(for request: HTTPRequest, error: WorkersError) -> Response

  /// Whether `fetch` gets the body of this request as `Request.stream` instead of `Request.body`. The default is `false`.
  ///
  /// `maximumBodySize` and `responseToUnreadableBody` do not apply then. Collect the body with `ByteStream.bytes(maximumSize:)`
  /// or count the bytes yourself where a client could send too many. If the client breaks off, reading throws in `fetch`.
  func streamsBody(of request: HTTPRequest) -> Bool

  nonisolated(nonsending) func fetch(
    _ request: Request,
    env: Env,
    context: ExecutionContext
  ) async throws -> Response

  /// Handles messages from a queue this Worker consumes.
  ///
  /// Returning acknowledges every message you did not retry. Throwing retries every message you did not acknowledge.
  nonisolated(nonsending) func queue(
    _ batch: MessageBatch,
    env: Env,
    context: ExecutionContext
  ) async throws

  /// Handles an email that Email Routing sends to this Worker. An email that you neither forward nor reject goes nowhere.
  ///
  /// If this throws, the server of the sender can deliver the email again later. Reject what fails every time.
  nonisolated(nonsending) func email(
    _ email: IncomingEmail,
    env: Env,
    context: ExecutionContext
  ) async throws

  /// Handles the logs of the Workers that have this one in `tail_consumers`.
  nonisolated(nonsending) func tail(
    _ events: [TailEvent],
    env: Env,
    context: ExecutionContext
  ) async throws

  /// Handles a call of a method that a class in `worker/index.js` exposes to other Workers.
  ///
  /// Throwing `WorkersError.javaScript` gives the caller an error with that name and message. The text of any other error
  /// reaches the caller too, as part of the message.
  nonisolated(nonsending) func rpc(
    _ call: RPCCall,
    env: Env,
    context: ExecutionContext
  ) async throws -> RPCValue

  /// Handles a cron trigger. Throwing marks the run as failed.
  nonisolated(nonsending) func scheduled(
    _ event: ScheduledEvent,
    env: Env,
    context: ExecutionContext
  ) async throws
}

extension Worker {
  public static var durableObjects: [String: any DurableObject.Type] { [:] }

  public static var workflows: [String: any Workflow.Type] { [:] }

  public func maximumBodySize(for request: HTTPRequest) -> Int? { nil }

  public func streamsBody(of request: HTTPRequest) -> Bool { false }

  public func responseToOversizedBody(for request: HTTPRequest) -> Response {
    Response("Content Too Large", status: .contentTooLarge)
  }

  public func responseToUnreadableBody(for request: HTTPRequest, error: WorkersError) -> Response {
    Console.error("Unreadable body: \(describe(error))")
    return Response("Internal Server Error", status: .internalServerError)
  }

  public nonisolated(nonsending) func queue(
    _ batch: MessageBatch,
    env: Env,
    context: ExecutionContext
  ) async throws {
    throw WorkersError.unhandledEvent("queue")
  }

  public nonisolated(nonsending) func email(
    _ email: IncomingEmail,
    env: Env,
    context: ExecutionContext
  ) async throws {
    throw WorkersError.unhandledEvent("email")
  }

  public nonisolated(nonsending) func tail(
    _ events: [TailEvent],
    env: Env,
    context: ExecutionContext
  ) async throws {
    throw WorkersError.unhandledEvent("tail")
  }

  public nonisolated(nonsending) func rpc(
    _ call: RPCCall,
    env: Env,
    context: ExecutionContext
  ) async throws -> RPCValue {
    throw WorkersError.unhandledEvent("rpc \(call.entrypoint).\(call.method)")
  }

  public nonisolated(nonsending) func scheduled(
    _ event: ScheduledEvent,
    env: Env,
    context: ExecutionContext
  ) async throws {
    throw WorkersError.unhandledEvent("scheduled")
  }

  public static func main() {
    guard fitsRuntime(JSObject.global["__swiftRuntime"]) else {
      // Embedded Swift does not print the message of `fatalError`.
      Console.error(
        "The JavaScript in worker/ does not fit this version of swift-cloudflare-workers. See \"Updating\" in its README.")
      fatalError()
    }
    JavaScriptEventLoop.installGlobalExecutor()
    JSObject.global["__swiftWorker"] = .object(handlers(for: Self()))
  }

  static func handlers(for worker: Self) -> JSObject {
    let handlers = JSObject()
    handlers["fetch"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        var failure: FailureMode?
        var request = Request(head: HTTPRequest(method: .get, scheme: nil, authority: nil, path: nil))
        do {
          let (object, env, context) = try unpack(arguments, event: "fetch")
          failure = context.failure
          request = Request(head: try Request.head(of: object))
          request.cf = CloudflareProperties(object["cf"].object)
          request.signal = object["signal"].object.map { AbortSignal($0) }
          do throws(WorkersError) {
            if worker.streamsBody(of: request.head) {
              request.stream = object["body"].object.map { ByteStream($0) }
            } else {
              request.body = try await readBody(of: object, limit: worker.maximumBodySize(for: request.head))
            }
          } catch .bodyTooLarge {
            return .object(worker.responseToOversizedBody(for: request.head).jsObject())
          } catch {
            return .object(worker.responseToUnreadableBody(for: request.head, error: error).jsObject())
          }
          let response = try await worker.fetch(request, env: env, context: context)
          return .object(context.failure.passesThrough ? try response.validJSObject() : response.jsObject())
        } catch {
          // The runtime goes to the origin only if it sees the error.
          if failure?.passesThrough == true, request.body.isEmpty, request.stream == nil { throw report(error, event: "fetch") }
          Console.error("Uncaught error: \(describe(error))")
          return .object(Response("Internal Server Error", status: .internalServerError).jsObject())
        }
      })
    handlers["queue"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        do {
          let (batch, env, context) = try unpack(arguments, event: "queue")
          try await worker.queue(MessageBatch(batch), env: env, context: context)
        } catch {
          throw report(error, event: "queue")
        }
        return .undefined
      })
    handlers["email"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        do {
          let (email, env, context) = try unpack(arguments, event: "email")
          try await worker.email(IncomingEmail(email), env: env, context: context)
        } catch {
          throw report(error, event: "email")
        }
        return .undefined
      })
    handlers["tail"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        do {
          let (list, env, context) = try unpack(arguments, event: "tail")
          var events: [TailEvent] = []
          for event in objects(in: .object(list)) { events.append(try TailEvent(event)) }
          try await worker.tail(events, env: env, context: context)
        } catch {
          throw report(error, event: "tail")
        }
        return .undefined
      })
    handlers["scheduled"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        do {
          let (event, env, context) = try unpack(arguments, event: "scheduled")
          try await worker.scheduled(ScheduledEvent(event), env: env, context: context)
        } catch {
          throw report(error, event: "scheduled")
        }
        return .undefined
      })
    handlers["rpc"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        do {
          guard arguments.count >= 5, let env = arguments[3].object, let context = arguments[4].object else {
            throw WorkersError.unexpectedValue("rpc")
          }
          let call = try RPCCall(entrypoint: arguments[0], method: arguments[1], arguments: arguments[2])
          return try await worker.rpc(call, env: Env(object: env), context: ExecutionContext(object: context)).javaScriptValue()
        } catch {
          return try fail(with: error, in: "rpc \(arguments.first?.string ?? "")")
        }
      })
    handlers["workflow"] = .object(
      JSClosure.async { arguments throws(JSException) -> JSValue in
        let name = arguments.first?.string ?? ""
        do {
          guard arguments.count >= 4, let type = workflows[name], let event = arguments[1].object, let step = arguments[2].object,
            let env = arguments[3].object
          else { throw WorkersError.unhandledEvent("workflow \(name)") }
          let output = try await type.init(env: Env(object: env)).run(WorkflowEvent(event), step: WorkflowStep(object: step))
          return try output.map(parseJSON) ?? .undefined
        } catch {
          return try fail(with: error, in: name)
        }
      })
    handlers["durableObject"] = .object(
      JSClosure { arguments in
        guard arguments.count >= 4, let name = arguments[0].string, let type = durableObjects[name],
          let context = arguments[1].object, let env = arguments[2].object, let transact = arguments[3].function,
          let state = try? DurableObjectState(object: context, transact: transact)
        else {
          Console.error("No Durable Object named \(arguments.first?.string ?? "")")
          return .undefined
        }
        return .object(start(type.init(state: state, env: Env(object: env)), state: context, named: name).jsObject)
      })
    return handlers
  }
}

/// Whether `worker.js` has the version that this code was written for.
func fitsRuntime(_ runtime: JSValue) -> Bool { runtime.object?["version"].number == 1 }

private func unpack(_ arguments: [JSValue], event: String) throws(WorkersError) -> (JSObject, Env, ExecutionContext) {
  guard arguments.count >= 3, let subject = arguments[0].object, let env = arguments[1].object,
    let context = arguments[2].object
  else { throw .unexpectedValue(event) }
  return (subject, Env(object: env), ExecutionContext(object: context))
}

func report(_ error: any Error, event: String) -> JSException {
  let message = "Uncaught error in \(event): \(describe(error))"
  Console.error(message)
  return JSException(message: message)
}
