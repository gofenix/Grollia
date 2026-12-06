import Foundation
import UniformTypeIdentifiers

public enum AttachmentStore {
  public static var root: URL {
    (try? FileManager.default.url(
      for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
    ).appending(path: "Grollia/Attachments", directoryHint: .isDirectory))
      ?? URL(filePath: NSTemporaryDirectory()).appending(path: "Grollia/Attachments")
  }
  public struct Image: Sendable, Equatable {
    public let mediaType: String
    /// Inline bytes for runtimes that cannot open a local file themselves.
    public let data: Data
    let localFileURL: URL?
    public init(mediaType: String, data: Data) {
      self.init(mediaType: mediaType, data: data, localFileURL: nil)
    }
    fileprivate init(mediaType: String, data: Data, localFileURL: URL?) {
      self.mediaType = mediaType
      self.data = data
      self.localFileURL = localFileURL
    }
  }

  public struct Pending: Identifiable, Equatable {
    public let id = UUID()
    public let filename: String
    public let mimeType: String
    public let data: Data
    public init(filename: String, mimeType: String, data: Data) {
      self.filename = filename
      self.mimeType = mimeType
      self.data = data
    }
    public var isImage: Bool { mimeType.hasPrefix("image/") }
    public var byteCount: Int { data.count }
  }
  public static func pending(at url: URL, limit: Int = 24 * 1024 * 1024) throws -> Pending {
    let values = try url.resourceValues(forKeys: [.fileSizeKey])
    if let size = values.fileSize, size > limit { throw RuntimeFailure("\(url.lastPathComponent) 超过 24 MB 大小限制。") }
    let data = try Data(contentsOf: url)
    let type = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType
      ?? "application/octet-stream"
    return Pending(filename: url.lastPathComponent, mimeType: type, data: data)
  }
  public static func store(_ pending: Pending) throws -> Attachment {
    let directory = UUID().uuidString.lowercased()
    let destination = root.appending(path: directory, directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
    let file = destination.appending(path: pending.filename)
    do {
      try pending.data.write(to: file, options: .atomic)
    } catch {
      try? FileManager.default.removeItem(at: destination)
      throw error
    }
    return Attachment(
      filename: pending.filename, mimeType: pending.mimeType,
      relativePath: "\(directory)/\(pending.filename)", byteCount: pending.data.count)
  }

  public static func remove(_ attachment: Attachment) { remove(relativePath: attachment.relativePath) }
  static func remove(relativePath: String) {
    let directory = root.appending(
      path: (relativePath as NSString).deletingLastPathComponent, directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: directory)
  }
  static func restorePending(_ attachment: Attachment) throws -> Pending {
    Pending(filename: attachment.filename, mimeType: attachment.mimeType,
      data: try Data(contentsOf: attachment.url, options: .mappedIfSafe))
  }
  /// Path-based runtimes do not need to load image bytes.
  public static func images(of attachments: [Attachment], includeBytes: Bool = true) -> [Image] {
    attachments.filter(\.isImage).compactMap { attachment in
      let url = attachment.url
      let data: Data
      if includeBytes {
        guard let contents = try? Data(contentsOf: url, options: .mappedIfSafe) else { return nil }
        data = contents
      } else {
        guard FileManager.default.isReadableFile(atPath: url.path) else { return nil }
        data = Data()
      }
      return Image(mediaType: attachment.mimeType, data: data, localFileURL: url)
    }
  }

  /// Copy into the working directory when the CLI cannot open the stored path.
  public static func handoff(_ attachments: [Attachment], to directory: String, turn: UUID) -> [String] {
    let files = attachments.filter { !$0.isImage }
    guard !files.isEmpty else { return [] }
    let destination = URL(filePath: directory)
      .appending(path: ".grollia-attachments/\(turn.uuidString.lowercased())", directoryHint: .isDirectory)
    guard (try? FileManager.default.createDirectory(
      at: destination, withIntermediateDirectories: true)) != nil else { return files.map(\.url.path) }
    return files.compactMap { attachment in
      // Separate colliding names without changing the filename the CLI sees.
      let attachmentDirectory = destination.appending(
        path: attachment.id.uuidString.lowercased(), directoryHint: .isDirectory)
      guard (try? FileManager.default.createDirectory(
        at: attachmentDirectory, withIntermediateDirectories: true)) != nil else { return attachment.url.path }
      let target = attachmentDirectory.appending(path: attachment.filename)
      if FileManager.default.fileExists(atPath: target.path) { try? FileManager.default.removeItem(at: target) }
      guard (try? FileManager.default.copyItem(at: attachment.url, to: target)) != nil else { return nil }
      return target.path
    }
  }
}
