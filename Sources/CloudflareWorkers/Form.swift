import HTTPTypes
import JavaScriptKit

/// The fields and files of an HTML form, in the order in which they were sent.
///
/// The sender chooses all of it, not only the values: any name can be missing, be there several times, or be a file where you
/// expect text. Check what you get from here, because a filter in front of the Worker can read the same body differently.
///
/// Names can differ from those in the page if they hold a `"`, a `\` or a line break. A `"` arrives as `%22`.
public struct Form: Sendable, Equatable {
  public struct Entry: Sendable, Equatable {
    public let name: String
    public let value: Value
  }

  public enum Value: Sendable, Equatable {
    case text(String)
    case file(File)
  }

  public struct File: Sendable, Equatable {
    /// The name that the sender gave. Do not use it as a path or a key without checking it, because it can hold `../` or be the
    /// name of a file of someone else.
    public let name: String
    /// The type that the sender gave, as it was written: it can be in capitals or have parameters, and is empty if there was
    /// none. It need not be that of `content`. If you serve the file with it, or with no type, a page of the sender can run on
    /// your domain. Allow only types you know, and leave out `image/svg+xml`, which can hold scripts.
    public let contentType: String
    public let content: [UInt8]
  }

  public let entries: [Entry]

  /// The first text with this name. `nil` if there is none, or only files.
  public func text(_ name: String) -> String? { texts(name).first }

  /// Every text with this name, such as those of checkboxes.
  public func texts(_ name: String) -> [String] {
    entries.compactMap { entry in
      guard entry.name == name, case .text(let text) = entry.value else { return nil }
      return text
    }
  }

  /// The first file with this name. `nil` if there is none, or only text. If the user chose no file, there is an empty text.
  public func file(_ name: String) -> File? { files(name).first }

  /// Every file with this name.
  public func files(_ name: String) -> [File] {
    entries.compactMap { entry in
      guard entry.name == name, case .file(let file) = entry.value else { return nil }
      return file
    }
  }
}

extension Request {
  /// Reads the body as a form: `multipart/form-data` or `application/x-www-form-urlencoded`.
  ///
  /// Throws for another `Content-Type` and for `multipart/form-data` that is broken. In the other format nothing is broken: the
  /// runtime drops a `%` without two hexadecimal digits after it, so `100%` becomes `100`. Browsers send it as `100%25`.
  ///
  /// A form is read into memory as a whole, and takes several times the size of the body while it is read. If the body is a
  /// `stream`, you can call this only once.
  ///
  /// - Parameters:
  ///   - maximumSize: The longest body to read, in bytes. A longer one throws `.bodyTooLarge`. Set it if the body is a `stream`,
  ///     because `Worker.maximumBodySize` does not apply then.
  ///   - maximumFields: The most fields and files to read. More throw `.tooManyFields`. Each takes memory even if it is empty, so
  ///     a small body with very many could otherwise stop the Worker.
  public func form(maximumSize: Int? = nil, maximumFields: Int = 1_000) async throws(WorkersError) -> Form {
    let bytes = if let stream { try await stream.bytes(maximumSize: maximumSize) } else { body }
    if let maximumSize, bytes.count > maximumSize { throw .bodyTooLarge(limit: maximumSize) }
    // Before the runtime makes an object of each field. A field of `multipart` is much longer, so counting those after is enough.
    if headers[.contentType]?.lowercased().hasPrefix("multipart/") != true, countFields(in: bytes) > maximumFields {
      throw .tooManyFields(limit: maximumFields)
    }
    let message: JSObject
    do {
      let headers = makeObject(["Content-Type": headers[.contentType]])
      message = try JSObject.global.Response.function!.throws.new(JSUint8Array(bytes), makeObject(["headers": headers]))
    } catch {
      throw WorkersError((error as? JSException)?.thrownValue ?? .undefined)
    }
    let data = try await message.callAsync("formData")
    let list = try JSObject.global.Array.object?.call("from", [data]) ?? .undefined
    if let count = list.object?.length.number, count > Double(maximumFields) { throw .tooManyFields(limit: maximumFields) }
    let pairs = try elements(of: list, in: "formData")
    var entries: [Form.Entry] = []
    for pair in pairs {
      guard let name = pair.object?[0].string, let value = pair.object?[1] else { throw .unexpectedValue("formData") }
      if let text = value.string {
        entries.append(Form.Entry(name: name, value: .text(text)))
      } else if let file = value.object, let fileName = file["name"].string {
        let content = copyBytes(try await file.callAsync("arrayBuffer"))
        let received = Form.File(name: fileName, contentType: file["type"].string ?? "", content: content)
        entries.append(Form.Entry(name: name, value: .file(received)))
      } else {
        throw .unexpectedValue("formData")
      }
    }
    return Form(entries: entries)
  }
}

/// The fields of an `application/x-www-form-urlencoded` body. Nothing between two `&` is no field.
private func countFields(in body: [UInt8]) -> Int {
  var count = 0
  var isInField = false
  for byte in body {
    if byte == UInt8(ascii: "&") {
      isInField = false
    } else if !isInField {
      isInField = true
      count += 1
    }
  }
  return count
}
