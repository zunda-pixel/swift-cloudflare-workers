public import HTTPTypes
import JavaScriptEventLoop
import JavaScriptKit

/// An object with its own storage, which one instance handles at a time.
///
/// List the type in `Worker.durableObjects` and export a class of the same name from `worker/index.js`.
public protocol DurableObject: AnyObject {
  init(state: DurableObjectState, env: Env)

  /// Runs once after `init`, before the first request or alarm, for example to create tables. The default does nothing.
  ///
  /// Other events wait for it, up to 30 seconds. If it throws, the runtime resets the object, and the next event starts a
  /// new one.
  nonisolated(nonsending) func prepare() async throws

  /// Handles a request sent through `DurableObjectNamespace`.
  ///
  /// Other requests can run while this one waits at an `await`. Read, change and write the storage without an `await`
  /// in between.
  nonisolated(nonsending) func fetch(_ request: Request) async throws -> Response

  /// Whether `fetch` gets the body of this request as `Request.stream` instead of `Request.body`. The default is `false`.
  func streamsBody(of request: HTTPRequest) -> Bool

  /// Handles a call of a method that `worker/index.js` exposes for this class. See `Worker.rpc`.
  nonisolated(nonsending) func rpc(_ call: RPCCall) async throws -> RPCValue

  /// Handles a message to a socket from `DurableObjectState.acceptWebSocket`.
  nonisolated(nonsending) func webSocketMessage(_ socket: WebSocket, _ message: WebSocketMessage) async throws

  /// Runs when the other side closed a socket, or when the connection broke. The default closes this side too, with the same
  /// code. If you write your own, call `socket.close(replyingTo: close)` in it.
  nonisolated(nonsending) func webSocketClose(_ socket: WebSocket, _ close: WebSocketClose) async throws

  /// Runs when a socket failed with an error. The default logs it.
  nonisolated(nonsending) func webSocketError(_ socket: WebSocket, _ error: WorkersError) async throws

  /// Runs at the time given to `DurableObjectStorage.setAlarm`. Throwing runs it again later, a limited number of times.
  nonisolated(nonsending) func alarm() async throws

  /// Like `alarm()`, which the default calls, but tells whether this is a retry.
  nonisolated(nonsending) func alarm(_ event: AlarmEvent) async throws
}

extension DurableObject {
  public nonisolated(nonsending) func prepare() async throws {}

  public func streamsBody(of request: HTTPRequest) -> Bool { false }

  public nonisolated(nonsending) func rpc(_ call: RPCCall) async throws -> RPCValue {
    throw WorkersError.unhandledEvent("rpc \(call.entrypoint).\(call.method)")
  }

  public nonisolated(nonsending) func webSocketMessage(_ socket: WebSocket, _ message: WebSocketMessage) async throws {
    throw WorkersError.unhandledEvent("webSocketMessage")
  }

  public nonisolated(nonsending) func webSocketClose(_ socket: WebSocket, _ close: WebSocketClose) async throws {
    try socket.close(replyingTo: close)
  }

  public nonisolated(nonsending) func webSocketError(_ socket: WebSocket, _ error: WorkersError) async throws {
    Console.error("Error of a WebSocket: \(describe(error))")
  }

  public nonisolated(nonsending) func alarm(_ event: AlarmEvent) async throws {
    try await alarm()
  }

  public nonisolated(nonsending) func alarm() async throws {
    throw WorkersError.unhandledEvent("alarm")
  }
}

/// A run of an alarm.
public struct AlarmEvent: Sendable, Equatable {
  /// How often this alarm has failed before. The runtime gives up after 6 retries. `nil` if the runtime does
  /// not tell.
  public let retryCount: Int?
  /// When the run was due, in milliseconds since 1970. `nil` if the runtime does not tell.
  public let scheduledTimeMilliseconds: Int64?

  init(_ info: JSObject?) {
    retryCount = info?["retryCount"].integer.flatMap { Int(exactly: $0) }
    scheduledTimeMilliseconds = info?["scheduledTime"].integer
  }
}

/// What a Durable Object knows about itself.
public struct DurableObjectState {
  let object: JSObject
  public let storage: DurableObjectStorage

  init(object: JSObject, transact: JSObject) throws(WorkersError) {
    guard let storage = object["storage"].object else { throw .unexpectedValue("DurableObjectState") }
    self.object = object
    self.storage = DurableObjectStorage(object: storage, transact: transact)
  }

  public var id: DurableObjectID {
    get throws(WorkersError) {
      guard let id = object["id"].object else { throw .unexpectedValue("DurableObjectState") }
      return try DurableObjectID(id)
    }
  }

  /// Runs `operation` while all other events of this object wait, up to 30 seconds.
  ///
  /// Use it where the storage must not change during a call to the outside. The storage alone needs no protection as long as
  /// there is no `await` in between. If `operation` throws, the runtime resets the object and the current request fails, so
  /// catch what you expect.
  public func blockConcurrency(_ operation: @escaping () async throws -> Void) async throws(WorkersError) {
    try await object.blockConcurrency("blockConcurrency", operation)
  }
}

extension JSObject {
  /// Runs `operation` in `blockConcurrencyWhile` of the state of a Durable Object.
  fileprivate func blockConcurrency(_ name: String, _ operation: @escaping () async throws -> Void) async throws(WorkersError) {
    let closure = JSOneshotClosure.async { _ throws(JSException) -> JSValue in
      do {
        try await operation()
      } catch {
        throw report(error, event: name)
      }
      return .undefined
    }
    _ = try await callAsync("blockConcurrencyWhile", [closure])
  }
}

/// Runs `prepare` and then gives the handlers. The runtime holds other events back meanwhile.
func start(_ instance: any DurableObject, state: JSObject, named name: String) -> JSPromise {
  JSPromise.async { () throws(JSException) -> JSValue in
    do {
      try await state.blockConcurrency("\(name).prepare") { try await instance.prepare() }
    } catch {
      throw JSException(message: "\(describe(error))")
    }
    return .object(handlers(for: instance, named: name))
  }
}

/// Calls only requirements of the protocol, because Embedded Swift cannot call its extensions on an existential.
func handlers(for instance: any DurableObject, named name: String) -> JSObject {
  let handlers = JSObject()
  handlers["fetch"] = .object(
    JSClosure.async { arguments throws(JSException) -> JSValue in
      do {
        guard let object = arguments.first?.object else { throw WorkersError.unexpectedValue("fetch") }
        var request = Request(head: try Request.head(of: object))
        request.signal = object["signal"].object.map { AbortSignal($0) }
        if instance.streamsBody(of: request.head) {
          request.stream = object["body"].object.map { ByteStream($0) }
        } else {
          request.body = try await readBody(of: object, limit: nil)
        }
        return .object(try await instance.fetch(request).jsObject())
      } catch {
        throw report(error, event: "\(name).fetch")
      }
    })
  handlers["rpc"] = .object(
    JSClosure.async { arguments throws(JSException) -> JSValue in
      do {
        guard arguments.count >= 2 else { throw WorkersError.unexpectedValue("rpc") }
        return try await instance.rpc(RPCCall(entrypoint: .string(name), method: arguments[0], arguments: arguments[1])).javaScriptValue()
      } catch {
        return try fail(with: error, in: "\(name).rpc")
      }
    })
  handlers["webSocketMessage"] = webSocketHandler("\(name).webSocketMessage") { socket, arguments in
    try await instance.webSocketMessage(socket, WebSocketMessage(arguments[1]))
  }
  handlers["webSocketClose"] = webSocketHandler("\(name).webSocketClose") { socket, arguments in
    guard arguments.count >= 4 else { throw WorkersError.unexpectedValue("webSocketClose") }
    try await instance.webSocketClose(socket, WebSocketClose(code: arguments[1], reason: arguments[2], wasClean: arguments[3]))
  }
  handlers["webSocketError"] = webSocketHandler("\(name).webSocketError") { socket, arguments in
    try await instance.webSocketError(socket, WorkersError(arguments[1]))
  }
  handlers["alarm"] = .object(
    JSClosure.async { arguments throws(JSException) -> JSValue in
      do {
        try await instance.alarm(AlarmEvent(arguments.first?.object))
      } catch {
        throw report(error, event: "\(name).alarm")
      }
      return .undefined
    })
  return handlers
}

private func webSocketHandler(_ name: String, _ handle: @escaping (WebSocket, [JSValue]) async throws -> Void) -> JSValue {
  .object(
    JSClosure.async { arguments throws(JSException) -> JSValue in
      do {
        guard arguments.count >= 2, let socket = arguments[0].object else { throw WorkersError.unexpectedValue(name) }
        try await handle(WebSocket(socket), arguments)
      } catch {
        throw report(error, event: name)
      }
      return .undefined
    })
}

/// The Durable Objects of one class.
public struct DurableObjectNamespace {
  let object: JSObject

  /// The object with this name. It is created when it first receives a request.
  ///
  /// `locationHint` says where to create it, and changes nothing for one that exists.
  public func object(named name: String, locationHint: LocationHint? = nil) throws(WorkersError) -> Fetcher {
    let options = makeObject(["locationHint": locationHint?.rawValue])
    guard let stub = try object.call("getByName", [name, options]).object else { throw .unexpectedValue("getByName") }
    return Fetcher(object: stub)
  }

  public func object(_ id: DurableObjectID, locationHint: LocationHint? = nil) throws(WorkersError) -> Fetcher {
    let options = makeObject(["locationHint": locationHint?.rawValue])
    guard let stub = try object.call("get", [id.object, options]).object else { throw .unexpectedValue("get") }
    return Fetcher(object: stub)
  }

  /// The ID that always belongs to this name.
  public func id(named name: String) throws(WorkersError) -> DurableObjectID {
    guard let id = try object.call("idFromName", [name]).object else { throw .unexpectedValue("idFromName") }
    return try DurableObjectID(id)
  }

  /// The ID for the text of an earlier one. Throws `.javaScript` for any other text, and for an ID of another class.
  public func id(from string: String) throws(WorkersError) -> DurableObjectID {
    guard let id = try object.call("idFromString", [string]).object else { throw .unexpectedValue("idFromString") }
    return try DurableObjectID(id)
  }

  /// A new ID that nobody can guess. Store its `string`, because no name leads to it.
  public func newUniqueID() throws(WorkersError) -> DurableObjectID {
    guard let id = try object.call("newUniqueId").object else { throw .unexpectedValue("newUniqueId") }
    return try DurableObjectID(id)
  }

  /// The objects that run and store data only within a jurisdiction. The same name leads to another object there.
  public func jurisdiction(_ jurisdiction: Jurisdiction) throws(WorkersError) -> DurableObjectNamespace {
    guard let namespace = try object.call("jurisdiction", [jurisdiction.rawValue]).object else {
      throw .unexpectedValue("jurisdiction")
    }
    return DurableObjectNamespace(object: namespace)
  }

  /// Where to create an object, such as `"apac"`.
  /// See [the list](https://developers.cloudflare.com/durable-objects/reference/data-location/#provide-a-location-hint).
  public struct LocationHint: ExpressibleByStringLiteral, Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
  }

  /// A jurisdiction, such as `"eu"`.
  /// See [the list](https://developers.cloudflare.com/durable-objects/reference/data-location/#restrict-durable-objects-to-a-jurisdiction).
  public struct Jurisdiction: ExpressibleByStringLiteral, Equatable, Sendable {
    public let rawValue: String

    public init(_ rawValue: String) { self.rawValue = rawValue }
    public init(stringLiteral value: String) { rawValue = value }
  }
}

/// Identifies a Durable Object of one class.
public struct DurableObjectID: Equatable, CustomStringConvertible {
  let object: JSObject
  /// 64 hexadecimal digits. Store it and pass it to `DurableObjectNamespace.id(from:)` later.
  public let string: String
  /// The name it was made from, if the runtime knows it.
  public let name: String?

  public var description: String { string }

  init(_ object: JSObject) throws(WorkersError) {
    guard let string = try object.call("toString").string else { throw .unexpectedValue("DurableObjectId") }
    self.object = object
    self.string = string
    name = object["name"].string
  }

  public static func == (a: Self, b: Self) -> Bool { a.string == b.string }
}

/// The storage of a Durable Object whose class is in `new_sqlite_classes`.
public struct DurableObjectStorage {
  let object: JSObject
  let transact: JSObject

  /// The value for a key, as JSON. It also reads values that a JavaScript class stored, if JSON can represent them.
  public func json(_ key: String) throws(WorkersError) -> String? {
    let value = try values().call("get", [key])
    guard !value.isUndefined else { return nil }
    guard let json = try stringifyJSON(value) else { throw .unexpectedValue("storage.\(key)") }
    return json
  }

  /// Stores the JavaScript value that `json` describes, so a JavaScript class can read it too.
  public func putJSON(_ key: String, _ json: String) throws(WorkersError) {
    _ = try values().call("put", [key, try parseJSON(json)])
  }

  /// Returns whether there was a value.
  @discardableResult
  public func delete(_ key: String) throws(WorkersError) -> Bool {
    try values().call("delete", [key]).boolean ?? false
  }

  public struct Entry: Sendable, Equatable {
    public let key: String
    public let json: String
  }

  /// The values as JSON, in the order of the keys. Set a `limit` where there can be many, because all of them are read into
  /// memory.
  ///
  /// - Parameters:
  ///   - start: The first key to read.
  ///   - startAfter: Reads what follows this key, instead of `start`. Pass the last key of a page to read the next one.
  ///   - end: Reads only what is before this key.
  ///   - reverse: Reads from the last key to the first.
  public func list(
    prefix: String? = nil, start: String? = nil, startAfter: String? = nil, end: String? = nil, reverse: Bool = false, limit: Int? = nil
  ) throws(WorkersError) -> [Entry] {
    let options = makeObject([
      "prefix": prefix, "start": start, "startAfter": startAfter, "end": end, "reverse": reverse, "limit": limit,
    ])
    guard let array = try JSObject.global.Array.object?.call("from", [try values().call("list", [options])]).object else {
      throw .unexpectedValue("storage.list")
    }
    var entries: [Entry] = []
    for index in 0..<Int(array.length.number ?? 0) {
      guard let entry = array[index].object, let key = entry[0].string else { throw .unexpectedValue("storage.list") }
      guard let json = try stringifyJSON(entry[1]) else { throw .unexpectedValue("storage.\(key)") }
      entries.append(Entry(key: key, json: json))
    }
    return entries
  }

  /// Runs one SQL statement on the database of this object and reads all rows.
  ///
  /// The class must be in `new_sqlite_classes`. In a text with several statements, the values and the rows belong to the last
  /// one, and what the first ones wrote stays if a later one fails.
  ///
  /// There is no `await`, so no other event runs in between. Use `transaction` instead of `BEGIN`.
  @discardableResult
  public func run(_ statement: SQLStatement) throws(WorkersError) -> DurableObjectQueryResult {
    var arguments: [any ConvertibleToJSValue] = [statement.sql]
    for binding in statement.bindings { arguments.append(try binding.javaScriptValue()) }
    guard let cursor = try object.property("sql").object?.call("exec", arguments).object, let names = cursor["columnNames"].object,
      let array = try cursor.call("raw").object?.call("toArray").object
    else { throw .unexpectedValue("storage.sql") }
    var columns: [String] = []
    for index in 0..<Int(names.length.number ?? 0) { columns.append(names[index].string ?? "") }
    var rows: [SQLRow] = []
    for index in 0..<Int(array.length.number ?? 0) {
      guard let row = array[index].object else { throw .unexpectedValue("storage.sql") }
      var values: [SQLValue] = []
      for column in columns.indices { values.append(try SQLValue(row[column])) }
      rows.append(SQLRow(columns: columns, values: values))
    }
    return DurableObjectQueryResult(
      rows: rows, rowsRead: cursor["rowsRead"].integer ?? 0, rowsWritten: cursor["rowsWritten"].integer ?? 0)
  }

  /// The size of the database in bytes. It includes the values of `putJSON`.
  public var databaseSize: Int64 {
    get throws(WorkersError) {
      guard let size = try object.property("sql").object?.property("databaseSize").integer else { throw .unexpectedValue("storage.sql") }
      return size
    }
  }

  /// Deletes everything this object stores: tables, values and the alarm. An object that stores nothing costs nothing.
  ///
  /// `prepare` does not run again for the instance in memory. Make the tables again if it handles more requests.
  /// The alarm stays if `compatibility_date` is before 2026-02-24.
  public func deleteAll() async throws(WorkersError) {
    _ = try await object.callAsync("deleteAll")
  }

  /// Undoes every write in `body` if it throws.
  public func transaction<Value>(_ body: () throws -> Value) throws -> Value {
    var result: Result<Value, any Error>?
    do {
      try withoutActuallyEscaping(body) { body in
        let closure = JSOneshotClosure { _ in
          let outcome = Result { try body() }
          result = outcome
          if case .failure(let error) = outcome { return JSError(message: "\(describe(error))").jsValue }
          return .undefined
        }
        // It frees itself only when it is called.
        defer { closure.release() }
        _ = try transact.throws(object, closure)
      }
    } catch {
      if case .failure(let error) = result { throw error }
      throw WorkersError((error as? JSException)?.thrownValue ?? .undefined)
    }
    guard let result else { throw WorkersError.unexpectedValue("transactionSync") }
    return try result.get()
  }

  /// Runs `DurableObject.alarm` at this time, in milliseconds since 1970. It replaces an earlier alarm.
  ///
  /// A time in the past runs it right away. The runtime refuses zero and negative times.
  public func setAlarm(atMilliseconds time: Int64) async throws(WorkersError) {
    _ = try await object.callAsync("setAlarm", [Double(time)])
  }

  public func alarmMilliseconds() async throws(WorkersError) -> Int64? {
    try await object.callAsync("getAlarm").integer
  }

  public func deleteAlarm() async throws(WorkersError) {
    _ = try await object.callAsync("deleteAlarm")
  }

  private func values() throws(WorkersError) -> JSObject {
    guard let values = try object.property("kv").object else { throw .unexpectedValue("storage.kv") }
    return values
  }
}

/// What a statement on the storage of a Durable Object returned.
public struct DurableObjectQueryResult: Sendable, Equatable {
  public let rows: [SQLRow]
  /// Cloudflare bills the rows that were read and written.
  public let rowsRead: Int64
  public let rowsWritten: Int64
}
