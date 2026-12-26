import JavaScriptKit

/// Tells that work is no longer wanted, for example because the client has left. Valid only while its request is being
/// handled.
public struct AbortSignal {
  let object: JSObject

  init(_ object: JSObject) { self.object = object }

  public var isAborted: Bool { object["aborted"].boolean ?? false }

  /// Runs `operation` once when the signal is aborted, or right away if it already is.
  ///
  /// When the client has left, the runtime can drop what is still running. Put work that must finish into
  /// `ExecutionContext.waitUntil`, which you can call in `operation`.
  ///
  /// Do not use this signal, or the `Request` that has it, in `operation`. Unless the signal is aborted, which is rare, both stay
  /// in memory for good then, with the body of the request. Copy what you need before.
  public func onAbort(_ operation: @escaping () -> Void) throws(WorkersError) {
    if isAborted { return operation() }
    let listener = JSClosure { _ in
      operation()
      return .undefined
    }
    _ = try object.call("addEventListener", ["abort", listener, makeObject(["once": true])])
  }

  /// A signal that is aborted as soon as one of `signals` is.
  public static func any(_ signals: [AbortSignal]) throws(WorkersError) -> AbortSignal {
    let list = JSObject.global.Array.function!.new()
    for (index, signal) in signals.enumerated() { list[index] = .object(signal.object) }
    guard let signal = try JSObject.global.AbortSignal.object?.call("any", [list]).object else {
      throw .unexpectedValue("AbortSignal.any")
    }
    return AbortSignal(signal)
  }

  static func timeout(_ duration: Duration) throws(WorkersError) -> AbortSignal {
    guard let signal = try JSObject.global.AbortSignal.object?.call("timeout", [duration.milliseconds]).object else {
      throw .unexpectedValue("AbortSignal.timeout")
    }
    return AbortSignal(signal)
  }
}

// `Request` is `Sendable`. See `ByteStream`.
extension AbortSignal: @unchecked Sendable {}

/// Makes an `AbortSignal` that you abort yourself.
public struct AbortController {
  let object: JSObject
  public let signal: AbortSignal

  public init() throws(WorkersError) {
    guard let object = JSObject.global.AbortController.function?.new(), let signal = object["signal"].object else {
      throw .unexpectedValue("AbortController")
    }
    self.object = object
    self.signal = AbortSignal(signal)
  }

  /// Aborts the signal. Only the first call has an effect.
  public func abort() throws(WorkersError) {
    _ = try object.call("abort")
  }
}
