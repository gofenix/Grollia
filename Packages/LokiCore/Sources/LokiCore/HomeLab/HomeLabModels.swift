import Foundation

public struct HomeLabEndpoint: Codable, Sendable, Equatable {
  public let url: URL
  public let kind: String
  public init(url: URL, kind: String) {
    self.url = url
    self.kind = kind
  }
}

public struct HomeLabAttachment: Codable, Sendable, Equatable {
  public let name: String
  public let mime: String
  public let dataBase64: String
  public init(name: String, mime: String, dataBase64: String) {
    self.name = name
    self.mime = mime
    self.dataBase64 = dataBase64
  }
  enum CodingKeys: String, CodingKey {
    case name, mime
    case dataBase64 = "data_base64"
  }
}

public struct HomeLabStatus: Codable, Sendable, Equatable {
  public let ok: Bool
  public let hostName: String
  public let port: Int
  public let reachableURLs: [URL]
  public var endpoints: [HomeLabEndpoint]? = nil
  public let pairedDeviceCount: Int
  public let onlineDevices: [HomeLabPeerDevice]
  enum CodingKeys: String, CodingKey {
    case ok, endpoints
    case hostName = "host_name"
    case port
    case reachableURLs = "reachable_urls"
    case pairedDeviceCount = "paired_device_count"
    case onlineDevices = "online_devices"
  }
}

/// Keep this credential in the caller's secure storage, separate from the QR payload.
public struct HomeLabCredential: Codable, Sendable, Equatable {
  public let sessionID: String
  public let deviceToken: String
  public init(sessionID: String, deviceToken: String) {
    self.sessionID = sessionID
    self.deviceToken = deviceToken
  }
  enum CodingKeys: String, CodingKey {
    case sessionID = "session_id"
    case deviceToken = "device_token"
  }
}

public struct HomeLabPairInfo: Codable, Sendable {
  public let pairCode: String
  public let qrPayload: URL?
  public let expiresAt: Date
  public let reachableURLs: [URL]
  public let credential: HomeLabCredential

  public func qrPayload(for url: URL) -> URL? {
    guard reachableURLs.contains(url) else { return nil }
    return Self.payload(url, pairCode)
  }

  static func payload(_ url: URL, _ code: String) -> URL? {
    var parts = URLComponents()
    parts.scheme = "loki"
    parts.host = "pair"
    parts.queryItems = [
      .init(name: "url", value: url.absoluteString), .init(name: "code", value: code),
    ]
    return parts.url
  }
}

public struct HomeLabPeerDevice: Codable, Sendable, Equatable {
  public let deviceID: String
  public let deviceName: String
  public let deviceKind: String
  public let online: Bool?
  enum CodingKeys: String, CodingKey {
    case deviceID = "device_id"
    case deviceName = "device_name"
    case deviceKind = "device_kind"
    case online
  }
}

public struct HomeLabChatRequest: Codable, Sendable, Equatable {
  public let requestID: String
  public let text: String
  public let threadID: String?
  public let local: Bool?
  public let attachments: [HomeLabAttachment]?
  public let botName: String?
  public let preview: String?
  public init(requestID: String, text: String, threadID: String? = nil, local: Bool? = nil,
    attachments: [HomeLabAttachment]? = nil, botName: String? = nil, preview: String? = nil) {
    self.attachments = attachments
    self.botName = botName
    self.preview = preview
    self.local = local
    self.requestID = requestID
    self.text = text
    self.threadID = threadID
  }
  enum CodingKeys: String, CodingKey {
    case requestID = "request_id"
    case text, attachments, preview
    case botName = "bot_name"
    case local
    case threadID = "thread_id"
  }
}

public struct HomeLabJobSummary: Codable, Sendable, Equatable {
  public let jobID: String
  public let title: String
  public let status: String
  public let message: String?
  public init(jobID: String, title: String, status: String, message: String? = nil) {
    self.jobID = jobID
    self.title = title
    self.status = status
    self.message = message
  }
  enum CodingKeys: String, CodingKey {
    case jobID = "job_id"
    case title, status, message
  }
}

public struct HomeLabJobControl: Codable, Sendable, Equatable {
  public enum Action: String, Codable, Sendable { case start, steer, pause, resume, cancel }
  public let action: Action
  public let jobID: String?
  public let text: String?
  public let threadID: String?
  public let requestID: String?
  public let local: Bool?
  public init(action: Action, jobID: String? = nil, text: String? = nil,
              threadID: String? = nil, requestID: String? = nil, local: Bool? = nil) {
    self.threadID = threadID
    self.requestID = requestID
    self.local = local
    self.action = action
    self.jobID = jobID
    self.text = text
  }
  enum CodingKeys: String, CodingKey {
    case action, local
    case threadID = "thread_id"
    case requestID = "request_id"
    case jobID = "job_id"
    case text
  }
}

public enum HomeLabError: Error {
  case unavailable, invalidResponse
  case rejected(Int)
  case disconnected, portInUse
}
