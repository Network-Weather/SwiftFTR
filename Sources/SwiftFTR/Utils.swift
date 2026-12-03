import Foundation

#if canImport(Darwin)
  import Darwin
#endif

/// Returns `AF_INET` for IPv4, `AF_INET6` for IPv6, or `-1` if the string is not a valid IP.
/// Strips a scope ID (for example, `%interface-name`) from an IPv6 link-local address before parsing.
@inline(__always)
func detectAddressFamily(_ ip: String) -> Int32 {
  guard !containsNUL(ip) else { return -1 }
  var addr4 = in_addr()
  if inet_pton(AF_INET, ip, &addr4) == 1 { return Int32(AF_INET) }
  let bare = ip.split(separator: "%", maxSplits: 1).first.map(String.init) ?? ip
  var addr6 = in6_addr()
  if inet_pton(AF_INET6, bare, &addr6) == 1 { return Int32(AF_INET6) }
  return -1
}

/// Whether `text` contains a NUL character. A C string ends at its first NUL, so `inet_pton` and
/// `getaddrinfo` would see only the text before it and accept a string that is not an address or
/// a name; every parser here rejects such a string before converting it.
@inline(__always)
func containsNUL(_ text: String) -> Bool {
  text.utf8.contains(0)
}

/// Parse an IPv6 server string like `fe80::1%interface-name` into (bareIP, scopeID).
/// `scopeID` is the numeric interface index (from the `%zone` suffix), or 0 if absent.
func parseIPv6Scoped(_ server: String) -> (ip: String, scopeID: UInt32) {
  let parts = server.split(separator: "%", maxSplits: 1)
  let bare = String(parts[0])
  if parts.count == 2 {
    let zone = String(parts[1])
    let idx = if_nametoindex(zone)  // returns 0 if not found
    return (bare, idx != 0 ? idx : UInt32(zone) ?? 0)
  }
  return (bare, 0)
}

@inline(__always)
func ipString(_ sin: sockaddr_in) -> String {
  var sin = sin
  var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
  _ = withUnsafePointer(to: &sin.sin_addr) { ptr in
    inet_ntop(AF_INET, ptr, &buf, socklen_t(INET_ADDRSTRLEN))
  }
  return buf.withUnsafeBufferPointer { ptr in
    return String(cString: ptr.baseAddress!)
  }
}

/// Canonical IPv6 string form via `inet_ntop`. Appends `%<ifname>` zone suffix when
/// `scopeID != 0` so link-local addresses round-trip as `fe80::1%interface-name` rather than
/// losing their zone (which would collide on string keys across interfaces).
///
/// Downstream contract: every address SwiftFTR emits goes through this
/// formatter so that `String → resolve → String` is stable for any input.
@inline(__always)
func ipv6String(_ addr: in6_addr, scopeID: UInt32 = 0) -> String {
  var a = addr
  var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
  _ = withUnsafePointer(to: &a) { ptr in
    inet_ntop(AF_INET6, ptr, &buf, socklen_t(INET6_ADDRSTRLEN))
  }
  let bare = buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
  guard scopeID != 0 else { return bare }
  var nameBuf = [CChar](repeating: 0, count: Int(IF_NAMESIZE))
  if if_indextoname(scopeID, &nameBuf) != nil {
    let name = nameBuf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
    if !name.isEmpty { return "\(bare)%\(name)" }
  }
  // Fall back to numeric scope if the interface name isn't resolvable.
  return "\(bare)%\(scopeID)"
}

/// Canonical presentation form (inet_ntop) of an IPv4 or IPv6 address string.
/// Returns nil if the string is not a syntactically valid numeric IP address.
func canonicalIPAddress(_ presentation: String) -> String? {
  guard !containsNUL(presentation) else { return nil }
  var address4 = in_addr()
  if presentation.withCString({ inet_pton(AF_INET, $0, &address4) }) == 1 {
    var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
    _ = withUnsafePointer(to: &address4) { ptr in
      inet_ntop(AF_INET, ptr, &buf, socklen_t(INET_ADDRSTRLEN))
    }
    return buf.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
  }

  let (bare, scopeID) = parseIPv6Scoped(presentation)
  if presentation.contains("%") {
    // Zone identifiers are only valid if successfully resolved to a non-zero index,
    // and only on non-global addresses (RFC 4007 §11).
    guard scopeID != 0 else { return nil }
    guard let parsed = ParsedIPAddress(bare), parsed.scope != .global else { return nil }
  }
  var address6 = in6_addr()
  if bare.withCString({ inet_pton(AF_INET6, $0, &address6) }) == 1 {
    return ipv6String(address6, scopeID: scopeID)
  }

  return nil
}

/// The routing scope of a numeric IP address.
enum IPAddressScope: Sendable, Equatable {
  case global
  case privateNetwork
  case carrierGradeNAT
  case linkLocal
  case loopback
  case unspecified
  case multicast
}

/// A parsed numeric IP address whose IPv4-mapped IPv6 form is normalized to IPv4.
struct ParsedIPAddress: Hashable, Sendable {
  private enum Family: Hashable, Sendable {
    case ipv4
    case ipv6
  }

  private let family: Family
  private let bytes: [UInt8]

  private init(family: Family, bytes: [UInt8]) {
    self.family = family
    self.bytes = bytes
  }

  init?(_ presentation: String) {
    guard !containsNUL(presentation) else { return nil }
    var address4 = in_addr()
    if presentation.withCString({ inet_pton(AF_INET, $0, &address4) }) == 1 {
      self.family = .ipv4
      self.bytes = withUnsafeBytes(of: &address4) { Array($0) }
      return
    }

    let bare: String
    if let percentIdx = presentation.firstIndex(of: "%") {
      let zone = presentation[presentation.index(after: percentIdx)...]
      guard !zone.isEmpty else { return nil }
      bare = String(presentation[..<percentIdx])
    } else {
      bare = presentation
    }

    var address6 = in6_addr()
    guard bare.withCString({ inet_pton(AF_INET6, $0, &address6) }) == 1 else {
      return nil
    }

    let ipv6Bytes = withUnsafeBytes(of: &address6) { Array($0) }
    guard ipv6Bytes.count == 16 else { return nil }

    // IPv4-mapped IPv6 addresses (::ffff:a.b.c.d) have IPv4 routing semantics.
    if ipv6Bytes[0..<10].allSatisfy({ $0 == 0 })
      && ipv6Bytes[10] == 0xff
      && ipv6Bytes[11] == 0xff
    {
      self.family = .ipv4
      self.bytes = Array(ipv6Bytes[12..<16])
    } else {
      self.family = .ipv6
      self.bytes = ipv6Bytes
    }
  }

  var scope: IPAddressScope {
    switch family {
    case .ipv4:
      let first = bytes[0]
      let second = bytes[1]
      if first == 10
        || (first == 172 && (16...31).contains(second))
        || (first == 192 && second == 168)
      {
        return .privateNetwork
      }
      if first == 100 && (64...127).contains(second) { return .carrierGradeNAT }
      if first == 169 && second == 254 { return .linkLocal }
      if first == 127 { return .loopback }
      if bytes.allSatisfy({ $0 == 0 }) { return .unspecified }
      if first & 0xf0 == 0xe0 { return .multicast }
      return .global

    case .ipv6:
      if bytes.allSatisfy({ $0 == 0 }) { return .unspecified }
      if bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1 { return .loopback }
      if bytes[0] & 0xfe == 0xfc { return .privateNetwork }
      if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 { return .linkLocal }
      if bytes[0] == 0xff { return .multicast }
      return .global
    }
  }

  /// Returns whether this address is eligible to be a globally routable public address.
  /// Rejects non-globally-reachable entries from the IANA IPv4 and IPv6 Special-Purpose Address
  /// Registries (RFC 6890, RFC 5737, RFC 2544, RFC 1112, RFC 8215, RFC 6666, RFC 9780, RFC 3849,
  /// RFC 9637, RFC 9602, etc.), and IPv6 outside 2000::/3 other than 64:ff9b::/96, which the IANA
  /// IPv6 Address Space registry reserves (including site-local fec0::/10, RFC 3879). A
  /// 64:ff9b::/96 address is accepted only when the IPv4 address it embeds is (RFC 6052 section
  /// 3.1).
  var isGloballyRoutablePublicAddress: Bool {
    guard scope == .global else { return false }
    switch family {
    case .ipv4:
      let first = bytes[0]
      let second = bytes[1]
      let third = bytes[2]
      let fourth = bytes[3]
      if first == 0 { return false }
      // 192.0.0.0/24 (RFC 6890):
      // 192.0.0.9/32 (PCP Anycast, RFC 7723) and 192.0.0.10/32 (TURN Anycast, RFC 8155)
      // are marked Globally Reachable in the IANA IPv4 Special-Purpose Address Registry.
      // All other addresses in 192.0.0.0/24 are not globally reachable.
      if first == 192 && second == 0 && third == 0 {
        return fourth == 9 || fourth == 10
      }
      // 192.0.2.0/24 (TEST-NET-1, RFC 5737)
      if first == 192 && second == 0 && third == 2 { return false }
      // 192.88.99.0/24 (6to4 relay anycast, RFC 7526)
      if first == 192 && second == 88 && third == 99 { return false }
      // 198.18.0.0/15 (Benchmarking, RFC 2544)
      if first == 198 && (second == 18 || second == 19) { return false }
      // 198.51.100.0/24 (TEST-NET-2, RFC 5737)
      if first == 198 && second == 51 && third == 100 { return false }
      // 203.0.113.0/24 (TEST-NET-3, RFC 5737)
      if first == 203 && second == 0 && third == 113 { return false }
      // 240.0.0.0/4 (Class E reserved / broadcast, RFC 1112)
      if first >= 240 { return false }
      return true

    case .ipv6:
      // 64:ff9b:1::/48 (Local-Use IPv4/IPv6 Translation, RFC 8215)
      // Note: 64:ff9b::/96 (Well-Known Prefix, RFC 6052) IS marked Globally Reachable.
      if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b
        && bytes[4] == 0x00 && bytes[5] == 0x01
      {
        return false
      }
      // 100::/64 (Discard-Only, RFC 6666) & 100:0:0:1::/64 (Dummy IPv6 Prefix, RFC 9780)
      if bytes[0] == 0x01 && bytes[1] == 0x00 && bytes[2..<7].allSatisfy({ $0 == 0 })
        && (bytes[7] == 0x00 || bytes[7] == 0x01)
      {
        return false
      }
      // 64:ff9b::/96 (Well-Known Prefix, RFC 6052) is globally reachable although it lies
      // outside 2000::/3, but only for the IPv4 address it embeds in its last four bytes: RFC 6052
      // section 3.1 forbids the prefix for non-global IPv4 addresses, so the embedded address
      // must pass the IPv4 checks above.
      if bytes[0] == 0x00 && bytes[1] == 0x64 && bytes[2] == 0xff && bytes[3] == 0x9b
        && bytes[4..<12].allSatisfy({ $0 == 0 })
      {
        return ParsedIPAddress(family: .ipv4, bytes: Array(bytes[12..<16]))
          .isGloballyRoutablePublicAddress
      }
      // fec0::/10 (deprecated site-local, RFC 3879). Also covered by the 2000::/3 rule below;
      // named here because it was once a valid unicast scope.
      if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0xc0 { return false }
      // IANA assigns IPv6 unicast only from 2000::/3 (RFC 4291 section 2.4, IANA IPv6 Address
      // Space registry); everything else is reserved by the IETF, including the deprecated
      // IPv4-compatible ::/96 and the former OSI NSAP 200::/7 (RFC 4048).
      if bytes[0] & 0xe0 != 0x20 { return false }
      // 2001::/23 (IETF Protocol Assignments, RFC 2928):
      // By default, addresses within 2001::/23 are not globally reachable unless permitted
      // by a more specific allocation in the IANA IPv6 Special-Purpose Address Registry.
      if bytes[0] == 0x20 && bytes[1] == 0x01 && (bytes[2] & 0xfe) == 0x00 {
        let third = bytes[2]
        let fourth = bytes[3]

        // 2001:1::1/128 (PCP Anycast), 2001:1::2/128 (TURN Anycast), 2001:1::3/128 (DNS-SD Anycast)
        if third == 0x00 && fourth == 0x01
          && bytes[4..<15].allSatisfy({ $0 == 0 })
          && (bytes[15] == 1 || bytes[15] == 2 || bytes[15] == 3)
        {
          return true
        }

        // 2001:3::/32 (AMT, RFC 7450)
        if third == 0x00 && fourth == 0x03 {
          return true
        }

        // 2001:4:112::/48 (AS112-v6, RFC 7535)
        if third == 0x00 && fourth == 0x04 && bytes[4] == 0x01 && bytes[5] == 0x12 {
          return true
        }

        // 2001:20::/28 (ORCHIDv2, RFC 7343)
        if third == 0x00 && (fourth & 0xf0) == 0x20 {
          return true
        }

        // 2001:30::/28 (Drone Remote ID DETs, RFC 9374)
        if third == 0x00 && (fourth & 0xf0) == 0x30 {
          return true
        }

        // All other addresses in 2001::/23 (e.g. 2001::/32 Teredo, 2001:2::/48 benchmarking,
        // 2001:5::/32 unallocated, 2001:10::/28 deprecated) are not globally reachable.
        return false
      }

      // 2001:db8::/32 (Documentation, RFC 3849)
      if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
        return false
      }
      // 3fff::/20 (Documentation, RFC 9637)
      if bytes[0] == 0x3f && bytes[1] == 0xff && (bytes[2] & 0xf0) == 0x00 {
        return false
      }
      // 5f00::/16 (Segment Routing SRv6 SIDs, RFC 9602)
      if bytes[0] == 0x5f && bytes[1] == 0x00 {
        return false
      }
      return true
    }
  }

  /// The canonical dotted-quad form when the address has IPv4 routing semantics.
  var canonicalIPv4Presentation: String? {
    guard family == .ipv4 else { return nil }
    return bytes.map(String.init).joined(separator: ".")
  }
}

private enum IPAddressScopeIdentifier: Hashable {
  case interfaceIndex(UInt32)
  case interfaceName(String)
}

private func ipAddressScopeIdentifier(in presentation: String) -> IPAddressScopeIdentifier? {
  let parts = presentation.split(separator: "%", maxSplits: 1)
  guard parts.count == 2 else { return nil }

  let identifier = String(parts[1])
  if let index = UInt32(identifier) {
    return .interfaceIndex(index)
  }
  let index = if_nametoindex(identifier)
  if index != 0 {
    return .interfaceIndex(index)
  }
  return .interfaceName(identifier)
}

/// Returns the routing scope of a numeric IPv4 or IPv6 address.
@inline(__always)
func ipAddressScope(of presentation: String) -> IPAddressScope? {
  guard let parsed = ParsedIPAddress(presentation) else { return nil }
  if presentation.contains("%") {
    // Zone indices (%zone) are only valid for non-global scopes where address space is ambiguous
    // without an interface qualifier (RFC 4007 §11). Global or reserved addresses with a zone index
    // are malformed.
    guard parsed.scope == .linkLocal || parsed.scope == .multicast else {
      return nil
    }
    guard ipAddressScopeIdentifier(in: presentation) != nil else {
      return nil
    }
  }
  return parsed.scope
}

/// Returns whether two numeric address presentations identify the same IP address.
///
/// IPv6 compression and hexadecimal case are ignored. When either presentation
/// includes a scope suffix, both suffixes must identify the same interface.
/// IPv4-mapped IPv6 addresses compare equal to their embedded IPv4 address.
@inline(__always)
func ipAddressesAreEqual(_ lhs: String, _ rhs: String) -> Bool {
  guard let left = ParsedIPAddress(lhs), let right = ParsedIPAddress(rhs) else {
    return lhs == rhs
  }
  guard left == right else { return false }
  let leftScopeIdentifier = ipAddressScopeIdentifier(in: lhs)
  let rightScopeIdentifier = ipAddressScopeIdentifier(in: rhs)
  guard leftScopeIdentifier != nil || rightScopeIdentifier != nil else { return true }
  return leftScopeIdentifier == rightScopeIdentifier
}

/// Returns whether the numeric address can be routed globally.
@inline(__always)
func isGloballyRoutableIPAddress(_ presentation: String) -> Bool {
  ipAddressScope(of: presentation) == .global
}

/// Returns whether the numeric address is a valid, globally routable public IP.
///
/// Rejects private networks (RFC 1918, ULA), CGNAT (RFC 6598), link-local, loopback,
/// multicast, unspecified, documentation / test networks (RFC 5737, RFC 3849),
/// benchmark ranges (RFC 2544, RFC 5180), Class E reserved (240.0.0.0/4), limited broadcast,
/// IPv6 outside the 2000::/3 unicast space other than 64:ff9b::/96 (so deprecated site-local
/// fec0::/10 and IPv4-compatible ::/96 too), a 64:ff9b::/96 address embedding an IPv4 address
/// rejected here, any address with a scope/zone index (%zone), and any string containing a NUL.
@inline(__always)
func isGloballyRoutablePublicIP(_ presentation: String) -> Bool {
  guard !presentation.contains("%") else { return false }
  guard let parsed = ParsedIPAddress(presentation) else { return false }
  return parsed.isGloballyRoutablePublicAddress
}

/// Returns the address presentation to send to an ASN resolver.
///
/// IPv4-mapped IPv6 addresses use their canonical dotted-quad form so resolvers
/// select the IPv4 lookup path. Non-global and invalid addresses return `nil`.
@inline(__always)
func asnLookupAddress(for presentation: String) -> String? {
  guard let address = ParsedIPAddress(presentation), address.scope == .global else {
    return nil
  }
  return address.canonicalIPv4Presentation ?? presentation
}

/// Reverse-nibble form of an IPv6 address for DNS-based lookups (Cymru
/// `origin6.asn.cymru.com`, IP6.ARPA reverse zones, etc.). Returns the fully
/// expanded address with each hex digit reversed and dot-separated, e.g.
/// `2001:db8::1` → `"1.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.0.8.b.d.0.1.0.0.2"`.
/// Returns nil if the input isn't a parseable IPv6 address. Scope suffix `%zone`
/// is stripped before parsing.
public func reverseIPv6Nibbles(_ ip: String) -> String? {
  guard !containsNUL(ip) else { return nil }
  let (bare, _) = parseIPv6Scoped(ip)
  var addr = in6_addr()
  guard bare.withCString({ inet_pton(AF_INET6, $0, &addr) }) == 1 else { return nil }
  // in6_addr is 16 bytes (8 UInt16s in big-endian). Walk byte-by-byte for
  // straightforward nibble extraction.
  let bytes: [UInt8] = withUnsafeBytes(of: &addr) { raw in
    Array(raw.bindMemory(to: UInt8.self))
  }
  guard bytes.count == 16 else { return nil }
  let hexDigits = "0123456789abcdef"
  let hexArr = Array(hexDigits)
  var nibbles: [Character] = []
  nibbles.reserveCapacity(32)
  for b in bytes {
    nibbles.append(hexArr[Int(b >> 4)])
    nibbles.append(hexArr[Int(b & 0x0F)])
  }
  // Reverse and dot-join.
  return nibbles.reversed().map(String.init).joined(separator: ".")
}

/// Returns true if the IPv4 string is in RFC1918 private or 169.254/16 link-local space.
@inline(__always)
public func isPrivateIPv4(_ ip: String) -> Bool {
  guard detectAddressFamily(ip) == AF_INET else { return false }
  guard let scope = ParsedIPAddress(ip)?.scope else { return false }
  return scope == .privateNetwork || scope == .linkLocal
}

/// Returns true if the IPv4 string is in RFC6598 CGNAT range (100.64.0.0/10).
///
/// Note: This range is used by both ISP CGNAT and overlay networks like Tailscale.
/// Use `VPNContext` to distinguish between them during classification.
@inline(__always)
public func isCGNATIPv4(_ ip: String) -> Bool {
  guard detectAddressFamily(ip) == AF_INET else { return false }
  return ParsedIPAddress(ip)?.scope == .carrierGradeNAT
}

typealias NameInfoLookup = (
  UnsafePointer<sockaddr>?,
  socklen_t,
  UnsafeMutablePointer<CChar>?,
  socklen_t,
  UnsafeMutablePointer<CChar>?,
  socklen_t,
  Int32
) -> Int32

/// Performs a best-effort reverse DNS lookup for the given IP string (IPv4 or IPv6).
///
/// Numeric fallback text is not a hostname and is therefore rejected.
/// - Returns: A hostname if one exists, otherwise nil. Blocking but bounded by system resolver.
public func reverseDNS(_ ip: String) -> String? {
  reverseDNS(ip, using: getnameinfo)
}

/// Testable implementation that accepts the platform name-info lookup function.
func reverseDNS(_ ip: String, using lookup: NameInfoLookup) -> String? {
  let family = detectAddressFamily(ip)
  if family == AF_INET {
    var sin = sockaddr_in()
    sin.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    sin.sin_family = sa_family_t(AF_INET)
    let ok = ip.withCString { cs in inet_pton(AF_INET, cs, &sin.sin_addr) }
    guard ok == 1 else { return nil }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let res = withUnsafePointer(to: &sin) { aptr in
      aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saptr in
        lookup(
          saptr, socklen_t(MemoryLayout<sockaddr_in>.size), &host, socklen_t(host.count), nil, 0,
          NI_NAMEREQD
        )
      }
    }
    if res == 0 {
      return host.withUnsafeBufferPointer { ptr in
        String(cString: ptr.baseAddress!)
      }
    }
    return nil
  } else if family == AF_INET6 {
    let (bare, scopeID) = parseIPv6Scoped(ip)
    var sin6 = sockaddr_in6()
    sin6.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
    sin6.sin6_family = sa_family_t(AF_INET6)
    sin6.sin6_scope_id = scopeID
    let ok = bare.withCString { cs in inet_pton(AF_INET6, cs, &sin6.sin6_addr) }
    guard ok == 1 else { return nil }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    let res = withUnsafePointer(to: &sin6) { aptr in
      aptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saptr in
        lookup(
          saptr, socklen_t(MemoryLayout<sockaddr_in6>.size), &host, socklen_t(host.count), nil, 0,
          NI_NAMEREQD)
      }
    }
    if res == 0 {
      return host.withUnsafeBufferPointer { ptr in
        String(cString: ptr.baseAddress!)
      }
    }
    return nil
  }
  return nil
}

@inline(__always)
func monotonicNow() -> TimeInterval {
  var ts = timespec()
  #if os(macOS) || os(iOS) || os(tvOS) || os(watchOS)
    _ = clock_gettime(CLOCK_MONOTONIC, &ts)
  #else
    _ = clock_gettime(CLOCK_MONOTONIC, &ts)
  #endif
  return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000
}

/// Maximum number of blocking syscalls SwiftFTR allows to execute at once.
///
/// Eight workers preserve useful parallelism for DNS and ASN batches while placing a firm upper
/// bound on the threads that can be occupied by slow system resolver and socket calls. Additional
/// operations wait in `OperationQueue` without occupying a Dispatch or Swift cooperative-executor
/// worker.
private let blockingIOConcurrencyLimit = 8

extension TaskPriority {
  fileprivate var blockingIOQualityOfService: QualityOfService {
    if self >= .high { return .userInitiated }
    if self >= .medium { return .default }
    if self >= .low { return .utility }
    return .background
  }

  fileprivate var blockingIOQueuePriority: Operation.QueuePriority {
    if self >= .high { return .veryHigh }
    if self >= .medium { return .normal }
    if self >= .low { return .low }
    return .veryLow
  }
}

/// Raised when a blocking operation outlives the deadline its caller supplied.
///
/// The caller is resumed; the underlying syscall keeps running on its executor worker until it
/// returns on its own. Callers that can degrade (reverse DNS, public-IP discovery) should treat
/// this as "no answer" rather than as a trace failure.
struct BlockingIOTimeout: Error {}

/// Guards a checked continuation so exactly one of the competing outcomes — the operation
/// finishing, the caller being cancelled, or the deadline elapsing — resumes it.
///
/// The losers of that race observe `hasResumed` and drop their result. This is what allows the
/// executor to honor cancellation without reintroducing the double-resume or stranded-continuation
/// hazards that a private, uncancellable queue avoided by construction.
private final class ContinuationBox<T: Sendable>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, Error>?

  init(_ continuation: CheckedContinuation<T, Error>) {
    self.continuation = continuation
  }

  /// Resumes the continuation if no other outcome has claimed it. Returns whether this call won.
  @discardableResult
  func resume(with result: Result<T, Error>) -> Bool {
    lock.lock()
    guard let claimed = continuation else {
      lock.unlock()
      return false
    }
    continuation = nil
    lock.unlock()
    claimed.resume(with: result)
    return true
  }
}

/// A bounded bridge from Swift concurrency to synchronous system calls.
///
/// `OperationQueue` retains pending operations but submits no more than the configured number to
/// its Dispatch-backed workers.
///
/// Cancelling the calling task removes the operation if it has not started, and resumes the caller
/// promptly either way. A syscall already in flight still runs to completion on its worker — the
/// caller stops waiting for it, but the executor slot is not reclaimed until it returns.
final class BlockingIOExecutor: Sendable {
  private let operationQueue: OperationQueue
  /// One permit per worker for STUN sweeps, taken before a sweep opens its sockets, so sweeps
  /// queued behind this executor hold none.
  let stunSweepAdmission: _ConcurrencySemaphore
  /// Operations handed to the queue so far, for tests that check nothing was submitted.
  let submissions = SubmissionCounter()

  /// A count behind a lock.
  final class SubmissionCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
  }

  init(maximumConcurrentOperations: Int, name: String) {
    precondition(maximumConcurrentOperations > 0)

    let operationQueue = OperationQueue()
    operationQueue.name = name
    operationQueue.maxConcurrentOperationCount = maximumConcurrentOperations
    operationQueue.qualityOfService = .utility
    self.operationQueue = operationQueue
    stunSweepAdmission = _ConcurrencySemaphore(maxConcurrent: maximumConcurrentOperations)
  }

  /// - Parameter deadline: Seconds the caller will wait before abandoning the operation with
  ///   ``BlockingIOTimeout``. `nil` waits for as long as the syscall takes.
  func run<T: Sendable>(
    priority: TaskPriority,
    deadline: TimeInterval? = nil,
    _ operation: @Sendable @escaping () throws -> T
  ) async throws -> T {
    let queuedOperation = BlockOperation()
    let deadlineTimer = DeadlineTimerBox()

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
        let box = ContinuationBox(continuation)

        // Weak, because an operation cancelled while queued keeps its block without ever
        // running it, and a block that held the operation would keep both alive for good.
        queuedOperation.addExecutionBlock { [weak queuedOperation] in
          // Whichever way this block exits, drop the timer: it holds the handler, which holds
          // this operation, so leaving it armed would keep all three alive.
          defer { deadlineTimer.cancel() }
          // A cancelled operation that already started still runs its block; skip the syscall
          // rather than paying for work whose result nobody can observe.
          guard queuedOperation?.isCancelled != true else {
            box.resume(with: .failure(CancellationError()))
            return
          }
          box.resume(with: Result { try operation() })
        }
        queuedOperation.qualityOfService = priority.blockingIOQualityOfService
        queuedOperation.queuePriority = priority.blockingIOQueuePriority

        // Losing a cancellation race before submission must not strand the continuation.
        guard !Task.isCancelled else {
          box.resume(with: .failure(CancellationError()))
          return
        }

        if let deadline {
          deadlineTimer.arm(after: deadline) {
            // An operation cancelled while still queued never runs its block, so the block
            // cannot be what releases the timer.
            defer { deadlineTimer.cancel() }
            if box.resume(with: .failure(BlockingIOTimeout())) {
              queuedOperation.cancel()
            }
          }
        }

        cancellationBridge.register(queuedOperation, box: box)

        // `onCancel` may have run since the check above, before there was anything registered
        // for it to resume. Checking again now closes that window: a cancellation from here on
        // finds the registration. Do not enqueue instead and rely on the operation finishing,
        // because a cancelled operation still waits for a free worker before it finishes.
        guard !Task.isCancelled else {
          cancellationBridge.cancel(queuedOperation)
          deadlineTimer.cancel()
          return
        }
        submissions.increment()
        operationQueue.addOperation(queuedOperation)
      }
    } onCancel: {
      // Resume first. Cancelling a queued operation finishes it without running its block, and
      // finishing clears its registration, so cancelling first could leave nothing to resume.
      cancellationBridge.cancel(queuedOperation)
      queuedOperation.cancel()
      deadlineTimer.cancel()
    }
  }
}

/// Bridges the synchronous `onCancel` handler to the type-erased continuation it must resume.
///
/// `onCancel` cannot name the generic `ContinuationBox<T>` of the call it belongs to, so each
/// in-flight operation registers a type-erased resume closure here for the duration of its run.
///
/// The registration is also a backstop against a stranded caller: an operation that finishes
/// while still registered resumes its caller, which is a no-op whenever the block, the deadline
/// or `onCancel` got there first. It is only a backstop, because a cancelled operation does not
/// finish until a worker is free to dequeue it.
private final class BlockingIOCancellationBridge: @unchecked Sendable {
  private let lock = NSLock()
  private var pending: [ObjectIdentifier: @Sendable () -> Void] = [:]

  func register<T: Sendable>(_ operation: Operation, box: ContinuationBox<T>) {
    let key = ObjectIdentifier(operation)
    lock.lock()
    pending[key] = { box.resume(with: .failure(CancellationError())) }
    lock.unlock()
    operation.completionBlock = { [weak self] in
      self?.resumeAndForget(key)
    }
  }

  func cancel(_ operation: Operation) {
    resumeAndForget(ObjectIdentifier(operation))
  }

  private func resumeAndForget(_ key: ObjectIdentifier) {
    lock.lock()
    let resume = pending.removeValue(forKey: key)
    lock.unlock()
    resume?()
  }
}

private let cancellationBridge = BlockingIOCancellationBridge()

/// Holds the timer backing a `deadline`, so both the operation completing and the caller being
/// cancelled can stop it without leaking a pending timer per call.
final class DeadlineTimerBox: @unchecked Sendable {
  private let lock = NSLock()
  private var timer: DispatchSourceTimer?
  private var isCancelled = false

  func arm(after seconds: TimeInterval, _ fire: @escaping @Sendable () -> Void) {
    lock.lock()
    defer { lock.unlock() }

    // Decide before creating the source: libdispatch traps when a source is released without
    // ever having been resumed, so a cancelled box must not make one it will only throw away.
    guard !isCancelled else { return }

    let source = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
    source.schedule(deadline: .now() + seconds)
    source.setEventHandler(handler: fire)
    timer = source
    // Resumed under the lock, so `cancel()` only ever sees a source that is safe to release.
    source.resume()
  }

  func cancel() {
    lock.lock()
    let source = timer
    timer = nil
    isCancelled = true
    lock.unlock()
    source?.cancel()
  }
}

let blockingIOExecutor = BlockingIOExecutor(
  maximumConcurrentOperations: blockingIOConcurrencyLimit,
  name: "com.networkweather.SwiftFTR.blocking-io"
)

/// Runs a blocking syscall (socket I/O, STUN, legacy DNS clients) on a bounded Dispatch-backed
/// executor rather than Swift's cooperative executor.
///
/// Cancelling the calling task removes the operation if it has not started, and resumes the caller
/// with `CancellationError` either way. A syscall already in flight runs to completion on its
/// worker: the caller stops waiting, but the executor slot is held until it returns. Bound anything
/// that can stall — an unresponsive resolver holds `getaddrinfo` and `getnameinfo` for 30 seconds —
/// with `deadline`, and prefer degrading over waiting.
///
/// Callers should pass lightweight closures that capture only the values required by the syscall.
///
/// - Parameter deadline: Seconds to wait before abandoning the operation with ``BlockingIOTimeout``.
func runDetachedBlockingIO<T: Sendable>(
  priority: TaskPriority = .userInitiated,
  deadline: TimeInterval? = nil,
  _ operation: @Sendable @escaping () throws -> T
) async throws -> T {
  let executor = TestSeams.blockingIOExecutor ?? blockingIOExecutor
  return try await executor.run(priority: priority, deadline: deadline, operation)
}

/// The executor that resolves literal destinations under `.auto` (NAT64 synthesis needs
/// `getaddrinfo`), one slot of its own, so name lookups stalled in every slot of
/// ``blockingIOExecutor`` cannot hold back a probe of a numeric address: the case a host app
/// diagnosing broken DNS relies on.
let literalLookupExecutor = BlockingIOExecutor(
  maximumConcurrentOperations: 1, name: "com.networkweather.SwiftFTR.literal-lookup")

/// Runs `lookup`, a blocking call, in a slot of `executor` (by default the task's
/// `TestSeams.blockingIOExecutor` or ``blockingIOExecutor``) and waits for it until `deadline`, an
/// instant on `clock`.
///
/// Nothing is submitted once the deadline has passed, and the worker checks it again before it
/// calls `lookup`. The event that ends the wait decides, recorded as it happens: the deadline
/// (`nil`), or `lookup`'s outcome, value or error, which the worker takes only if `lookup`
/// returned before the deadline (`nil` otherwise). Nothing read after the wait changes that, except
/// that the calling task's cancellation comes first (`CancellationError`). A queued lookup is withdrawn when the wait ends
/// first; one already running finishes in its slot and its outcome is dropped. Read seams and
/// the clock before calling: `lookup` runs on a worker, which cannot see task-locals.
func awaitBlockingLookup<T: Sendable>(
  until deadline: TimeInterval, clock: DiscoveryClock, on executor: BlockingIOExecutor? = nil,
  _ lookup: @escaping @Sendable () throws -> T
) async throws -> T? {
  try Task.checkCancellation()
  guard !clock.hasPassed(deadline) else { return nil }
  let pool = executor ?? TestSeams.blockingIOExecutor ?? blockingIOExecutor
  let outcome = await withTaskGroup(of: Result<T, Error>?.self) { group -> Result<T, Error>? in
    group.addTask {
      do {
        return try await pool.run(priority: .userInitiated) { () -> Result<T, Error>? in
          guard !clock.hasPassed(deadline) else { return nil }
          let outcome = Result { try lookup() }
          // Recorded as the lookup returns: in time, or after the deadline.
          return clock.hasPassed(deadline) ? nil : outcome
        }
      } catch {
        return .failure(error)
      }
    }
    group.addTask {
      await clock.sleep(until: deadline)
      return nil
    }
    // The first to finish decides; the other is cancelled, which withdraws a queued lookup.
    defer { group.cancelAll() }
    return await group.next() ?? nil
  }
  if let afterDecided = TestSeams.afterLookupDecided { await afterDecided() }
  try Task.checkCancellation()
  guard let outcome else { return nil }
  return try outcome.get()
}
