// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// One request as the loopback server received it off the wire.
struct RecordedRequest: Sendable {
  let method: String
  let path: String
  let headers: [String: String]
  let body: String

  /// Case-insensitive header lookup, because HTTP header names are not case sensitive.
  func header(_ name: String) -> String? {
    headers[name.lowercased()]
  }
}

/// A route: the first entry whose method (when given) and path prefix match wins.
///
/// `responseProvider`, when present, is called fresh for every matching request instead of
/// replaying one fixed string — the hostile-server tests use it to feed a server-side sequence of
/// canned answers (e.g. `/api/tasks/` answering "still running" fifty times before "done") without
/// racing `setRoutes` against the request that is about to arrive.
struct LoopbackRoute: Sendable {
  let method: String?
  let pathPrefix: String
  private let staticResponse: String?
  private let responseProvider: (@Sendable () -> String)?

  init(method: String? = nil, pathPrefix: String, response: String) {
    self.method = method
    self.pathPrefix = pathPrefix
    self.staticResponse = response
    self.responseProvider = nil
  }

  init(method: String? = nil, pathPrefix: String, responseProvider: @escaping @Sendable () -> String) {
    self.method = method
    self.pathPrefix = pathPrefix
    self.staticResponse = nil
    self.responseProvider = responseProvider
  }

  var response: String { responseProvider?() ?? staticResponse ?? "" }
}

/// A thread-safe queue of canned responses: each call to `next()` returns and consumes the first
/// entry, then repeats the last entry forever once the queue is drained. Pairs with
/// `LoopbackRoute`'s `responseProvider` to script a server that answers differently attempt to
/// attempt (e.g. `[]`, then `{}`, then "still running" fifty times, then "done").
final class SequencedResponses: @unchecked Sendable {
  private let lock = NSLock()
  private var remaining: [String]
  private let last: String

  init(_ responses: [String]) {
    precondition(!responses.isEmpty, "SequencedResponses needs at least one response")
    remaining = responses
    last = responses[responses.count - 1]
  }

  private var callCountStorage = 0

  func next() -> String {
    lock.lock()
    defer { lock.unlock() }
    callCountStorage += 1
    guard !remaining.isEmpty else { return last }
    return remaining.removeFirst()
  }

  var callCount: Int {
    lock.lock()
    defer { lock.unlock() }
    return callCountStorage
  }
}

/// A route-aware loopback HTTP server for driving the real networking stack in tests.
///
/// Unlike the single-response stub in `UploadSafetyRegressionTests`, this maps request paths to
/// different canned responses, so one server can answer `/api/tags/` and `/api/documents/`
/// differently — and it records every request, so a test can assert on what the client sent
/// (for example, that no create `POST` was issued when the name already existed).
final class LoopbackTestServer: @unchecked Sendable {
  private let socketFD: Int32
  let port: UInt16

  private let lock = NSLock()
  private var routes: [LoopbackRoute]
  private var recorded: [RecordedRequest] = []
  private var isStopped = false

  /// When > 0 and the incoming request's path starts with `partialBodyDropPathPrefix`, the
  /// connection is closed after only half the declared body has been read — no response is sent
  /// at all — simulating a server that drops the TCP connection mid-upload (a flaky reverse proxy,
  /// a Celery worker OOM-killed mid-request). Decremented on every such drop.
  private var partialBodyDropsRemaining = 0
  private var partialBodyDropPathPrefix = ""
  private var bodyChunkDelayMicroseconds: useconds_t = 0

  /// Sleeps between body reads so a large upload takes real time on the wire. Loopback otherwise
  /// drains a multi-MB body in one burst, which URLSession reports as a single progress callback.
  func setBodyReadDelay(microsecondsPerChunk: useconds_t) {
    lock.lock()
    bodyChunkDelayMicroseconds = microsecondsPerChunk
    lock.unlock()
  }

  /// Arms `count` future requests whose path starts with `pathPrefix` to have their connection
  /// dropped mid-body instead of answered. Requests beyond `count`, and any other path, are
  /// answered normally by `routes`.
  func armPartialBodyDrops(count: Int, pathPrefix: String) {
    lock.lock()
    partialBodyDropsRemaining = count
    partialBodyDropPathPrefix = pathPrefix
    lock.unlock()
  }

  init(routes: [LoopbackRoute]) throws {
    self.routes = routes
    let (fd, boundPort) = try LoopbackTestServer.makeBoundSocket()
    socketFD = fd
    port = boundPort
  }

  var baseURLString: String { "http://127.0.0.1:\(port)" }

  /// Replaces the routing table. Needed when a response has to name the server's own port
  /// (a pagination `next` link), which is only known once the socket is bound.
  func setRoutes(_ newRoutes: [LoopbackRoute]) {
    lock.lock()
    routes = newRoutes
    lock.unlock()
  }

  var requests: [RecordedRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  func requests(matching predicate: (RecordedRequest) -> Bool) -> [RecordedRequest] {
    requests.filter(predicate)
  }

  func start() {
    let fd = socketFD
    Thread { [weak self] in
      while true {
        let client = accept(fd, nil, nil)
        if client < 0 { return }
        guard let self else {
          close(client)
          return
        }
        self.handleConnection(client)
        close(client)
      }
    }.start()
  }

  /// Reads one request's headers, decides whether to drop the connection mid-body (see
  /// `armPartialBodyDrops`), and otherwise reads the full body, records the request, and answers
  /// via `routes`. A dropped connection is never recorded and never answered — from the client's
  /// side it looks exactly like a flaky proxy severing the socket mid-upload.
  private func handleConnection(_ client: Int32) {
    guard let (headerText, initialBody) = LoopbackTestServer.readHeaders(from: client) else { return }
    let path = LoopbackTestServer.requestLinePath(headerText)
    let contentLength = LoopbackTestServer.contentLength(from: headerText)

    lock.lock()
    let shouldDrop = partialBodyDropsRemaining > 0 && !partialBodyDropPathPrefix.isEmpty
      && path.hasPrefix(partialBodyDropPathPrefix)
    if shouldDrop { partialBodyDropsRemaining -= 1 }
    lock.unlock()

    if shouldDrop {
      // Read roughly half the declared body, then stop — the caller closes the socket, which is
      // exactly what URLSession sees from a proxy that dies mid-request: a broken connection, not
      // a response of any kind.
      _ = LoopbackTestServer.readSomeBody(from: client, alreadyRead: initialBody, upTo: contentLength / 2)
      return
    }

    lock.lock()
    let chunkDelay = bodyChunkDelayMicroseconds
    lock.unlock()
    let body = LoopbackTestServer.readFullBody(
      from: client, alreadyRead: initialBody, contentLength: contentLength, chunkDelay: chunkDelay
    )

    let request = LoopbackTestServer.parse(headerText: headerText, body: body)
    record(request)
    let response = self.response(for: request)
    response.withCString { _ = send(client, $0, strlen($0), 0) }
  }

  func stop() {
    lock.lock()
    let alreadyStopped = isStopped
    isStopped = true
    lock.unlock()
    if !alreadyStopped { close(socketFD) }
  }

  // MARK: - Response building helpers

  static func json(_ body: String, status: Int = 200) -> String {
    "HTTP/1.1 \(status) \(reasonPhrase(status))\r\nContent-Type: application/json\r\n"
      + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
  }

  static func html(_ body: String, status: Int = 200) -> String {
    "HTTP/1.1 \(status) \(reasonPhrase(status))\r\nContent-Type: text/html; charset=utf-8\r\n"
      + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
  }

  private static func reasonPhrase(_ status: Int) -> String {
    switch status {
    case 200: return "OK"
    case 201: return "Created"
    case 404: return "Not Found"
    default: return "Status"
    }
  }

  // MARK: - Internals

  private func record(_ request: RecordedRequest) {
    lock.lock()
    recorded.append(request)
    lock.unlock()
  }

  private func response(for request: RecordedRequest) -> String {
    lock.lock()
    let snapshot = routes
    lock.unlock()

    for route in snapshot {
      if let method = route.method, method.uppercased() != request.method.uppercased() { continue }
      if request.path.hasPrefix(route.pathPrefix) { return route.response }
    }
    return LoopbackTestServer.json("{\"detail\":\"no route\"}", status: 404)
  }

  /// Reads only up through the blank line ending the headers. Returns the header text and
  /// whatever body bytes happened to arrive in the same `recv` calls as the header (a client can
  /// pipeline the body right behind the headers in one TCP segment).
  private static func readHeaders(from client: Int32) -> (headerText: String, initialBody: Data)? {
    var data = Data()
    var buf = [UInt8](repeating: 0, count: 65536)

    func headerEnd() -> Int? {
      let marker = Data("\r\n\r\n".utf8)
      return data.range(of: marker)?.upperBound
    }

    while headerEnd() == nil {
      let n = recv(client, &buf, buf.count, 0)
      if n <= 0 { return nil }
      data.append(contentsOf: buf[0..<n])
    }
    guard let bodyStart = headerEnd() else { return nil }

    let headerText = String(bytes: data[0..<bodyStart], encoding: .utf8) ?? ""
    let initialBody = data[bodyStart...]
    return (headerText, Data(initialBody))
  }

  private static func requestLinePath(_ headerText: String) -> String {
    let requestLine = headerText.components(separatedBy: "\r\n").first ?? ""
    let tokens = requestLine.split(separator: " ", maxSplits: 2).map(String.init)
    return tokens.count > 1 ? tokens[1] : ""
  }

  private static func contentLength(from headerText: String) -> Int {
    headerText
      .split(separator: "\r\n")
      .first { $0.lowercased().hasPrefix("content-length:") }
      .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
  }

  /// Reads body bytes until `contentLength` total have been seen (across `alreadyRead` plus
  /// whatever else arrives), or the connection closes early. Returns nil only when nothing at all
  /// could be read — a real client always gets *some* body back so callers can still record it.
  private static func readFullBody(
    from client: Int32, alreadyRead: Data, contentLength: Int, chunkDelay: useconds_t = 0
  ) -> Data {
    var data = alreadyRead
    var buf = [UInt8](repeating: 0, count: 65536)
    while data.count < contentLength {
      if chunkDelay > 0 { usleep(chunkDelay) }
      let n = recv(client, &buf, buf.count, 0)
      if n <= 0 { break }
      data.append(contentsOf: buf[0..<n])
    }
    return data
  }

  /// Reads at most `upTo` body bytes (across `alreadyRead` plus whatever else arrives) and then
  /// stops without draining the rest — used to simulate a connection dropped partway through the
  /// upload body. The caller closes the socket immediately afterward.
  @discardableResult
  private static func readSomeBody(from client: Int32, alreadyRead: Data, upTo: Int) -> Data {
    var data = alreadyRead
    var buf = [UInt8](repeating: 0, count: 65536)
    while data.count < upTo {
      let n = recv(client, &buf, buf.count, 0)
      if n <= 0 { break }
      data.append(contentsOf: buf[0..<(min(n, upTo - data.count))])
    }
    return data
  }

  private static func parse(headerText: String, body: Data) -> RecordedRequest {
    let bodyText = String(bytes: body, encoding: .utf8) ?? String(bytes: body, encoding: .isoLatin1) ?? ""
    var lines = headerText.components(separatedBy: "\r\n")
    let requestLine = lines.isEmpty ? "" : lines.removeFirst()
    let tokens = requestLine.split(separator: " ", maxSplits: 2).map(String.init)

    var headers: [String: String] = [:]
    for line in lines {
      guard let colon = line.firstIndex(of: ":") else { continue }
      let name = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
      let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
      headers[name] = value
    }

    return RecordedRequest(
      method: tokens.first ?? "",
      path: tokens.count > 1 ? tokens[1] : "",
      headers: headers,
      body: bodyText
    )
  }

  /// Binds a listening socket to an ephemeral loopback port and returns the descriptor and port.
  private static func makeBoundSocket() throws -> (Int32, UInt16) {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "LoopbackTestServer", code: 1) }

    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = 0  // let the kernel pick a free port
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")

    let bound = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
      }
    }
    guard bound == 0, listen(fd, 8) == 0 else {
      close(fd)
      throw NSError(domain: "LoopbackTestServer", code: 2)
    }

    var actual = sockaddr_in()
    var len = socklen_t(MemoryLayout<sockaddr_in>.size)
    _ = withUnsafeMutablePointer(to: &actual) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
    }
    return (fd, actual.sin_port.byteSwapped)
  }
}
