import HTTPTypes
import JavaScriptEventLoop
import JavaScriptKit
import Testing

@testable import CloudflareWorkers

private func request(_ body: String, type: String?) throws -> Request {
  var headers: HTTPFields = [:]
  headers[.contentType] = type
  return try Request(method: .post, url: "https://example.com/", headers: headers, body: Array(body.utf8))
}

private func multipart(_ parts: String...) throws -> Request {
  try request(parts.map { "--boundary42\r\n\($0)\r\n" }.joined() + "--boundary42--\r\n", type: "multipart/form-data; boundary=boundary42")
}

@Suite struct Forms {
  @Test func readsFieldsInOrder() async throws {
    let form = try await request("b=1&a=%E5%80%A4+%26&b=2&c=&__proto__=x&n=a%00b", type: "application/x-www-form-urlencoded; charset=UTF-8").form()
    #expect(form.entries.map(\.name) == ["b", "a", "b", "c", "__proto__", "n"])
    #expect(form.texts("b") == ["1", "2"])
    #expect(form.text("a") == "値 &")
    #expect(form.text("c") == "")
    #expect(form.text("n") == "a\0b")
    #expect(form.text("missing") == nil)
    #expect(form.file("a") == nil)
  }

  @Test func readsFiles() async throws {
    let form = try await multipart(
      "Content-Disposition: form-data; name=\"title\"\r\n\r\n値\r\n二行目",
      "Content-Disposition: form-data; name=\"f\"; filename=\"../猫.png\"\r\nContent-Type: image/png\r\n\r\nPNG",
      "Content-Disposition: form-data; name=\"title\"; filename=\"b.txt\"\r\nContent-Type: text/html\r\n\r\n<b>"
    ).form()
    #expect(form.entries.map(\.name) == ["title", "f", "title"])
    #expect(form.texts("title") == ["値\r\n二行目"])
    #expect(form.file("f") == Form.File(name: "../猫.png", contentType: "image/png", content: Array("PNG".utf8)))
    #expect(form.files("title").map(\.contentType) == ["text/html"])
    #expect(form.text("f") == nil)
  }

  @Test func readsAFormWithoutFields() async throws {
    #expect(try await request("", type: "application/x-www-form-urlencoded").form().entries.isEmpty)
  }

  @Test(arguments: [
    ("a=1", nil), ("a=1", "text/plain"), ("{}", "application/json"), ("a=1", "multipart/form-data"),
    ("--boundary42\r\nContent-Disposition: form-data; name=\"a\"\r\n\r\n1", "multipart/form-data; boundary=boundary42"),
    ("", "multipart/form-data; boundary=boundary42"),
  ] as [(String, String?)])
  func refusesWhatIsNoForm(_ body: String, type: String?) async throws {
    let request = try request(body, type: type)
    await #expect(throws: WorkersError.self) { try await request.form() }
  }

  @Test func limitsTheSize() async throws {
    var request = try request("a=12", type: "application/x-www-form-urlencoded")
    #expect(try await request.form(maximumSize: 4).text("a") == "12")
    await #expect(throws: WorkersError.bodyTooLarge(limit: 3)) { try await request.form(maximumSize: 3) }

    for limit in [4, 3] {
      request.body = []
      request.stream = try ByteStream { writer in
        try await writer.write("a=")
        try await writer.write("12")
      }
      let streamed = request
      if limit == 4 {
        #expect(try await streamed.form(maximumSize: limit).text("a") == "12")
        await #expect(throws: WorkersError.self) { try await streamed.form() }
      } else {
        await #expect(throws: WorkersError.bodyTooLarge(limit: limit)) { try await streamed.form(maximumSize: limit) }
      }
    }
  }

  @Test func limitsTheNumberOfFields() async throws {
    let type = "application/x-www-form-urlencoded"
    #expect(try await request("&a&&b=1&", type: type).form(maximumFields: 2).entries.count == 2)
    await #expect(throws: WorkersError.tooManyFields(limit: 2)) { try await request("a&b&c", type: type).form(maximumFields: 2) }
    await #expect(throws: WorkersError.tooManyFields(limit: 1_000)) {
      try await request(String(repeating: "a&", count: 1_001), type: type).form()
    }

    let part = "Content-Disposition: form-data; name=\"a\"\r\n\r\n&&x&y&z"
    #expect(try await multipart(part, part).form(maximumFields: 2).texts("a") == ["&&x&y&z", "&&x&y&z"])
    await #expect(throws: WorkersError.tooManyFields(limit: 1)) { try await multipart(part, part).form(maximumFields: 1) }
  }
}
