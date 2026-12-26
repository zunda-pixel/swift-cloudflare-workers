import JavaScriptKit

public enum WorkersError: Error, Equatable, Sendable {
  /// `wrangler.jsonc` has no binding with this name, or it is of another kind.
  case missingBinding(String)
  /// The runtime returned something other than the documented value.
  case unexpectedValue(String)
  /// A number that the runtime cannot store unchanged.
  case unsupportedNumber
  /// The runtime delivered an event that the Worker has no handler for.
  case unhandledEvent(String)
  /// A body was longer than the limit, in bytes. The rest was not read.
  case bodyTooLarge(limit: Int)
  /// A form had more fields and files than the limit.
  case tooManyFields(limit: Int)
  /// An email could not be sent. `code` is that of Cloudflare, such as `E_RATE_LIMIT_EXCEEDED`.
  case email(code: String, message: String)
  /// The runtime threw a JavaScript error.
  case javaScript(name: String, message: String)

  init(_ thrown: JSValue) {
    self = .javaScript(name: thrown.object?.name.string ?? "Error", message: thrown.object?.message.string ?? "\(thrown)")
  }
}

extension WorkersError: CustomStringConvertible {
  // Spelled out because Embedded Swift does not generate it.
  public var description: String {
    switch self {
    case .missingBinding(let name): "missingBinding(\"\(name)\")"
    case .unexpectedValue(let name): "unexpectedValue(\"\(name)\")"
    case .unsupportedNumber: "unsupportedNumber"
    case .unhandledEvent(let name): "unhandledEvent(\"\(name)\")"
    case .bodyTooLarge(let limit): "bodyTooLarge(limit: \(limit))"
    case .tooManyFields(let limit): "tooManyFields(limit: \(limit))"
    case .email(let code, let message): "email(code: \"\(code)\", message: \"\(message)\")"
    case .javaScript(let name, let message): "javaScript(name: \"\(name)\", message: \"\(message)\")"
    }
  }
}

/// An error with a text for the log. In Embedded Swift the library cannot print your own error types, so throw this one
/// from `fetch`, `queue`, `scheduled` or `alarm` to keep the text.
public struct DescribedError: Error, Equatable, Sendable, CustomStringConvertible {
  public let description: String

  public init(_ description: String) {
    self.description = description
  }
}

func describe(_ error: any Error) -> String {
  #if hasFeature(Embedded)
  if let error = error as? DescribedError { return error.description }
  if let error = error as? NonRetryableError { return error.description }
  if let error = error as? WorkersError { return error.description }
  if let error = error as? JSException { return "JSException(\(error.thrownValue))" }
  return "unknown error"
  #else
  return "\(error)"
  #endif
}
