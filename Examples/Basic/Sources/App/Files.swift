import CloudflareWorkers

/// Returns one line for each check, which `test.mjs` compares.
func checkR2(_ bucket: R2Bucket) async throws -> String {
  var lines: [String] = []
  let bytes = [UInt8]([0, 255, 7, 8, 9])
  let stored = try await bucket.put(
    "健康/a", bytes,
    httpMetadata: R2HTTPMetadata(contentType: "image/png", cacheControl: "no-store", cacheExpiryMilliseconds: 1_798_000_000_000),
    customMetadata: ["owner": "値"])
  lines.append("stored \(stored.key) \(stored.size) \(stored.httpETag == "\"\(stored.etag)\"") \(stored.uploadedMilliseconds > 1_700_000_000_000)")

  let head = try await bucket.head("健康/a")
  lines.append("head \(head?.version == stored.version) \(head?.httpMetadata == stored.httpMetadata) \(head?.httpMetadata.cacheExpiryMilliseconds ?? 0) \(head?.customMetadata["owner"] ?? "")")
  lines.append("missing \(try await bucket.head("none") == nil) \(try await bucket.get("none") == nil)")

  lines.append("body \(joined(try await bucket.get("健康/a")?.body() ?? []))")
  for range in [R2Range.offset(1, length: 2), .offset(3), .offset(3, length: 100), .suffix(2), .headers([.range: "bytes=0-1"]), .headers([:])] {
    let part = try await bucket.get("健康/a", range: range)
    lines.append("range \(part?.metadata.range.map { "\($0.lowerBound)..<\($0.upperBound)" } ?? "none") \(joined(try await part?.body() ?? []))")
  }
  do {
    _ = try await bucket.get("健康/a", range: .offset(5))
  } catch .javaScript(_, let message) {
    lines.append("outside \(message.hasSuffix("(10039)"))")
  }
  do {
    _ = try await bucket.get("健康/a")?.body(maximumSize: 4)
  } catch {
    lines.append("limit \(error) \(try await bucket.get("健康/a", range: .suffix(4))?.body(maximumSize: 4).count ?? 0)")
  }

  let conditions: [R2Condition] = [
    .etagMatches(stored.etag), .etagMatches("other"), .etagDoesNotMatch(stored.etag), .uploadedBefore(milliseconds: 0),
    .uploadedAfter(milliseconds: 0), .headers([.ifNoneMatch: stored.httpETag]), .headers([.ifMatch: stored.httpETag]),
  ]
  lines.append("get if \(try await results(of: conditions, in: bucket))")
  if case .notFound = try await bucket.get("none", onlyIf: .etagMatches("x")) { lines.append("get if missing") }

  let first = try await bucket.put("once", "一", onlyIf: .etagDoesNotMatch("*"))
  let second = try await bucket.put("once", "二", onlyIf: .etagDoesNotMatch("*"))
  lines.append("put if \(first != nil) \(second == nil) \(String(decoding: try await bucket.get("once")?.body() ?? [], as: UTF8.self))")

  try await bucket.put("empty", "")
  lines.append("empty \(try await bucket.get("empty")?.body() == [])")

  for key in ["list/a", "list/b", "list/c/1", "list/c/2"] { try await bucket.put(key, "", customMetadata: ["k": key]) }
  let page = try await bucket.list(prefix: "list/", limit: 3)
  let rest = try await bucket.list(prefix: "list/", limit: 3, cursor: page.cursor)
  lines.append("list \(joined(page.objects)) \(joined(rest.objects)) \(rest.cursor == nil) \(page.objects[0].customMetadata.isEmpty)")
  let folders = try await bucket.list(prefix: "list/", delimiter: "/", includesMetadata: true)
  lines.append("folders \(joined(folders.objects)) \(folders.prefixes.joined(separator: ",")) \(folders.objects[0].customMetadata["k"] ?? "")")

  // Real R2 refuses parts under 5 MiB, except the last one.
  let upload = try await bucket.createMultipartUpload("parts", httpMetadata: R2HTTPMetadata(contentType: "text/plain"))
  let size = 5 * 1024 * 1024
  let last = try await upload.uploadPart(2, Array("end".utf8))
  let resumed = try bucket.resumeMultipartUpload("parts", id: upload.id)
  let whole = try await resumed.complete([resumed.uploadPart(1, [UInt8](repeating: 97, count: size)), last])
  let tail = try await bucket.get("parts", range: .suffix(4))?.body() ?? []
  lines.append("parts \(whole.size == Int64(size + 3)) \(String(decoding: tail, as: UTF8.self))")
  let dropped = try await bucket.createMultipartUpload("dropped")
  try await dropped.abort()
  lines.append("dropped \(try await bucket.head("dropped") == nil)")

  try await bucket.delete("list/a")
  try await bucket.delete(["list/b", "list/c/1", "none"])
  try await bucket.delete([])
  lines.append("deleted \(joined(try await bucket.list(prefix: "list/").objects))")
  try await bucket.put("range", "0123456789", httpMetadata: R2HTTPMetadata(contentType: "text/plain", contentDisposition: "attachment", cacheControl: "max-age=60"))
  return lines.joined(separator: "\n")
}

// Embedded Swift cannot print an array.
private func joined(_ bytes: [UInt8]) -> String { bytes.map { String($0) }.joined(separator: ",") }
private func joined(_ objects: [R2Object]) -> String { objects.map { $0.key }.joined(separator: ",") }

private func results(of conditions: [R2Condition], in bucket: R2Bucket) async throws -> String {
  var results: [String] = []
  for condition in conditions {
    switch try await bucket.get("健康/a", onlyIf: condition) {
    case .object(let object):
      await object.cancel()
      results.append("yes")
    case .conditionFailed(let object): results.append(object.size == 5 ? "no" : "?")
    case .notFound: results.append("?")
    }
  }
  return results.joined(separator: " ")
}

/// Answers a browser that asks for a part of an object or already has a copy of it.
func serve(_ key: String, from bucket: R2Bucket, to request: Request) async throws -> Response {
  // Only the headers whose failure means 304. R2 throws for an etag without quotes.
  var condition: HTTPFields = [:]
  if let etags = request.headers[.ifNoneMatch], etags == "*" || etags.contains("\"") { condition[.ifNoneMatch] = etags }
  condition[.ifModifiedSince] = request.headers[.ifModifiedSince]
  // R2 ignores `If-Range`, and the whole object is always a right answer to it.
  let range: R2Range? = request.headers[.ifRange] == nil ? .headers(request.headers) : nil

  let result: R2GetResult
  do {
    result = try await bucket.get(key, range: range, onlyIf: .headers(condition))
  } catch .javaScript(_, let message) where message.hasSuffix("(10039)") {
    let size = try await bucket.head(key)?.size ?? 0
    return Response(status: .rangeNotSatisfiable, headers: [.contentRange: "bytes */\(size)"])
  }

  switch result {
  case .notFound: return Response("Not Found", status: .notFound)
  case .conditionFailed(let object):
    var headers: HTTPFields = [.eTag: object.httpETag]
    headers[.cacheControl] = object.httpMetadata.cacheControl
    return Response(status: .notModified, headers: headers)
  case .object(let object):
    let metadata = object.metadata
    // Without it, a browser can take an upload for a page and run its scripts.
    var headers: HTTPFields = [.eTag: metadata.httpETag, .xContentTypeOptions: "nosniff"]
    headers[.contentType] = metadata.httpMetadata.contentType
    headers[.contentDisposition] = metadata.httpMetadata.contentDisposition
    headers[.contentLanguage] = metadata.httpMetadata.contentLanguage
    headers[.cacheControl] = metadata.httpMetadata.cacheControl
    let body = try await object.body(maximumSize: 1_000_000)
    guard request.headers[.range] != nil, let range = metadata.range, range != 0..<metadata.size else {
      return Response(headers: headers, body: body)
    }
    headers[.contentRange] = "bytes \(range.lowerBound)-\(range.upperBound - 1)/\(metadata.size)"
    return Response(status: .partialContent, headers: headers, body: body)
  }
}
