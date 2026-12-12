// Checks for a newer version and installs it: CI builds and tests the app on a Mac and puts it in
// an S3 bucket with a manifest (UpdateManifest); this app reads the manifest (its address is in
// Info.plist, set by build.sh), downloads the zip, checks it, keeps this app's fonts in it, and
// puts it in its own place, then opens it (it waits for this one to quit) and quits.
import AppKit
import Foundation
import Observation
import QuotaCore

@MainActor @Observable
final class Updater {
  static let shared = Updater()

  enum State: Equatable {
    case idle
    case checking
    case upToDate
    case available(count: Int, subject: String?)
    case installing
    case failed(String)
    /// Built without an update address.
    case unavailable
  }

  private(set) var state = State.idle
  private(set) var lastCheck: Date?

  var auto: Bool {
    didSet { UserDefaults.standard.set(auto, forKey: "autoUpdate") }
  }

  let manifest: URL?
  let commit: String?
  let built: String?

  static let log = LogFile.dir.appendingPathComponent("update.log")

  @ObservationIgnored private var loop: Task<Void, Never>?

  private init() {
    let info = Bundle.main.infoDictionary ?? [:]
    commit = info["QBCommit"] as? String
    built = info["QBBuilt"] as? String
    manifest = (info["QBUpdateURL"] as? String).flatMap(URL.init(string:))
    auto = UserDefaults.standard.object(forKey: "autoUpdate") as? Bool ?? true
    if manifest == nil { state = .unavailable }
  }

  /// "a1b2c3d · 11-04 12:05"
  var version: String {
    let c = commit.map { String($0.prefix(7)) } ?? "未知"
    guard let built, let d = ISO8601DateFormatter().date(from: built) else { return c }
    let f = DateFormatter()
    f.dateFormat = "MM-dd HH:mm"
    return c + " · " + f.string(from: d)
  }

  /// Checks a little after launch and then every 6 hours; installs by itself if `auto`.
  func start(_ store: Store) {
    let d = UserDefaults.standard
    if let commit, let was = d.string(forKey: "lastRunCommit"), was != commit {
      store.notice = Notice(text: "已更新到 \(version)")
    }
    if let commit { d.set(commit, forKey: "lastRunCommit") }
    guard state != .unavailable else { return }
    loop = Task { [weak self] in
      try? await Task.sleep(for: .seconds(30))
      while !Task.isCancelled {
        guard let self else { return }
        await self.check(install: self.auto)
        try? await Task.sleep(for: .seconds(6 * 3600))
      }
    }
  }

  /// The manifest last read that names a newer build.
  @ObservationIgnored private var found: UpdateManifest?

  func check(install: Bool = false) async {
    guard let manifest, state != .checking, state != .installing else { return }
    state = .checking
    var req = URLRequest(url: manifest, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
    do {
      let (data, resp) = try await URLSession.shared.data(for: req)
      let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else { throw Failed("\(manifest.absoluteString) 回了 HTTP \(status)") }
      guard let m = UpdateManifest.parse(data) else { throw Failed("\(manifest.absoluteString) 不是更新清单") }
      lastCheck = Date()
      if m.isNewer(than: commit, built: built) {
        found = m
        state = .available(count: 1, subject: m.subject)
        if install { await self.install() }
      } else {
        found = nil
        state = .upToDate
      }
    } catch {
      state = .failed("检查失败: " + error.localizedDescription)
      LogFile("update.log").write("检查失败: " + error.localizedDescription)
    }
  }

  private struct Failed: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
  }

  /// Downloads the build the manifest names, checks it, keeps this app's fonts in it (they come
  /// from the user's own folder, not with CI's build) and puts it in place of this one, which then
  /// quits for it. Anything failing leaves this one as it is.
  func install() async {
    guard let manifest, state != .installing else { return }
    if found == nil { await check() }
    guard let m = found, let zip = m.zipURL(from: manifest) else { return }
    state = .installing
    let log = LogFile("update.log")
    log.write("下载 \(zip.absoluteString)")
    do {
      let (data, resp) = try await URLSession.shared.data(from: zip)
      let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
      guard (200..<300).contains(status) else { throw Failed("下载 \(zip.lastPathComponent) 回了 HTTP \(status)") }
      guard m.matches(data) else { throw Failed("下载的文件校验不对 (SHA-256)") }
      let me = Bundle.main.bundleURL
      let app = try await Task.detached { try Self.unpack(data, fontsFrom: me) }.value
      log.write("已下载并校验 \(m.commit.prefix(7))")
      await reinstall(from: app)
    } catch {
      log.write("更新失败: " + error.localizedDescription)
      state = .failed("更新失败: " + error.localizedDescription)
    }
  }

  /// The zip unpacked in a new temporary folder, with `fontsFrom`'s fonts and signed again for
  /// this Mac (as build.sh signs); its QuotaBar.app.
  nonisolated private static func unpack(_ zip: Data, fontsFrom me: URL) throws -> URL {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("QuotaBar-update-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appendingPathComponent("QuotaBar.zip")
    try zip.write(to: file)
    _ = try SourceUpdate.run(["ditto", "-x", "-k", file.path, dir.path], in: dir, timeout: 120)
    let app = dir.appendingPathComponent("QuotaBar.app")
    guard fm.fileExists(atPath: app.appendingPathComponent("Contents/MacOS/QuotaBar").path) else { throw Failed("压缩包里没有 QuotaBar.app") }
    let mine = me.appendingPathComponent("Contents/Resources/Fonts")
    if fm.fileExists(atPath: mine.path) {
      let theirs = app.appendingPathComponent("Contents/Resources/Fonts")
      try? fm.removeItem(at: theirs)
      try fm.copyItem(at: mine, to: theirs)
    }
    _ = try SourceUpdate.run(["xattr", "-cr", app.path], in: dir, timeout: 60)
    _ = try SourceUpdate.run(["codesign", "--force", "--sign", "-", app.path], in: dir, timeout: 120)
    return app
  }

  /// Puts `built` where this app is, opens it and quits.
  func reinstall(from built: URL) async {
    let me = Bundle.main.bundleURL
    do {
      try await Task.detached { try AppSwap.replace(me, with: built) }.value
    } catch {
      state = .failed("安装失败: " + error.localizedDescription)
      return
    }
    let c = NSWorkspace.OpenConfiguration()
    c.createsNewApplicationInstance = true
    c.activates = false
    c.arguments = ["--after-update", String(ProcessInfo.processInfo.processIdentifier)]
    // Not awaited: the new one waits for this one to quit before it finishes launching. This
    // one quits once the new one's process is there.
    NSWorkspace.shared.openApplication(at: me, configuration: c) { _, error in
      guard let error else { return }
      Task { @MainActor in Updater.shared.state = .failed("新版本已装好, 但没能打开: " + error.localizedDescription + ". 请手动重开") }
    }
    let mine = ProcessInfo.processInfo.processIdentifier
    let id = Bundle.main.bundleIdentifier ?? "local.quotabar"
    let log = LogFile("update.log")
    log.write("已装好新版本, 打开它 (本进程 \(mine))")
    for _ in 0..<200 {
      // Seen by the system as an app, or (sooner) as a process of that name.
      let listed = NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { $0.processIdentifier != mine }
      let pids = (try? SourceUpdate.run(["pgrep", "-x", "QuotaBar"], in: me.deletingLastPathComponent(), timeout: 5)) ?? ""
      if listed || pids.split(separator: "\n").contains(where: { Int32($0) != nil && Int32($0) != mine }) {
        log.write("新版本已打开, 本进程退出")
        // If quitting is held up (a sheet, a window that doesn't close), quit anyway: the new one
        // waits for this one, and two would be in the menu bar.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
          LogFile("update.log").write("正常退出没完成, 直接结束本进程")
          Thread.sleep(forTimeInterval: 0.3)
          exit(0)
        }
        NSApp.terminate(nil)
        return
      }
      if case .failed = state { return }
      try? await Task.sleep(for: .milliseconds(50))
    }
    log.write("10 秒内没看到新版本的进程")
    state = .failed("新版本已装好, 但没能打开, 请手动重开")
  }
}
