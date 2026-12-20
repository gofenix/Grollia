import Foundation

public struct MagpieMemoryHit: Equatable, Sendable {
  public var id: String
  public var text: String
  public var domain: String
  public init(id: String, text: String, domain: String) {
    self.id = id
    self.text = text
    self.domain = domain
  }
}

/// Optional Magpie surface. Loki owns domains, idempotency, and external ID mapping.
/// Tests use `InMemoryMagpieAdapter`. This module never calls a live Magpie service.
public protocol MagpieMemoryAdapting: AnyObject, Sendable {
  var isOnline: Bool { get }
  func search(query: String, domain: String, limit: Int) throws -> [MagpieMemoryHit]
  func save(text: String, domain: String, externalID: String) throws -> String
  func forget(id: String) throws
  func context(domain: String) throws -> String
}

public enum MagpieAdapterError: Error, Equatable {
  case offline
  case notFound
}

/// Deterministic stand-in for Magpie. Domain isolation and forget retries stay local.
public final class InMemoryMagpieAdapter: MagpieMemoryAdapting, @unchecked Sendable {
  public var isOnline: Bool
  private var records: [String: MagpieMemoryHit] = [:]
  private var byExternalID: [String: String] = [:]
  public private(set) var saveCount = 0
  public private(set) var forgetCount = 0

  public init(isOnline: Bool = true) {
    self.isOnline = isOnline
  }

  public func search(query: String, domain: String, limit: Int) throws -> [MagpieMemoryHit] {
    guard isOnline else { throw MagpieAdapterError.offline }
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return records.values
      .filter { $0.domain == domain && (needle.isEmpty || $0.text.lowercased().contains(needle)) }
      .sorted { $0.id < $1.id }
      .prefix(limit)
      .map { $0 }
  }

  public func save(text: String, domain: String, externalID: String) throws -> String {
    guard isOnline else { throw MagpieAdapterError.offline }
    let mapKey = domain + "\u{1e}" + externalID
    if let existing = byExternalID[mapKey], records[existing] != nil {
      records[existing] = MagpieMemoryHit(id: existing, text: text, domain: domain)
      return existing
    }
    saveCount += 1
    let id = "magpie-" + KnowledgeDigest.sha256(mapKey + text).prefix(16)
    records[id] = MagpieMemoryHit(id: id, text: text, domain: domain)
    byExternalID[mapKey] = id
    return id
  }

  public func forget(id: String) throws {
    guard isOnline else { throw MagpieAdapterError.offline }
    guard records.removeValue(forKey: id) != nil else { throw MagpieAdapterError.notFound }
    forgetCount += 1
    byExternalID = byExternalID.filter { $0.value != id }
  }

  public func context(domain: String) throws -> String {
    guard isOnline else { throw MagpieAdapterError.offline }
    return records.values.filter { $0.domain == domain }.map(\.text).sorted().joined(separator: "\n")
  }

  public func contains(id: String) -> Bool { records[id] != nil }
}

public enum MagpieDomain {
  public static func name(for scope: WikiScope) -> String {
    "loki.\(scope.kind.rawValue).\(scope.id)"
  }
}
