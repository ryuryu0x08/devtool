// A forwarder on 127.0.0.1 to the model API (http or https): Claude Desktop accepts http only for
// this machine, so it is pointed here and the forwarder passes each request on. With `key` set,
// that key goes with every request instead of the one Desktop sent: the key changes here at once,
// with no restart of Desktop (which reads its own only at launch). One request per
// connection, read whole (head and body). Passed on as it came except for what has to change: the
// key (when one goes in place of the client's), the API's path in front of the path asked for, its
// Host, and this connection's own headers (Connection: close). Every other header and the body go
// byte for byte as sent, so nothing a gateway or its cache looks at changes. The reply likewise
// (Connection: close, so that a client keeping connections open doesn't send its next request down
// this one); its body is passed on as it comes, so streamed replies arrive as they are sent.
//
// With other gateways set, requests go to the first gateway whose model list has the model they
// ask for (ModelRoutes), with that gateway's key; GET /v1/models answers all the lists as one.
import Foundation
import Network

public final class LocalForwarder: @unchecked Sendable {
  public enum Failure: Error, Equatable, LocalizedError {
    case notHTTP
    case noPort(UInt16)
    case notAnswering(UInt16)

    public var errorDescription: String? {
      switch self {
      case .notHTTP: return "转发只用于 http:// 或 https:// 地址"
      case .noPort(let p): return "端口 \(p) 起都被占用"
      case .notAnswering(let p): return "端口 \(p) 开了但连不上"
      }
    }
  }

  /// The port tried first unless one was used before: rarely taken.
  public static let defaultPort: UInt16 = 47831

  /// A gateway besides the model API (`target`): the requests for its models go to it.
  public struct Gateway: Equatable, Sendable {
    /// Stays the same when its name or address changes (the mappings name it by this).
    public let id: String
    /// What the request log and the settings call it.
    public let name: String
    public let url: URL
    /// Sent in place of the client's key with each request to it.
    public let key: String
    /// Models typed in for it: listed as its own besides what its list says (or in place of a
    /// list it doesn't have).
    public let models: [String]
    let up: Upstream

    public init(id: String = "other", name: String = "其他网关", url: URL, key: String, models: [String] = []) throws {
      self.id = id
      self.name = name
      self.url = url
      self.key = key
      self.models = models
      up = try Upstream(url)
    }

    public static func == (a: Gateway, b: Gateway) -> Bool {
      a.id == b.id && a.name == b.name && a.url == b.url && a.key == b.key && a.models == b.models
    }
  }

  /// Where requests go when the key they go with has no quota left: model `model`, to gateway `gateway`.
  public struct Fallback: Equatable, Sendable {
    public var gateway: String
    public var model: String
    public init(gateway: String, model: String) {
      self.gateway = gateway
      self.model = model
    }
  }

  public let target: URL
  public private(set) var port: UInt16?
  /// How long to wait for the model API to accept a connection before answering 502.
  public var connectTimeout: TimeInterval = 15
  /// Told what happens to each request (for the app's log).
  public var log: (@Sendable (String) -> Void)?
  /// Told of each request taken (from this machine, well formed), on the forwarder's queue: the
  /// client goes through here now.
  public var onRequest: (@Sendable () -> Void)?
  /// Told (on the forwarder's queue) when the listener stops by itself after it started (the
  /// system ended it, e.g. around sleep): the port no longer answers. Not called for `stop()`.
  public var onStop: (@Sendable (String) -> Void)?
  /// Told (on a background queue) of the model lists, when a client asked for them: the
  /// company's, and each other gateway's that was read (by its id).
  public var onModels: (@Sendable (_ company: [String], _ others: [String: [String]]) -> Void)?
  /// Where each request is recorded (the app keeps one across forwarders); nil: nowhere.
  public var requestLog: RequestLog?
  /// Where the token usage of each Messages reply is added up (the app keeps one); nil: nowhere.
  public var cacheStats: CacheStats?
  /// Told (on the forwarder's queue) when a reply's usage was added to `cacheStats`.
  public var onUsage: (@Sendable () -> Void)?
  private let company: Upstream
  private let lock = NSLock()
  private var _keyNames: [String: String] = [:]

  private var _fallback: Fallback?
  private var _exhausted: Set<String> = []
  private var _forbidden: Set<String> = []

  /// Where a request for the model API goes, as which model, when the key it goes with has no
  /// quota left; nil: no fallback (a 403 goes back to the client).
  public var fallback: Fallback? {
    get { lock.lock(); defer { lock.unlock() }; return _fallback }
    set {
      lock.lock()
      _fallback = newValue.flatMap { $0.model.isEmpty ? nil : $0 }
      if _fallback == nil { _forbidden = [] }
      lock.unlock()
    }
  }
  /// Keys whose quota the usage readings say is used up (the app sets them at each refresh).
  public var exhaustedKeys: Set<String> {
    get { lock.lock(); defer { lock.unlock() }; return _exhausted }
    set { lock.lock(); _exhausted = newValue; lock.unlock() }
  }
  /// Keys the model API answered 403 since the last refresh: their requests skip it until then.
  public var forbiddenKeys: Set<String> {
    lock.lock(); defer { lock.unlock() }
    return _forbidden
  }
  /// The model API is tried again with the keys it answered 403 (at each refresh).
  public func forgetForbidden() {
    lock.lock(); _forbidden = []; lock.unlock()
  }
  /// Told (on the forwarder's queue) when the model API answered 403 and the request went to the
  /// fallback's gateway instead (the key it went with, if any).
  public var onForbiddenKey: (@Sendable (String?) -> Void)?

  /// Names for keys (a person's, another gateway's), for the request log; other keys show
  /// their last characters only.
  public var keyNames: [String: String] {
    get { lock.lock(); defer { lock.unlock() }; return _keyNames }
    set { lock.lock(); _keyNames = newValue; lock.unlock() }
  }
  private var _key: String?
  private var _gateways: [Gateway] = []
  private var _routes = ModelRoutes()

  /// The other gateways, in order (none: everything goes to `target`).
  public var gateways: [Gateway] {
    get { lock.lock(); defer { lock.unlock() }; return _gateways }
    set { lock.lock(); _gateways = newValue; lock.unlock() }
  }

  /// Which models go to which gateway.
  public var routes: ModelRoutes {
    get { lock.lock(); defer { lock.unlock() }; return _routes }
    set { lock.lock(); _routes = newValue; lock.unlock() }
  }

  /// The key sent with every request in place of the client's (nil: the client's as it is).
  public var key: String? {
    get { lock.lock(); defer { lock.unlock() }; return _key }
    set { lock.lock(); _key = newValue.flatMap { $0.isEmpty ? nil : $0 }; lock.unlock() }
  }
  private let queue = DispatchQueue(label: "QuotaBar.LocalForwarder")
  private var listener: NWListener?
  /// Set by `stop()` for the listener it ends, so that its ending isn't taken for a failure.
  private var stopping = Flag()

  public init(target: URL) throws {
    company = try Upstream(target)
    self.target = target
  }

  /// The address to give Claude Desktop once started.
  public var url: String? { port.map { "http://127.0.0.1:\($0)" } }

  /// The address of a forwarder on `port`.
  public static func url(port: UInt16) -> String { "http://127.0.0.1:\(port)" }

  /// Needed for `url`: http, and not this machine.
  public static func needed(for url: String) -> Bool {
    guard let u = URL(string: url.trimmingCharacters(in: .whitespaces)), u.scheme?.lowercased() == "http", let h = u.host?.lowercased() else { return false }
    return !["127.0.0.1", "localhost", "::1", "[::1]"].contains(h)
  }

  /// Starts on `preferred`, or the next free port after it (up to `tries` ports). Returns the port.
  public func start(preferred: UInt16 = LocalForwarder.defaultPort, tries: Int = 20) async throws -> UInt16 {
    stop()
    for i in 0..<tries {
      let p = preferred &+ UInt16(i)
      // The port it had: a forwarder just stopped may take a moment to let go of it.
      if i == 0 {
        for _ in 0..<10 where !Self.free(p) { try? await Task.sleep(for: .milliseconds(100)) }
      }
      if p == 0 || !Self.free(p) { continue }
      if let l = await listen(on: p) {
        listener = l
        port = p
        return p
      }
    }
    throw Failure.noPort(preferred)
  }

  public func stop() {
    stopping.set()
    listener?.cancel()
    listener = nil
    port = nil
  }

  /// Nothing else listens on 127.0.0.1:`p`. (A listener of Network.framework can share a port
  /// another program holds, so this asks the system with a plain socket first.) Connections that
  /// just ended (TIME_WAIT, after requests passed through) don't count: the port is still ours.
  public static func free(_ p: UInt16) -> Bool {
    let s = socket(AF_INET, SOCK_STREAM, 0)
    guard s >= 0 else { return false }
    defer { Darwin.close(s) }
    var yes: Int32 = 1
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = p.bigEndian
    a.sin_addr.s_addr = inet_addr("127.0.0.1")
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    return r == 0
  }

  /// Something accepts connections on 127.0.0.1:`p` (a forwarder that really runs there).
  public static func accepting(_ p: UInt16) -> Bool {
    let s = socket(AF_INET, SOCK_STREAM, 0)
    guard s >= 0 else { return false }
    defer { Darwin.close(s) }
    var a = sockaddr_in()
    a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    a.sin_family = sa_family_t(AF_INET)
    a.sin_port = p.bigEndian
    a.sin_addr.s_addr = inet_addr("127.0.0.1")
    let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    return r == 0
  }

  private func listen(on p: UInt16) async -> NWListener? {
    let params = NWParameters.tcp
    params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: p)!)
    guard let l = try? NWListener(using: params) else { return nil }
    l.newConnectionHandler = { [weak self] c in self?.handle(c) }
    let stopping = Flag()
    self.stopping = stopping
    return await withCheckedContinuation { (k: CheckedContinuation<NWListener?, Never>) in
      // The state handler runs on `queue` only; this is set once there.
      let once = Once()
      let started = Flag()
      l.stateUpdateHandler = { [weak self] s in
        switch s {
        case .ready:
          started.set()
          if once.first() { k.resume(returning: l) }
        case .failed(let e) where started.isSet:
          l.cancel()
          if !stopping.isSet { stopping.set(); self?.onStop?("监听出错: \(e.localizedDescription)") }
        case .cancelled where started.isSet:
          if !stopping.isSet { stopping.set(); self?.onStop?("监听被系统关闭") }
        case .failed, .cancelled, .waiting: if once.first() { l.cancel(); k.resume(returning: nil) }
        default: break
        }
      }
      l.start(queue: queue)
    }
  }

  // MARK: - One connection

  private func handle(_ c: NWConnection) {
    c.start(queue: queue)
    readHead(c, Data())
  }

  /// The largest request body passed on (Desktop sends JSON, with images at most a few MB).
  static let maxBody = 64 * 1024 * 1024

  /// Reads one whole request (its head, then its body by Content-Length or chunked framing),
  /// then forwards it. Only that one: the reply tells the client to close, so a client that
  /// keeps connections open sends its next request on a new one, which is rewritten too.
  private func readHead(_ c: NWConnection, _ got: Data) {
    c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
      guard let self else { return }
      var buf = got
      if let data { buf.append(data) }
      if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
        let head = String(decoding: buf[..<r.lowerBound], as: UTF8.self)
        guard Self.fromThisMachine(head) else { return self.reply(c, 403, "QuotaBar 本地转发只接受本机程序的请求") }
        guard Self.requestLine(head) != nil, let framing = Self.framing(head) else { return self.reply(c, 400, "bad request") }
        self.onRequest?()
        self.readBody(c, head: head, framing: framing, got: Data(buf[r.upperBound...]), ended: complete || error != nil)
      } else if complete || error != nil {
        c.cancel()
      } else if buf.count > 64 * 1024 {
        self.reply(c, 431, "request head too large")
      } else {
        self.readHead(c, buf)
      }
    }
  }

  private func readBody(_ c: NWConnection, head: String, framing: Framing, got: Data, ended: Bool) {
    switch Self.bodyEnd(framing, got) {
    case .some(-1):
      return reply(c, 400, "bad chunked body")
    case .some(let end):
      return dispatch(c, head: head, body: Data(got.prefix(end)))
    case nil where ended:
      return c.cancel()
    case nil where got.count > Self.maxBody:
      return reply(c, 413, "request too large")
    case nil:
      c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, complete, error in
        self?.readBody(c, head: head, framing: framing, got: got + (data ?? Data()), ended: complete || error != nil)
      }
    }
  }

  enum Framing: Equatable { case none, length(Int), chunked }

  /// How the request's body is delimited; nil when the head says something unusable.
  static func framing(_ head: String) -> Framing? {
    var length: Int?, chunked = false
    for l in head.components(separatedBy: "\r\n").dropFirst() {
      let kv = l.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
      guard kv.count == 2 else { continue }
      switch kv[0].lowercased() {
      case "transfer-encoding": chunked = kv[1].lowercased().contains("chunked")
      case "content-length":
        guard let n = Int(kv[1]), n >= 0 else { return nil }
        length = n
      default: break
      }
    }
    if chunked { return .chunked }
    return length.map { $0 > 0 ? .length($0) : .none } ?? Framing.none
  }

  /// Where the body ends in `d` (the bytes after the head): nil while incomplete, -1 when the
  /// chunked framing is broken.
  static func bodyEnd(_ f: Framing, _ d: Data) -> Int? {
    switch f {
    case .none: return 0
    case .length(let n): return d.count >= n ? n : nil
    case .chunked:
      let b = [UInt8](d)
      var i = 0
      func line() -> String? {
        var j = i
        while j + 1 < b.count { if b[j] == 13 && b[j + 1] == 10 { break }; j += 1 }
        guard j + 1 < b.count else { return nil }
        defer { i = j + 2 }
        return String(decoding: b[i..<j], as: UTF8.self)
      }
      while true {
        guard let sizeLine = line() else { return nil }
        let hex = sizeLine.split(separator: ";", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        guard let size = Int(hex, radix: 16), size >= 0 else { return -1 }
        if size == 0 {
          // Trailers, up to an empty line.
          while true {
            guard let t = line() else { return nil }
            if t.isEmpty { return i }
          }
        }
        guard i + size + 2 <= b.count else { return nil }
        guard b[i + size] == 13, b[i + size + 1] == 10 else { return -1 }
        i += size + 2
      }
    }
  }

  /// This connection's own headers (hop by hop, RFC 9110 7.6.1): not passed on. Also Expect: the
  /// body was read whole already, so the gateway is not to wait for a 100 Continue.
  static let hopByHop: Set<String> = ["keep-alive", "proxy-connection", "proxy-authorization", "te", "upgrade", "expect"]

  /// Method and path of the request line; nil if it isn't one.
  static func requestLine(_ head: String) -> (method: String, path: String)? {
    let parts = (head.components(separatedBy: "\r\n").first ?? "").split(separator: " ", omittingEmptySubsequences: true)
    guard parts.count == 3, parts[1].hasPrefix("/") else { return nil }
    return (String(parts[0]), String(parts[1]))
  }

  /// The client sent a key (Authorization or x-api-key). Only then does a key of ours go in its
  /// place: a request with none (a web page's, say) doesn't get one.
  static func sentKey(_ head: String) -> Bool {
    head.components(separatedBy: "\r\n").dropFirst().contains { l in
      let n = l.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
      return n == "authorization" || n == "x-api-key"
    }
  }

  /// The head as the model API (`target`) should get it, with `key` in place of the client's.
  func rewrite(_ head: String) -> String? {
    rewrite(head, to: company, key: Self.sentKey(head) ? key : nil)
  }

  /// The head as `up` should get it. Changed, each where it was: the request line (the gateway's
  /// path in front), the key (`key`, if any, as the Authorization in place of the client's
  /// Authorization or x-api-key), Host, Connection (close; the other hop-by-hop headers go), and
  /// with `length`, Content-Length (the body was changed: a model mapped).
  /// Every other header as sent, in its order.
  func rewrite(_ head: String, to up: Upstream, key: String?, length: Int? = nil) -> String? {
    let lines = head.components(separatedBy: "\r\n")
    guard let line = Self.requestLine(head), let version = lines[0].split(separator: " ").last else { return nil }
    var out = ["\(line.method) \(up.prefix)\(line.path) \(version)"]
    var keyed = false, hosted = false, closed = false
    for l in lines.dropFirst() where !l.isEmpty {
      let name = (l.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? "").lowercased()
      if let key, name == "authorization" || name == "x-api-key" {
        if !keyed { out.append("Authorization: Bearer " + key) }
        keyed = true
      } else if name == "host" {
        if !hosted { out.append("Host: " + up.hostHeader) }
        hosted = true
      } else if name == "connection" {
        if !closed { out.append("Connection: close") }
        closed = true
      } else if let length, name == "content-length" {
        // The body was changed (a model mapped): its new length.
        out.append("Content-Length: \(length)")
      } else if !Self.hopByHop.contains(name) {
        out.append(l)
      }
    }
    if let key, !keyed { out.append("Authorization: Bearer " + key) }
    if !hosted { out.append("Host: " + up.hostHeader) }
    if !closed { out.append("Connection: close") }
    return out.joined(separator: "\r\n") + "\r\n\r\n"
  }

  /// The key a client sent: Authorization's Bearer token, or x-api-key.
  static func clientKey(_ head: String) -> String? {
    if let a = header("authorization", in: head) {
      let parts = a.split(separator: " ", maxSplits: 1)
      return parts.count == 2 && parts[0].lowercased() == "bearer" ? String(parts[1]).trimmingCharacters(in: .whitespaces) : a
    }
    return header("x-api-key", in: head)
  }

  /// A key as the request log shows it: its name, or its last characters.
  private func label(_ key: String?) -> String? {
    guard let key, !key.isEmpty else { return nil }
    return keyNames[key] ?? RequestLog.mask(key)
  }

  /// Where a whole request goes: with other gateways, by the model it asks for (GET /v1/models
  /// answers all the lists); else to the model API. Each is recorded in the request log, with the
  /// gateway and the key it went with.
  private func dispatch(_ c: NWConnection, head: String, body: Data) {
    // A name given to Desktop (the prefix in front of another model): the model it stands for.
    let (head, body) = unprefixing(head: head, body: body)
    let sent = Self.sentKey(head)
    guard let line = Self.requestLine(head) else { return reply(c, 400, "bad request") }
    let (method, path) = line
    let model = ModelRoutes.model(inPath: path) ?? ModelRoutes.model(in: body)
    let companyKey = sent ? (key ?? Self.clientKey(head)) : nil
    let gws = gateways
    let named = { (id: String) in gws.first { $0.id == id } }
    let chunked = Self.header("transfer-encoding", in: head)?.lowercased().contains("chunked") == true
    // Mapped in the settings: the body's model changes (nothing else), to the gateway chosen.
    if case .renamed(let r) = routes.route(model), let model {
      let dest = r.gateway.flatMap(named)
      if r.gateway != nil && dest == nil {
        log?("\(method) \(path): 模型 \(model) 映射到的网关已不在, 按列表转发")
      } else if !chunked, let renamed = ModelRoutes.renaming(body, to: r.model) {
        let to = dest?.up ?? company
        // The key put in, as for any request to that gateway (the company's: ours if set, else
        // the client's goes as it is), and the one that goes, for the log.
        let put = !sent ? nil : dest?.key ?? key
        let goes = dest == nil ? companyKey : put
        guard let req = rewrite(head, to: to, key: put, length: renamed.count) else { return reply(c, 400, "bad request") }
        log?("\(method) \(path): 模型 \(model) → \(r.model) (\(dest?.name ?? "公司网关"))")
        let id = requestLog?.add(method: method, path: path, model: model, mappedTo: r.model, gateway: dest.map { RequestRecord.Gateway.other($0.name) } ?? .company, key: label(goes))
        return forward(c, Data(req.utf8) + renamed, to: to, record: id, tap: tap(path, dest?.name, r.model))
      } else {
        log?("\(method) \(path): 模型 \(model) 有映射, 但请求体改不了 (" + (chunked ? "分块传输" : "不是 JSON 对象") + "), 原样转发")
      }
    }
    if !gws.isEmpty {
      if method == "GET" && ModelRoutes.isList(path) {
        let id = requestLog?.add(method: method, path: path, model: nil, gateway: .all, key: label(companyKey))
        return listModels(c, head: head, path: path, gateways: gws, record: id, forDesktop: Self.fromDesktop(head))
      }
      if case .gateway(let gid) = routes.route(model), let g = named(gid) {
        guard let req = rewrite(head, to: g.up, key: sent ? g.key : nil) else { return reply(c, 400, "bad request") }
        let id = requestLog?.add(method: method, path: path, model: model, gateway: .other(g.name), key: sent ? label(g.key) : nil)
        return forward(c, Data(req.utf8) + body, to: g.up, record: id, tap: tap(path, g.name, model))
      }
    }
    guard let req = rewrite(head) else { return reply(c, 400, "bad request") }
    // No quota left with the key it goes with (the readings say so, or the model API answered 403
    // since the last refresh): the same request as the fallback model, to its gateway. A 403 not
    // foreseen does the same, and marks the key.
    var onForbidden: (() -> Void)?
    if let fb = fallback, let gw = named(fb.gateway), let model, !chunked,
       let renamed = ModelRoutes.renaming(body, to: fb.model),
       let again = rewrite(head, to: gw.up, key: sent ? gw.key : nil, length: renamed.count) {
      let toFallback = { [weak self] (why: String) in
        guard let self else { return }
        self.log?("\(method) \(path): \(why), 模型 \(model) → \(fb.model) (\(gw.name))")
        let id = self.requestLog?.add(method: method, path: path, model: model, mappedTo: fb.model, gateway: .other(gw.name), key: sent ? self.label(gw.key) : nil, note: why)
        self.forward(c, Data(again.utf8) + renamed, to: gw.up, record: id, tap: self.tap(path, gw.name, fb.model))
      }
      if let k = companyKey {
        if exhaustedKeys.contains(k) { return toFallback("\(label(k) ?? "") 额度已用完") }
        if forbiddenKeys.contains(k) { return toFallback("公司网关刚回过 403") }
      }
      onForbidden = { [weak self] in
        guard let self else { return }
        if let k = companyKey { self.lock.lock(); self._forbidden.insert(k); self.lock.unlock() }
        self.onForbiddenKey?(companyKey)
        toFallback("公司网关 403, 自动降级")
      }
    }
    let id = requestLog?.add(method: method, path: path, model: model, gateway: .company, key: label(companyKey))
    forward(c, Data(req.utf8) + body, to: company, record: id, onForbidden: onForbidden, tap: tap(path, nil, model))
  }

  /// What reads a reply's usage, for a Messages request (POST /v1/messages) when the usage is
  /// kept: by the gateway's name (nil: the company's) and the model it went as. Made as the
  /// request is sent on to that gateway: a stream's time to its first token counts from here.
  private func tap(_ path: String, _ gateway: String?, _ model: String?) -> UsageTap? {
    guard cacheStats != nil || requestLog != nil, ModelRoutes.isMessages(path) else { return nil }
    return UsageTap(gateway: gateway ?? "公司", model: model ?? "未知")
  }

  /// The reply ended (or was cut off): its usage, if it said one, is kept, and a stream's speed.
  private func used(_ tap: UsageTap?, record: Int?) {
    guard let tap, let r = tap.finish() else { return }
    if let record { requestLog?.used(record, r.usage, speed: r.speed) }
    if let cacheStats {
      cacheStats.add(gateway: tap.gateway, model: tap.model, usage: r.usage, speed: r.speed)
      onUsage?()
    }
  }

  /// GET /v1/models with other gateways: all the lists as one (ModelRoutes.merge), each read with
  /// its gateway's key, with the models typed in for it added; the routes follow what was read.
  /// The model API's answer, if not a list (a key turned down, say), is passed back as it is;
  /// another gateway's failing leaves out its models (but those typed in).
  /// `forDesktop`: the models not named claude… get ModelRoutes.desktopPrefix, so that Desktop offers them.
  private func listModels(_ c: NWConnection, head: String, path: String, gateways gws: [Gateway], record: Int?, forDesktop: Bool) {
    let sent = Self.sentKey(head)
    let companyAuth = sent ? (key.map { "Bearer " + $0 } ?? Self.header("authorization", in: head)) : nil
    let version = Self.header("anthropic-version", in: head)
    let companyURL = company.url(path)
    Task { [weak self] in
      async let a = ModelLists.get(companyURL, auth: companyAuth, version: version)
      let theirs = await withTaskGroup(of: (Int, ModelLists.Reply?).self) { group in
        for (i, g) in gws.enumerated() {
          let auth = sent ? "Bearer " + g.key : nil
          group.addTask { (i, await ModelLists.get(g.up.url(path), auth: auth, version: version)) }
        }
        var out = [ModelLists.Reply?](repeating: nil, count: gws.count)
        for await (i, r) in group { out[i] = r }
        return out
      }
      let got = await a
      guard let self else { return }
      // A model API with no model list (404) lists nothing: the others' models are the list.
      let mine = got.map { $0.status == 404 ? ModelLists.Reply(status: 200, body: Data(#"{"data":[]}"#.utf8)) : $0 }
      // Each other's list as read (nil: unreadable), with its typed-in models.
      let lists: [Data?] = zip(gws, theirs).map { g, r in
        let read = r.flatMap { (200..<300).contains($0.status) && ModelRoutes.ids(in: $0.body) != nil ? $0.body : nil }
        return ModelRoutes.adding(g.models, to: read)
      }
      self.queue.async {
        guard let mine, (200..<300).contains(mine.status), let merged = ModelRoutes.merge(company: mine.body, others: lists) else {
          self.log?("GET \(path): 公司网关 " + (mine.map { "\($0.status)" } ?? "连不上"))
          if let record { self.requestLog?.finish(record, status: mine?.status ?? 502, note: mine == nil ? "连不上公司网关" : nil) }
          if let mine { return self.reply(c, mine.status, mine.body, json: true) }
          return self.reply(c, 502, "QuotaBar 本地转发连不上 \(self.company.label)")
        }
        let myIDs = ModelRoutes.ids(in: mine.body) ?? []
        var read: [String: [String]] = [:]
        var missing: [String] = []
        let old = self.routes
        let listed: [ModelRoutes.Listed] = zip(gws, lists).map { g, l in
          if let ids = l.flatMap({ ModelRoutes.ids(in: $0) }) {
            read[g.id] = ids
            return .init(id: g.id, models: ids)
          }
          missing.append(g.name)
          return .init(id: g.id, models: old.models(of: g.id) ?? [])
        }
        self.routes = ModelRoutes(company: myIDs, lists: listed, renames: old.renames)
        self.onModels?(myIDs, read)
        if !missing.isEmpty { self.log?("GET \(path): 读不到 " + missing.joined(separator: ", ") + " 的模型列表") }
        self.log?("GET \(path): \(ModelRoutes.ids(in: merged)?.count ?? 0) 个模型")
        if let record { self.requestLog?.finish(record, status: 200, note: missing.isEmpty ? nil : "没读到: " + missing.joined(separator: ", ")) }
        self.reply(c, 200, forDesktop ? ModelRoutes.prefixedForDesktop(merged) ?? merged : merged, json: true)
      }
    }
  }

  /// Claude Code says it is (User-Agent claude-cli/…); the other clients here are Desktop.
  static func fromDesktop(_ head: String) -> Bool {
    !(header("user-agent", in: head) ?? "").lowercased().hasPrefix("claude-cli")
  }

  /// The request with a name given to Desktop (ModelRoutes.unprefixed) put back as the model it
  /// stands for: the body's "model" (Content-Length following), or the id in /v1/models/{id}.
  /// Anything else, as it is.
  func unprefixing(head: String, body: Data) -> (String, Data) {
    guard let line = Self.requestLine(head) else { return (head, body) }
    if let m = ModelRoutes.model(inPath: line.path) {
      guard let s = routes.unprefixed(m), let r = head.range(of: "/v1/models/" + m) else { return (head, body) }
      log?("\(line.method) \(line.path): 模型 \(m) 即 \(s)")
      return (head.replacingCharacters(in: r, with: "/v1/models/" + s), body)
    }
    guard let m = ModelRoutes.model(in: body), let s = routes.unprefixed(m),
          Self.header("transfer-encoding", in: head)?.lowercased().contains("chunked") != true,
          let renamed = ModelRoutes.renaming(body, to: s) else { return (head, body) }
    log?("\(line.method) \(line.path): 模型 \(m) 即 \(s)")
    let h = head.components(separatedBy: "\r\n").map { l in
      l.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } == "content-length" ? "Content-Length: \(renamed.count)" : l
    }.joined(separator: "\r\n")
    return (h, renamed)
  }

  /// A header's value in the request head, if it is there.
  static func header(_ name: String, in head: String) -> String? {
    for l in head.components(separatedBy: "\r\n").dropFirst() {
      let kv = l.split(separator: ":", maxSplits: 1)
      if kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == name { return kv[1].trimmingCharacters(in: .whitespaces) }
    }
    return nil
  }

  /// The request was addressed to this machine (its Host header, if any, is 127.0.0.1, localhost
  /// or ::1). A web page that got its name to point here (DNS rebinding) sends its own name: it
  /// is turned away, so it can't use the forwarder, and the key it sends.
  static func fromThisMachine(_ head: String) -> Bool {
    for l in head.components(separatedBy: "\r\n").dropFirst() {
      let kv = l.split(separator: ":", maxSplits: 1)
      guard kv.count == 2, kv[0].trimmingCharacters(in: .whitespaces).lowercased() == "host" else { continue }
      var h = kv[1].trimmingCharacters(in: .whitespaces).lowercased()
      if h.hasPrefix("[") {
        h = String(h.prefix { $0 != "]" }) + "]"
      } else if let colon = h.firstIndex(of: ":") {
        h = String(h[..<colon])
      }
      return ["127.0.0.1", "localhost", "[::1]"].contains(h)
    }
    return true
  }

  /// The reply's head for the client: Connection: close, so it doesn't send another request on
  /// this connection (which would reach the API without the path and Host rewritten).
  static func rewriteReply(_ head: String) -> String {
    let lines = head.components(separatedBy: "\r\n")
    guard let status = lines.first else { return head + "\r\n\r\n" }
    let out = [status] + without(["connection", "proxy-connection", "keep-alive"], lines.dropFirst()) + ["Connection: close"]
    return out.joined(separator: "\r\n") + "\r\n\r\n"
  }

  private static func without(_ names: Set<String>, _ lines: ArraySlice<String>) -> [String] {
    lines.filter { l in
      let name = l.split(separator: ":", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
      return !l.isEmpty && !names.contains(name)
    }
  }

  /// `onForbidden`: called instead of passing a 403 back (nothing of it reaches the client).
  private func forward(_ c: NWConnection, _ request: Data, to target: Upstream, record: Int?, onForbidden: (() -> Void)? = nil, tap: UsageTap? = nil) {
    // Straight to the API, as curl and the Python forwarder go: Network.framework would otherwise
    // follow the system's proxy (Clash and the like set one), sending this plain-server request
    // to a proxy, which answers it with an empty 400.
    let params = target.tls ? NWParameters(tls: NWProtocolTLS.Options(), tcp: NWProtocolTCP.Options()) : NWParameters.tcp
    params.preferNoProxies = true
    let up = NWConnection(host: NWEndpoint.Host(target.host), port: NWEndpoint.Port(rawValue: target.port)!, using: params)
    // The state handler runs on `queue` only.
    let started = Once()
    up.stateUpdateHandler = { [weak self] s in
      guard let self else { return }
      switch s {
      case .ready:
        guard started.first() else { return }
        let line = String(decoding: request.prefix(while: { $0 != 13 }), as: UTF8.self)
        self.log?("\(line) → \(target.label) (\(up.currentPath?.remoteEndpoint.map { "\($0)" } ?? "?"))")
        up.send(content: request, completion: .contentProcessed { e in
          if e != nil { return self.close(c, up) }
          self.replyHead(up, to: c, Data(), record: record, onForbidden: onForbidden, tap: tap)
        })
      case .failed(let e), .waiting(let e):
        // Once connected, the API closing (or failing) is seen while the reply is passed on,
        // which sends all of it first; closing the client here would drop what is still to come.
        if started.first() {
          up.cancel()
          self.log?("can't reach \(target.label): \(e)")
          if let record { self.requestLog?.finish(record, status: 502, note: "连不上 \(target.label)") }
          self.reply(c, 502, "QuotaBar 本地转发连不上 \(target.label) (\(e))")
        }
      default: break
      }
    }
    up.start(queue: queue)
    // Nothing within the time limit (no answer, a name that never resolves): say so.
    queue.asyncAfter(deadline: .now() + connectTimeout) { [weak self] in
      guard let self, started.first() else { return }
      up.cancel()
      self.log?("no connection to \(target.label) within \(Int(self.connectTimeout)) s")
      if let record { self.requestLog?.finish(record, status: 502, note: "\(Int(self.connectTimeout)) 秒内没连上 \(target.label)") }
      self.reply(c, 502, "QuotaBar 本地转发在 \(Int(self.connectTimeout)) 秒内没连上 \(target.label)")
    }
  }

  /// Reads the reply's head, passes it on rewritten, then the rest as it comes.
  private func replyHead(_ up: NWConnection, to c: NWConnection, _ got: Data, record: Int?, onForbidden: (() -> Void)? = nil, tap: UsageTap? = nil) {
    up.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
      guard let self else { return }
      var buf = got
      if let data { buf.append(data) }
      if let r = buf.range(of: Data("\r\n\r\n".utf8)) {
        let head = Self.rewriteReply(String(decoding: buf[..<r.lowerBound], as: UTF8.self))
        // ("\r\n" is one Character in Swift: split on the string, not on "\r".)
        let status = head.components(separatedBy: "\r\n").first ?? ""
        let code = Int(status.split(separator: " ").dropFirst().first ?? "") ?? 0
        self.log?(status + (code >= 400 ? " — " + String(decoding: buf[r.upperBound...].prefix(300), as: UTF8.self) : ""))
        if code == 403, let onForbidden {
          if let record { self.requestLog?.finish(record, status: code, note: "额度用尽, 改发其他网关") }
          up.cancel()
          return onForbidden()
        }
        if let record { self.requestLog?.finish(record, status: code) }
        tap?.head(head)
        tap?.body(Data(buf[r.upperBound...]))
        self.send(Data(head.utf8) + buf[r.upperBound...], to: c) { ok in
          guard ok else { self.used(tap, record: record); return self.close(up, c) }
          if complete || error != nil { self.used(tap, record: record); return self.finish(up, c) }
          self.pipe(up, to: c, record: record, tap: tap)
        }
      } else if complete || error != nil || buf.count > 64 * 1024 {
        // No reply head: pass on what came, and end.
        if let record { self.requestLog?.finish(record, status: 0, note: "没有收到回复") }
        self.send(buf, to: c) { _ in self.finish(up, c) }
      } else {
        self.replyHead(up, to: c, buf, record: record, onForbidden: onForbidden, tap: tap)
      }
    }
  }

  /// Passes the rest of the reply on as it comes (its usage read on the side), then ends the exchange.
  private func pipe(_ up: NWConnection, to c: NWConnection, record: Int? = nil, tap: UsageTap? = nil) {
    up.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
      guard let self else { return }
      if let error { self.log?("reply ended: \(error)") }
      tap?.body(data)
      // The data first, the end on its own after it: an end sent along with the last data,
      // with the connection closed right after, can lose that data.
      self.send(data, to: c) { ok in
        guard ok else { self.used(tap, record: record); return self.close(up, c) }
        if complete || error != nil {
          self.used(tap, record: record)
          self.finish(up, c)
        } else {
          self.pipe(up, to: c, record: record, tap: tap)
        }
      }
    }
  }

  /// The reply is all passed on: end it, let the client close first, then close both.
  private func finish(_ up: NWConnection, _ c: NWConnection) {
    c.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
      self?.queue.asyncAfter(deadline: .now() + 2) { self?.close(up, c) }
    })
  }

  private func send(_ data: Data?, to: NWConnection, then: @escaping (Bool) -> Void) {
    guard let data, !data.isEmpty else { return then(true) }
    to.send(content: data, completion: .contentProcessed { [weak self] e in
      if let e, e != .posix(.ECANCELED) { self?.log?("passing on failed: \(e)") }
      then(e == nil)
    })
  }

  private func close(_ a: NWConnection, _ b: NWConnection) {
    a.cancel()
    b.cancel()
  }

  private func reply(_ c: NWConnection, _ status: Int, _ text: String) {
    reply(c, status, Data(text.utf8), json: false)
  }

  private func reply(_ c: NWConnection, _ status: Int, _ body: Data, json: Bool) {
    let reason = [200: "OK", 401: "Unauthorized", 403: "Forbidden", 404: "Not Found", 409: "Conflict", 413: "Content Too Large", 431: "Request Header Fields Too Large", 502: "Bad Gateway"][status] ?? (status < 400 ? "OK" : "Error")
    let type = json ? "application/json" : "text/plain; charset=utf-8"
    let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
    c.send(content: Data(head.utf8) + body, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in c.cancel() })
  }
}

/// Where requests go: host, port, TLS, and the path put in front of the client's.
struct Upstream: Equatable, Sendable {
  let host: String
  let port: UInt16
  let tls: Bool
  let prefix: String

  init(_ url: URL) throws {
    let scheme = url.scheme?.lowercased()
    guard scheme == "http" || scheme == "https", let h = url.host, !h.isEmpty else { throw LocalForwarder.Failure.notHTTP }
    host = h
    tls = scheme == "https"
    port = UInt16(url.port ?? (tls ? 443 : 80))
    var p = url.path
    while p.hasSuffix("/") { p.removeLast() }
    prefix = p
  }

  /// The Host header: the name, with the port unless it is the scheme's own.
  var hostHeader: String { port == (tls ? 443 : 80) ? host : "\(host):\(port)" }
  /// "host:port", for the log and messages.
  var label: String { "\(host):\(port)" }

  /// The address of the client's `path` (with its query) here.
  func url(_ path: String) -> URL {
    URL(string: (tls ? "https://" : "http://") + hostHeader + prefix + path) ?? URL(fileURLWithPath: "/")
  }
}

/// Reading a /v1/models list: straight to the gateway (not through the system's proxy, as the
/// forwarder goes), within 15 s.
public enum ModelLists {
  public struct Reply: Sendable { public let status: Int; public let body: Data }

  public static func get(_ url: URL, auth: String?, version: String? = nil) async -> Reply? {
    var req = URLRequest(url: url, timeoutInterval: 15)
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    req.setValue("QuotaBar", forHTTPHeaderField: "User-Agent")
    if let auth { req.setValue(auth, forHTTPHeaderField: "Authorization") }
    if let version { req.setValue(version, forHTTPHeaderField: "anthropic-version") }
    let conf = URLSessionConfiguration.ephemeral
    conf.connectionProxyDictionary = [:]
    let session = URLSession(configuration: conf)
    defer { session.finishTasksAndInvalidate() }
    guard let (data, resp) = try? await session.data(for: req), let http = resp as? HTTPURLResponse else { return nil }
    return Reply(status: http.statusCode, body: data)
  }

  /// The ids `url` lists with `key` (as a Bearer token); nil when it can't be read.
  public static func ids(_ url: URL, key: String?) async -> [String]? {
    guard let r = await get(url, auth: key.map { "Bearer " + $0 }), (200..<300).contains(r.status) else { return nil }
    return ModelRoutes.ids(in: r.body)
  }

  /// The /v1/models address of a gateway whose API is at `base` ("http://h/api" → "http://h/api/v1/models").
  public static func listURL(_ base: URL) -> URL? {
    guard let up = try? Upstream(base) else { return nil }
    return up.url("/v1/models")
  }
}

/// Set once, read from any thread.
private final class Flag: @unchecked Sendable {
  private let lock = NSLock()
  private var v = false
  func set() { lock.lock(); v = true; lock.unlock() }
  var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
}

/// True the first time only (used from one serial queue).
private final class Once: @unchecked Sendable {
  private var done = false
  func first() -> Bool {
    defer { done = true }
    return !done
  }
}

/// What to do with Claude Desktop's gateway address when switching.
public enum DesktopURL {
  public enum Change: Equatable, Sendable {
    /// Already the address wanted.
    case same
    /// One of ours (an earlier forwarder, or the model API itself): replace without asking.
    case replace
    /// Something else: ask first.
    case ask
  }

  /// `current` is Desktop's address now; `want` the one it should have (the forwarder's, or the
  /// model API's); `ours` the addresses this app set up (its forwarders and the model API).
  public static func change(current: String?, want: String, ours: [String]) -> Change {
    if ClaudeSettings.sameURL(current, want) { return .same }
    if ours.contains(where: { ClaudeSettings.sameURL(current, $0) }) { return .replace }
    return .ask
  }
}
