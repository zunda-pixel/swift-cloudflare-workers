import CloudflareWorkers

/// Returns one line for each entry, which `test.mjs` compares.
func answerForm(_ request: Request) async throws -> Response {
  let form: Form
  do {
    form = try await request.form(maximumSize: 100_000)
  } catch .bodyTooLarge, .tooManyFields {
    return Response("Content Too Large", status: .contentTooLarge)
  } catch {
    return Response("Bad Request", status: .badRequest)
  }
  let lines = form.entries.map { entry in
    switch entry.value {
    case .text(let text): "\(entry.name) text \(text)"
    case .file(let file): "\(entry.name) file \(file.name) \(file.contentType) \(file.content.count) \(file.content.last ?? 0)"
    }
  }
  return Response(lines.joined(separator: "\n"))
}
