import Foundation

/// Coarse category for a hop in the path.
public enum HopCategory: String, Sendable, Codable {
  case local = "LOCAL"
  case isp = "ISP"
  case transit = "TRANSIT"
  case destination = "DESTINATION"
  case unknown = "UNKNOWN"
  case vpn = "VPN"  // Any hop through a VPN tunnel (CGNAT, private IPs after tunnel, etc.)
}

/// A hop annotated with ASN and category information.
public struct ClassifiedHop: Sendable, Codable {
  public let ttl: Int
  public let ip: String?
  public let rtt: TimeInterval?
  public let asn: Int?
  public let asName: String?
  public let category: HopCategory
  /// Hostname from reverse DNS lookup
  public let hostname: String?
  /// What actually happened at this hop. See ``HopOutcome``.
  ///
  /// Carries through from the underlying ``TraceHop``, so a hop refused by a router is
  /// distinguishable from one that forwarded the probe on, and both from one never sent.
  public let outcome: HopOutcome

  /// Creates a classified hop, inferring ``outcome`` from the other fields.
  ///
  /// Retains the callable shape published before ``HopOutcome`` existed.
  public init(
    ttl: Int,
    ip: String?,
    rtt: TimeInterval?,
    asn: Int?,
    asName: String?,
    category: HopCategory,
    hostname: String? = nil
  ) {
    self.init(
      ttl: ttl, ip: ip, rtt: rtt, asn: asn, asName: asName, category: category,
      hostname: hostname, outcome: ip == nil ? .timedOut : .replied)
  }

  public init(
    ttl: Int,
    ip: String?,
    rtt: TimeInterval?,
    asn: Int?,
    asName: String?,
    category: HopCategory,
    hostname: String? = nil,
    outcome: HopOutcome
  ) {
    self.ttl = ttl
    self.ip = ip
    self.rtt = rtt
    self.asn = asn
    self.asName = asName
    self.category = category
    self.hostname = hostname
    self.outcome = outcome
  }
}

/// Result of a classified trace including destination/public IP metadata.
public struct ClassifiedTrace: Sendable, Codable {
  public let destinationHost: String
  public let destinationIP: String
  /// Hostname of the destination IP from reverse DNS
  public let destinationHostname: String?
  /// The public address the hops were classified with, or `nil` if there was none.
  public let publicIP: String?
  /// Where ``publicIP`` came from: the configuration, a seed, the library's resolver or the
  /// caller's. `nil` when there is no public address, or when the caller of
  /// ``TraceClassifier/classify(trace:destinationIP:resolver:timeout:publicIP:vpnContext:)`` built
  /// this result and so knows the source itself.
  public let publicIPSource: PublicIPObservationSource?
  /// Hostname of the public IP from reverse DNS
  public let publicHostname: String?
  public let clientASN: Int?
  public let clientASName: String?
  public let destinationASN: Int?
  public let destinationASName: String?
  public let hops: [ClassifiedHop]
  /// The phase that was still waiting when the trace's overall deadline
  /// (``SwiftFTRConfig/overallTimeout``) passed, or `nil` when no phase was cut short. The hops are
  /// complete either way; what that phase and the phases after it would have added (hostnames,
  /// the public address, ASN data) is missing unless it was already known. A reader from before
  /// 0.19 ignores this field.
  ///
  /// The phase is decided on the monotonic clock as each wait is armed and as each question is
  /// admitted. A process suspended across the deadline (a system sleep, a debugger stop) resumes
  /// with the deadline already passed, and the cut is then attributed to the first phase that
  /// observes it, which may not be the phase that was running when the deadline came.
  public let deadlineExceededPhase: TracePhase?

  public init(
    destinationHost: String,
    destinationIP: String,
    destinationHostname: String? = nil,
    publicIP: String? = nil,
    publicHostname: String? = nil,
    clientASN: Int? = nil,
    clientASName: String? = nil,
    destinationASN: Int? = nil,
    destinationASName: String? = nil,
    hops: [ClassifiedHop]
  ) {
    self.init(
      destinationHost: destinationHost, destinationIP: destinationIP,
      destinationHostname: destinationHostname, publicIP: publicIP, publicIPSource: nil,
      publicHostname: publicHostname, clientASN: clientASN, clientASName: clientASName,
      destinationASN: destinationASN, destinationASName: destinationASName, hops: hops)
  }

  /// Creates a classified trace whose public address names its source.
  public init(
    destinationHost: String,
    destinationIP: String,
    destinationHostname: String? = nil,
    publicIP: String? = nil,
    publicIPSource: PublicIPObservationSource?,
    publicHostname: String? = nil,
    clientASN: Int? = nil,
    clientASName: String? = nil,
    destinationASN: Int? = nil,
    destinationASName: String? = nil,
    hops: [ClassifiedHop]
  ) {
    self.init(
      destinationHost: destinationHost, destinationIP: destinationIP,
      destinationHostname: destinationHostname, publicIP: publicIP, publicIPSource: publicIPSource,
      publicHostname: publicHostname, clientASN: clientASN, clientASName: clientASName,
      destinationASN: destinationASN, destinationASName: destinationASName, hops: hops,
      deadlineExceededPhase: nil)
  }

  /// Creates a classified trace that names the phase its overall deadline cut short.
  public init(
    destinationHost: String,
    destinationIP: String,
    destinationHostname: String? = nil,
    publicIP: String? = nil,
    publicIPSource: PublicIPObservationSource?,
    publicHostname: String? = nil,
    clientASN: Int? = nil,
    clientASName: String? = nil,
    destinationASN: Int? = nil,
    destinationASName: String? = nil,
    hops: [ClassifiedHop],
    deadlineExceededPhase: TracePhase?
  ) {
    self.destinationHost = destinationHost
    self.destinationIP = destinationIP
    self.destinationHostname = destinationHostname
    self.publicIP = publicIP
    self.publicIPSource = publicIPSource
    self.publicHostname = publicHostname
    self.clientASN = clientASN
    self.clientASName = clientASName
    self.destinationASN = destinationASN
    self.destinationASName = destinationASName
    self.hops = hops
    self.deadlineExceededPhase = deadlineExceededPhase
  }
}

/// Context for VPN-aware hop classification.
///
/// When tracing through a VPN tunnel interface, CGNAT addresses (100.64.0.0/10)
/// should be classified as VPN/OVERLAY rather than ISP CGNAT.
public struct VPNContext: Sendable {
  /// Interface being traced (if known)
  public let traceInterface: String?

  /// Whether the trace interface is a VPN tunnel
  public let isVPNTrace: Bool

  /// VPN-assigned local IPs (to help identify VPN hops)
  public let vpnLocalIPs: Set<String>

  public init(
    traceInterface: String? = nil,
    isVPNTrace: Bool = false,
    vpnLocalIPs: Set<String> = []
  ) {
    self.traceInterface = traceInterface
    self.isVPNTrace = isVPNTrace
    self.vpnLocalIPs = vpnLocalIPs
  }

  /// Create context by auto-detecting from interface name.
  ///
  /// If the interface name matches VPN patterns (utun*, ipsec*, ppp*),
  /// the context will be configured for VPN-aware classification.
  /// `vpnLocalIPs` is populated with the v4 and v6 addresses of every VPN
  /// interface detected on the host, so the classifier can tag hops that
  /// land on a VPN local IP as `.vpn` rather than `.transit`.
  public static func forInterface(_ name: String?) -> VPNContext {
    guard let name = name else {
      return VPNContext()
    }
    let isVPN = NetworkInterfaceDiscovery.isVPNInterface(name)
    return VPNContext(
      traceInterface: name,
      isVPNTrace: isVPN,
      vpnLocalIPs: discoverVPNLocalIPs())
  }

  /// Walks `getifaddrs` and collects every v4 and v6 address bound to an
  /// interface whose name matches `NetworkInterfaceDiscovery.isVPNInterface`.
  /// Used to populate `VPNContext.vpnLocalIPs` so the classifier can map a
  /// trace hop's IP back to the VPN side of a split tunnel. Both families
  /// are included — on dual-stack-source / v4-only-tunnel setups, the v6
  /// addresses on the physical interface are NOT in this set (correct
  /// behavior; the v6 trace doesn't go through the VPN).
  ///
  /// Returns an empty set on platforms without `getifaddrs` or on error.
  internal static func discoverVPNLocalIPs() -> Set<String> {
    #if canImport(Darwin)
      var ifaddrsPtr: UnsafeMutablePointer<ifaddrs>?
      guard getifaddrs(&ifaddrsPtr) == 0, let first = ifaddrsPtr else {
        return []
      }
      defer { freeifaddrs(ifaddrsPtr) }

      var ips: Set<String> = []
      var cursor: UnsafeMutablePointer<ifaddrs>? = first
      while let addr = cursor {
        defer { cursor = addr.pointee.ifa_next }
        let name = String(cString: addr.pointee.ifa_name)
        guard NetworkInterfaceDiscovery.isVPNInterface(name) else { continue }
        guard let sa = addr.pointee.ifa_addr else { continue }
        let family = Int32(sa.pointee.sa_family)
        if family == AF_INET {
          let sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
          ips.insert(ipString(sin))
        } else if family == AF_INET6 {
          let sin6 = sa.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
          // Preserve `%zone` suffix for link-local addresses so the set
          // entries match what the classifier sees from a parsed hop.
          ips.insert(ipv6String(sin6.sin6_addr, scopeID: sin6.sin6_scope_id))
        }
      }
      return ips
    #else
      return []
    #endif
  }
}

/// Classifies plain traceroute results into segments and attaches ASN metadata.
public struct TraceClassifier: Sendable {
  public init() {}

  /// Classify a TraceResult into segments using ASN lookups and heuristics.
  ///
  /// The classifier sends nothing to find the public address: it classifies with the one it is
  /// given, or without one. ``SwiftFTR/traceClassified(to:vpnContext:resolver:)`` asks the
  /// configured ``PublicIPResolverStrategy`` for it once, before classifying.
  /// - Parameters:
  ///   - trace: Plain traceroute output to classify.
  ///   - destinationIP: Destination IPv4 or IPv6 address (numeric string) for ASN matching.
  ///   - resolver: ASN resolver to use (DNS- or WHOIS-based).
  ///   - timeout: Per-lookup timeout in seconds.
  ///   - publicIP: The client's public address, of the trace's family, or `nil` to classify
  ///     without one (hops of the client's own network are then labelled TRANSIT, not ISP).
  ///   - vpnContext: Context for VPN-aware classification (optional).
  /// - Returns: A ClassifiedTrace with per-hop categories and ASNs when available.
  public func classify(
    trace: TraceResult,
    destinationIP: String,
    resolver: ASNResolver,
    timeout: TimeInterval = 1.5,
    publicIP: String?,
    vpnContext: VPNContext? = nil
  ) async throws -> ClassifiedTrace {
    let addresses = asnLookupAddresses(
      trace: trace, destinationIP: destinationIP, publicIP: publicIP)
    let asnMap = try? await resolver.resolve(ipv4Addrs: addresses, timeout: timeout)
    return categorize(
      trace: trace, destinationIP: destinationIP, asnMap: asnMap, publicIP: publicIP,
      vpnContext: vpnContext)
  }

  /// The addresses ``classify(trace:destinationIP:resolver:timeout:publicIP:vpnContext:)`` asks
  /// its resolver about: every hop, the destination and the public address, each once, and only
  /// the globally routable ones. Private and other non-global addresses have no meaningful origin
  /// ASN and must not reach a network-backed resolver.
  func asnLookupAddresses(trace: TraceResult, destinationIP: String, publicIP: String?)
    -> [String]
  {
    var allIPs = Set(trace.hops.compactMap { $0.ipAddress })
    allIPs.insert(destinationIP)
    if let publicIP { allIPs.insert(publicIP) }
    return Array(Set(allIPs.compactMap(asnLookupAddress)))
  }

  /// Categories and interpolation for `trace` from the ASN answers in hand, with no lookup:
  /// `asnMap` is `nil` when the lookup failed, which classifies as if no address had an answer.
  func categorize(
    trace: TraceResult,
    destinationIP: String,
    asnMap: [String: ASNInfo]?,
    publicIP: String?,
    vpnContext: VPNContext?
  ) -> ClassifiedTrace {
    let resolvedPublicIP: String? = publicIP
    let clientAS = resolvedPublicIP.flatMap { ip in
      asnLookupAddress(for: ip).flatMap { asnMap?[$0] }
    }
    let clientASN = clientAS?.asn
    let clientASName = clientAS?.name
    let destAS = asnLookupAddress(for: destinationIP).flatMap { asnMap?[$0] }
    let destASN = destAS?.asn
    let destASName = destAS?.name

    // Classify hops
    var out: [ClassifiedHop] = []
    var seenPublicIP = false  // Track if we've seen any public IP yet
    var lastPublicASN: Int? = nil  // Track the last public ASN we saw
    let isVPNTrace = vpnContext?.isVPNTrace ?? false
    let vpnLocalAddresses = vpnContext?.vpnLocalIPs ?? []

    for hop in trace.hops {
      let ip = hop.ipAddress
      var cat: HopCategory = .unknown
      var asn: Int? = nil
      var name: String? = nil
      if let ip = ip {
        let address = ParsedIPAddress(ip)
        let scope = address?.scope
        let isCGNAT = scope == .carrierGradeNAT
        let isNonGlobal = scope != nil && scope != .global
        let isDestination = ipAddressesAreEqual(ip, destinationIP)
        let isVPNLocal = vpnLocalAddresses.contains { ipAddressesAreEqual(ip, $0) }

        // Only globally routable IPs are eligible for ASN metadata.
        if let lookupAddress = asnLookupAddress(for: ip) {
          asn = asnMap?[lookupAddress]?.asn
          name = asnMap?[lookupAddress]?.name
        }

        // Exact address matches take precedence over network heuristics and ASN
        // matching. This also handles alternate IPv6 presentations and mapped v4.
        if isDestination {
          cat = .destination
        } else if isVPNLocal {
          cat = .vpn
        }
        // VPN-aware classification: when tracing through a VPN interface,
        // private IPs (including CGNAT) are VPN infrastructure. Public IPs
        // are classified normally (they're the exit node's upstream ISP/transit).
        else if isVPNTrace {
          if isNonGlobal {
            // Private/CGNAT IPs in VPN trace = VPN infrastructure
            cat = .vpn
          } else if scope == .global {
            // Public IP in VPN trace = exit node's upstream, classify normally
            seenPublicIP = true
            if let asn = asn {
              lastPublicASN = asn
              if let dASN = destASN, asn == dASN {
                cat = .destination
              } else {
                // Exit node's ISP or transit - mark as TRANSIT since it's not OUR ISP
                cat = .transit
              }
            } else {
              cat = .transit
            }
          }
        }
        // Standard (non-VPN) classification
        else if isNonGlobal && !isCGNAT {
          // Non-global IP classification depends on path context.
          if !seenPublicIP {
            // Non-global IP before any public IP = LOCAL (LAN or host scope).
            cat = .local
          } else {
            // Non-global IP after public IP = likely ISP internal routing.
            // If the last public ASN was the client's ISP, this is ISP routing
            if let lastASN = lastPublicASN, let cASN = clientASN, lastASN == cASN {
              cat = .isp
            } else {
              // Could be ISP or transit provider's internal routing
              cat = .isp  // Default to ISP since it's most common
            }
          }
        } else if isCGNAT {
          // CGNAT indicates ISP (in non-VPN context)
          cat = .isp
        } else if scope == .global {
          // Public IP
          seenPublicIP = true
          if let asn = asn {
            lastPublicASN = asn
            if let cASN = clientASN, asn == cASN {
              cat = .isp
            } else if let dASN = destASN, asn == dASN {
              cat = .destination
            } else {
              cat = .transit
            }
          } else {
            // No ASN found for a public IP: mark as TRANSIT per spec
            cat = .transit
          }
        }
      }
      out.append(
        ClassifiedHop(
          ttl: hop.ttl,
          ip: ip,
          rtt: hop.rtt,
          asn: asn,
          asName: name,
          category: cat,
          hostname: hop.hostname,
          outcome: hop.outcome
        )
      )
    }

    // Interpolate non-reported segments (ip == nil) that are sandwiched between
    // identical categories (and, when possible, the same ASN) on both sides.
    if out.count >= 3 {
      var filled = out
      var i = 0
      while i < filled.count {
        // Find a run of missing replies
        if filled[i].ip == nil {
          let start = i
          var end = i
          while end < filled.count && filled[end].ip == nil { end += 1 }
          let leftIdx = start - 1
          let rightIdx = end
          if leftIdx >= 0 && rightIdx < filled.count {
            let left = filled[leftIdx]
            let right = filled[rightIdx]
            if left.category != .unknown && right.category != .unknown
              && left.category == right.category
            {
              // Category to fill
              let cat = left.category
              // ASN to fill if consistent on both sides
              var fillASN: Int? = nil
              var fillName: String? = nil
              if let la = left.asn, let ra = right.asn, la == ra {
                fillASN = la
                fillName = left.asName ?? right.asName
              }
              for k in start..<end {
                let hop = filled[k]
                filled[k] = ClassifiedHop(
                  ttl: hop.ttl,
                  ip: hop.ip,
                  rtt: hop.rtt,
                  asn: fillASN,
                  asName: fillName,
                  category: cat,
                  hostname: hop.hostname,
                  outcome: hop.outcome
                )
              }
            }
          }
          i = end
        } else {
          i += 1
        }
      }
      out = filled
    }

    return ClassifiedTrace(
      destinationHost: trace.destination,
      destinationIP: destinationIP,
      destinationHostname: nil,  // Will be filled by SwiftFTR.traceClassified
      publicIP: resolvedPublicIP,
      publicHostname: nil,  // Will be filled by SwiftFTR.traceClassified
      clientASN: clientASN,
      clientASName: clientASName,
      destinationASN: destASN,
      destinationASName: destASName,
      hops: out
    )
  }
}
