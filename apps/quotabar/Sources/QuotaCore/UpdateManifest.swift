// Updates come as builds: CI builds and tests the app on a Mac, then puts the zipped app and a
// manifest (latest.json) in an S3 bucket. The app reads the manifest, and when it names a newer
// build, downloads that zip, checks its SHA-256 and puts it in its own place.
import CryptoKit
import Foundation

public struct UpdateManifest: Codable, Equatable, Sendable {
  /// The commit the build is of.
  public var commit: String
  /// When it was built (ISO 8601, UTC).
  public var built: String
  /// The newest commit's subject.
  public var subject: String?
  /// The zip, relative to the manifest's address (or a whole URL).
  public var zip: String
  /// The zip's SHA-256, in hex.
  public var sha256: String

  public init(commit: String, built: String, subject: String? = nil, zip: String, sha256: String) {
    self.commit = commit; self.built = built; self.subject = subject; self.zip = zip; self.sha256 = sha256
  }

  public static func parse(_ data: Data) -> UpdateManifest? {
    guard let m = try? JSONDecoder().decode(UpdateManifest.self, from: data),
          !m.commit.isEmpty, !m.zip.isEmpty, m.sha256.count == 64 else { return nil }
    return m
  }

  /// A build other than `commit`, made after `built` (nil: when this one was built is unknown,
  /// so any other commit counts).
  public func isNewer(than commit: String?, built: String?) -> Bool {
    guard self.commit != commit else { return false }
    guard let built, let mine = Self.date(built), let theirs = Self.date(self.built) else { return true }
    return theirs > mine
  }

  /// The zip's address, against the manifest's.
  public func zipURL(from manifest: URL) -> URL? {
    URL(string: zip, relativeTo: manifest)?.absoluteURL
  }

  /// `data`'s SHA-256 is the one the manifest gives.
  public func matches(_ data: Data) -> Bool {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == sha256.lowercased()
  }

  static func date(_ s: String) -> Date? { ISO8601DateFormatter().date(from: s) }
}
