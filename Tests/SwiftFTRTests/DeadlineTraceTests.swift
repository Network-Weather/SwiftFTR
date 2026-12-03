import Foundation
import Testing
import os

@testable import SwiftFTR

/// A clock that stands still until the test moves it, so no deadline passes for a slow test.
final class ManualClock: @unchecked Sendable {
  private let lock = NSLock()
  private var current: TimeInterval = 1_000
  private var reads = 0
  private var scheduled: (read: Int, seconds: TimeInterval)?
  func jump(by seconds: TimeInterval) { lock.withLock { current += seconds } }
  /// Moves the clock by `seconds` just before its `read`th reading (counted from 1).
  func jump(by seconds: TimeInterval, atRead read: Int) {
    lock.withLock { scheduled = (read, seconds) }
  }
  var now: @Sendable () -> TimeInterval {
    {
      self.lock.withLock {
        self.reads += 1
        if let scheduled = self.scheduled, scheduled.read == self.reads {
          self.current += scheduled.seconds
        }
        return self.current
      }
    }
  }
}

/// The overall deadline of `traceClassified`, against ``FakeICMPNetwork`` (two hops, both
/// 127.0.0.1) on a clock only the test moves, under a 20 s watchdog with every hold at 60 s.
@Suite("Deadline for classified traces")
struct DeadlineTraceTests {
  static let watchdog: TimeInterval = 20

  /// A reverse-DNS cache that holds lookups of `gated` addresses at a gate (ignoring
  /// cancellation), answers `names` at once, and counts each address it is asked.
  final class PTR: @unchecked Sendable {
    let gate = StallGate()
    let gated: Set<String>
    let names: [String: String]
    private let lock = NSLock()
    private var asked: [String: Int] = [:]
    lazy var cache = RDNSCache(lookupDeadline: 60) { question, _ in
      let address = (["127.0.0.1"] + Array(self.names.keys) + Array(self.gated)).first {
        ReverseDNSQuestion(address: $0) == question
      }
      guard let address else { return .noSuchRecord }
      self.lock.withLock { self.asked[address, default: 0] += 1 }
      if self.gated.contains(address) { await self.gate.waitAsync(limit: 60) }
      return self.names[address].map { .answer($0) } ?? .noSuchRecord
    }

    init(gated: Set<String> = [], names: [String: String] = [:]) {
      self.gated = gated
      self.names = names
    }

    func count(_ address: String) -> Int { lock.withLock { asked[address, default: 0] } }
  }

  /// An ASN resolver the test scripts: it may hold at a gate (ignoring cancellation), or move the
  /// clock before it answers; it counts its calls.
  final class ScriptedASN: ASNResolver, @unchecked Sendable {
    let answers: [String: ASNInfo]
    let gate: StallGate?
    let jump: (ManualClock, TimeInterval)?
    let calls = FaultCounter()

    init(
      _ answers: [String: ASNInfo], gate: StallGate? = nil, jump: (ManualClock, TimeInterval)? = nil
    ) {
      self.answers = answers
      self.gate = gate
      self.jump = jump
    }

    func resolve(ipv4Addrs: [String], timeout: TimeInterval) async throws -> [String: ASNInfo] {
      calls.increment()
      if let gate { await gate.waitAsync(limit: 60) }
      if let (clock, seconds) = jump { clock.jump(by: seconds) }
      return answers.filter { ipv4Addrs.contains($0.key) }
    }
  }

  static func config(
    total: TimeInterval?, noReverseDNS: Bool = false,
    publicIPResolver: PublicIPResolverStrategy = .disabled, resolutionTimeout: TimeInterval = 20
  ) -> SwiftFTRConfig {
    SwiftFTRConfig(
      maxHops: 3, maxWaitMs: 2000, noReverseDNS: noReverseDNS, publicIPDiscoveryTimeout: 60,
      publicIPResolver: publicIPResolver, resolutionTimeout: resolutionTimeout,
      overallTimeout: total)
  }

  static func tracer(_ config: SwiftFTRConfig, ptr: PTR = PTR(), seed: String? = nil) -> SwiftFTR {
    SwiftFTR(
      config: config, rdnsCache: ptr.cache, asnResolver: EmptyASNResolver(),
      publicIPCache: testPublicIPCache(seed))
  }

  /// Starts one classified trace through `network` on `clock`, with `resolve` in place of the
  /// network's own resolution when given.
  static func start(
    _ tracer: SwiftFTR, on network: FakeICMPNetwork, clock: @escaping @Sendable () -> TimeInterval,
    asn: ASNResolver = EmptyASNResolver(), resolve: TestSeams.ResolveHost? = nil,
    send: TestSeams.SendProbe? = nil, host: String = "fake.test"
  ) -> Task<ClassifiedTrace, Error> {
    Task {
      try await TestSeams.$monotonicClock.withValue(clock) {
        try await network.install {
          try await TestSeams.$resolveHost.withValue(resolve ?? TestSeams.resolveHost) {
            try await TestSeams.$sendProbe.withValue(send ?? TestSeams.sendProbe) {
              try await tracer.traceClassified(to: host, resolver: asn)
            }
          }
        }
      }
    }
  }

  static func finish(_ task: Task<ClassifiedTrace, Error>) async throws -> Result<
    ClassifiedTrace, Error
  > {
    try await measure(within: watchdog) { await resultOf { try await task.value } }.0
  }

  static func thrownPhase(_ result: Result<ClassifiedTrace, Error>) -> TracePhase? {
    guard case .failure(let error) = result,
      case .deadlineExceeded(let phase)? = error as? TracerouteError
    else { return nil }
    return phase
  }

  /// `network`'s probe send, which runs `move` as probe `n` goes out, counting sends.
  static func send(
    _ network: FakeICMPNetwork, onSend n: Int = 1, counting sends: Locked<Int> = Locked(0),
    _ move: @escaping @Sendable () -> Void
  ) -> TestSeams.SendProbe {
    let connecting = network.connectingSend
    return { fd, bytes, destination, length in
      if sends.mutate({
        $0 += 1
        return $0
      }) == n {
        move()
      }
      return connecting(fd, bytes, destination, length)
    }
  }

  static func hopSummary(_ trace: ClassifiedTrace) -> [String] {
    trace.hops.map { "\($0.ttl) \($0.ip ?? "*") \($0.outcome)" }
  }

  // MARK: Resolution and the handoff to probing

  @Test(
    "A deadline that ends resolution throws, naming it; resolution's own 20 s cap stays its own",
    arguments: [10.0, 20.0, 30.0])
  func resolutionCut(total: TimeInterval) async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let gate = StallGate()
    defer { gate.open() }
    let entered = FaultCounter()
    let resolved = network.resolved
    let trace = Self.start(
      Self.tracer(Self.config(total: total, noReverseDNS: true)), on: network, clock: clock.now,
      resolve: { _, _ in
        entered.increment()
        gate.wait(limit: 60)
        return resolved
      })
    #expect(await eventually(within: Self.watchdog) { entered.value == 1 })
    clock.jump(by: min(total, 20) + 1)
    let result = try await Self.finish(trace)
    #expect(Self.thrownPhase(result) == (total > 20 ? nil : .resolution))
    #expect(network.socketsOpened == 0)
  }

  @Test("No probe starts once the deadline has passed; a burst already started is never cut")
  func probingNeverCut() async throws {
    // Passed at the handoff: nothing is opened or sent. A literal resolves without waiting; the
    // clock passes the deadline at read 2 (resolution's cutoff), before the handoff's read.
    let clock = ManualClock()
    clock.jump(by: 31, atRead: 2)
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let late = try await Self.finish(
      Self.start(
        Self.tracer(Self.config(total: 30)), on: network, clock: clock.now, host: "127.0.0.1"))
    #expect(Self.thrownPhase(late) == .resolution)
    #expect(network.socketsOpened == 0 && network.probes.value == 0)

    // Passed during the burst: every probe is sent, and the hops are a no-deadline trace's.
    let reference = try await Self.finish(
      Self.start(Self.tracer(Self.config(total: .infinity)), on: network, clock: clock.now)
    ).get()
    let sends = Locked(0)
    let during = try await Self.finish(
      Self.start(
        Self.tracer(Self.config(total: 30)), on: network, clock: clock.now,
        send: Self.send(network, onSend: 2, counting: sends) { clock.jump(by: 31) })
    ).get()
    #expect(sends.mutate { $0 } == 3)
    #expect(Self.hopSummary(during) == Self.hopSummary(reference))
    #expect(during.deadlineExceededPhase == .hopReverseDNS)
    #expect(reference.deadlineExceededPhase == nil)
  }

  @Test("A deadline that passes during socket setup sends no probe")
  func noBurstAfterSetupOutlastsDeadline() async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    // Making the probe socket non-blocking is the last setup step; the deadline passes there.
    let moved = Locked(false)
    let fileControl: TestSeams.FileControl = { fd, command, argument in
      if !moved.mutate({ was in
        defer { was = true }
        return was
      }) {
        clock.jump(by: 31)
      }
      return fcntl(fd, command, argument)
    }
    let sends = Locked(0)
    let result = try await TestSeams.$fileControl.withValue(fileControl) {
      try await Self.finish(
        Self.start(
          Self.tracer(Self.config(total: 30)), on: network, clock: clock.now,
          send: Self.send(network, onSend: .max, counting: sends) {}, host: "127.0.0.1"))
    }
    #expect(Self.thrownPhase(result) == .resolution)
    #expect(network.socketsOpened == 1 && sends.mutate { $0 } == 0)
  }

  // MARK: Enrichment after probing

  @Test(
    "A deadline in the hop reverse-DNS wave returns the hops, names the wave, and leaves its query running"
  )
  func hopWaveCut() async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let ptr = PTR(gated: ["127.0.0.1"])
    defer { ptr.gate.open() }
    let trace = Self.start(
      Self.tracer(Self.config(total: 30), ptr: ptr), on: network, clock: clock.now)
    #expect(await eventually(within: Self.watchdog) { ptr.count("127.0.0.1") == 1 })
    clock.jump(by: 31)
    let result = try await Self.finish(trace).get()
    #expect(result.deadlineExceededPhase == .hopReverseDNS)
    #expect(result.hops.count == 2 && result.hops.allSatisfy { $0.hostname == nil })
    #expect(await ptr.cache.inFlightCount == 1)
  }

  @Test(
    "A deadline in the public-IP question ends it, the library's or a caller's",
    arguments: [true, false])
  func publicIPCut(library: Bool) async throws {
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    if library {
      let clock = ManualClock()
      let entered = FaultCounter()
      let discover: TestSeams.DiscoverPublicIP = { _ in
        entered.increment()
        try await Task.sleep(nanoseconds: 3_600_000_000_000)
        throw STUNError.recvTimeout
      }
      let trace = TestSeams.$discoverPublicIP.withValue(discover) {
        Self.start(
          Self.tracer(Self.config(total: 30, noReverseDNS: true, publicIPResolver: .library)),
          on: network, clock: clock.now)
      }
      #expect(await eventually(within: Self.watchdog) { entered.value == 1 })
      clock.jump(by: 31)
      let result = try await Self.finish(trace).get()
      #expect(result.deadlineExceededPhase == .publicIP && result.publicIP == nil)
    } else {
      // A caller's resolver is raced on the continuous clock. Reads 1-6 (deadline, resolution
      // cutoff, handoff, burst start, the question's check and cutoff) see 30 s left; read 7, the
      // time left the request's deadline is built from, sees 3 s, so only that much real time
      // passes before the race ends, and none of it is probing.
      let clock = ManualClock()
      clock.jump(by: 27, atRead: 7)
      let gate = StallGate()
      defer { gate.open() }
      let resolver = ScriptedPublicIPResolver(
        .ignoringCancellation(gate, PublicIPResolverTests.observation("9.9.9.9")))
      let result = try await Self.finish(
        Self.start(
          Self.tracer(
            Self.config(total: 30, noReverseDNS: true, publicIPResolver: .custom(resolver))),
          on: network, clock: clock.now, host: "127.0.0.1")
      ).get()
      #expect(resolver.asked.value == 1)
      #expect(result.deadlineExceededPhase == .publicIP && result.publicIP == nil)
    }
  }

  @Test("A caller's public-IP resolver is not invoked once the deadline has passed")
  func customPublicIPNotInvokedLate() async throws {
    let resolver = ScriptedPublicIPResolver(.answer(PublicIPResolverTests.observation("9.9.9.9")))
    let armed = FaultCounter()
    let request = PublicIPRequest(
      family: .v4, interface: nil, sourceIP: nil, deadline: .now - .seconds(1))
    let arm: TestSeams.ArmPublicIPDeadline = { _, _ in
      armed.increment()
      return {}
    }
    let answer = try await TestSeams.$armPublicIPDeadline.withValue(arm) {
      try await askWithinDeadline(resolver, request)
    }
    #expect(answer == nil)
    #expect(armed.value == 0 && resolver.asked.value == 0)
  }

  @Test("After a cut, later phases start nothing, and keep what is known without asking")
  func afterCut() async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let publicAddress = uniqueASNTestAddress()
    let ptr = PTR(gated: ["127.0.0.1"], names: [publicAddress: "edge.example"])
    defer { ptr.gate.open() }
    // Known before the trace: the public address (a seed), its name, and its ASN.
    #expect(await ptr.cache.lookup(publicAddress) == "edge.example")
    let asn = CachingASNResolver(
      base: ScriptedASN([publicAddress: ASNInfo(asn: 64500, name: "Edge")]))
    _ = try await asn.resolve(ipv4Addrs: [publicAddress], timeout: 1.5)
    let tracer = Self.tracer(Self.config(total: 30), ptr: ptr, seed: publicAddress)
    let trace = Self.start(tracer, on: network, clock: clock.now, asn: asn)
    #expect(await eventually(within: Self.watchdog) { ptr.count("127.0.0.1") == 1 })
    clock.jump(by: 31)
    let result = try await Self.finish(trace).get()
    #expect(result.deadlineExceededPhase == .hopReverseDNS)
    #expect(result.publicIP == publicAddress && result.publicHostname == "edge.example")
    #expect(result.clientASN == 64500)
    // The endpoint wave answered from the cache: the hop query is the only one in flight.
    #expect(await ptr.cache.inFlightCount == 1)
    #expect(ptr.count(publicAddress) == 1)
  }

  @Test("A public-IP question the deadline kept from being asked names the question")
  func publicIPSkippedAfterProbing() async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let resolver = ScriptedPublicIPResolver(.answer(PublicIPResolverTests.observation("9.9.9.9")))
    // The deadline passes as the burst starts; probing runs on, then nothing is known and the
    // question would have been asked.
    let result = try await Self.finish(
      Self.start(
        Self.tracer(
          Self.config(total: 30, noReverseDNS: true, publicIPResolver: .custom(resolver))),
        on: network, clock: clock.now, send: Self.send(network) { clock.jump(by: 31) },
        host: "127.0.0.1")
    ).get()
    #expect(result.deadlineExceededPhase == .publicIP && result.publicIP == nil)
    #expect(resolver.asked.value == 0)
  }

  enum InTimeQuestion: String, CaseIterable, Sendable { case answeredNothing, disabled }

  @Test(
    "A question answered with nothing in time, or not asked by a disabled strategy, is not a cut",
    arguments: InTimeQuestion.allCases)
  func inTimePublicIPMissIsNotACut(_ question: InTimeQuestion) async throws {
    let clock = ManualClock()
    // Reads 1-7 (deadline, resolution cutoff, handoff, burst start, the question's check, cutoff
    // and time left) see time left; the clock passes the deadline at read 8, after the question.
    clock.jump(by: 31, atRead: 8)
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let resolver = ScriptedPublicIPResolver(.answer(nil))
    let strategy: PublicIPResolverStrategy =
      question == .disabled ? .disabled : .custom(resolver)
    let result = try await Self.finish(
      Self.start(
        Self.tracer(Self.config(total: 30, noReverseDNS: true, publicIPResolver: strategy)),
        on: network, clock: clock.now, host: "127.0.0.1")
    ).get()
    #expect(result.deadlineExceededPhase == nil && result.publicIP == nil)
    #expect(resolver.asked.value == (question == .disabled ? 0 : 1))
  }

  @Test("Work whose task starts after the deadline is never invoked")
  func expiryCheckedInTheTask() async throws {
    let clock = ManualClock()
    // The first read (the check before the task) sees time left; the second, in the task, does not.
    clock.jump(by: 31, atRead: 2)
    let deadline = TraceDeadline(
      instant: 1_030, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let invoked = FaultCounter()
    let neverWake: ArmDeadlineWake = { _ in {} }
    let outcome = try await raceDeadline(until: deadline, arm: neverWake) {
      invoked.increment()
      return 7
    }
    var expired = false
    if case .expired = outcome { expired = true }
    #expect(expired && invoked.value == 0)
  }

  // MARK: Classification

  @Test("A built-in ASN resolver cut by the deadline keeps the answers it already had")
  func builtInASNPartials() async throws {
    let clock = ManualClock()
    let (known, held) = (uniqueASNTestAddress(), uniqueASNTestAddress())
    let gate = StallGate()
    defer { gate.open() }
    let base = ScriptedASN([known: ASNInfo(asn: 64501, name: "Known")])
    let heldBase = ScriptedASN([held: ASNInfo(asn: 64502, name: "Held")], gate: gate)
    let asn = CachingASNResolver(base: RoutingASN(base: base, held: heldBase, heldAddress: held))
    _ = try await asn.resolve(ipv4Addrs: [known], timeout: 1.5)
    let deadline = TraceDeadline(
      instant: clock.now() + 1, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let answers = Task {
      try await TestSeams.$monotonicClock.withValue(clock.now) {
        try await SwiftFTR.asnAnswers([known, held], resolver: asn, deadline: deadline)
      }
    }
    #expect(await eventually(within: Self.watchdog) { heldBase.calls.value == 1 })
    clock.jump(by: 2)
    let (result, _) = try await measure(within: Self.watchdog) { try await answers.value }
    #expect(result.answers?[known]?.asn == 64501 && result.answers?[held] == nil)
    #expect(result.cut)
  }

  @Test(
    "A Team Cymru query the deadline cut off is reported as a cut; a number already learned is kept",
    arguments: [true, false])
  func cymruQueryCutIsACut(originAnswers: Bool) async throws {
    let fixture = try CymruTXTFixture(answersOrigin: originAnswers, name: .silent)
    defer { fixture.stop() }
    let clock = ManualClock()
    let deadline = clock.now() + 1
    let address = fixture.address
    let expired = OSAllocatedUnfairLock(initialState: false)
    // Each query's own timeout (60 s, on Dispatch's clock) is far past the deadline, so only the
    // deadline can end the silent one.
    let lookup = Task {
      try await fixture.bind(MovableClock()) {
        try await TestSeams.$monotonicClock.withValue(clock.now) {
          try await ASNDeadlineReport.$expired.withValue(expired) {
            try await CymruDNSResolver(servers: ["127.0.0.1"]).resolve(
              [address], timeout: 60, deadline: deadline, publish: { _ in })
          }
        }
      }
    }
    // The silent query (the name's, once the origin is answered; else the origin's) has reached
    // the server.
    #expect(
      await eventually(within: Self.watchdog) {
        (originAnswers ? fixture.nameQueries.value : fixture.originQueries.value) > 0
      })
    clock.jump(by: 2)
    let (answers, _) = try await measure(within: Self.watchdog) { try await lookup.value }
    if originAnswers {
      #expect(answers[address]?.asn == CymruTXTFixture.asn && answers[address]?.name == "")
    } else {
      #expect(answers[address] == nil)
    }
    #expect(expired.withLock { $0 })
  }

  @Test("A database lookup that completes with a miss is not a cut, whatever the clock says after")
  func completedASNMissIsNotACut() async throws {
    let local = LocalASNResolver(source: .embedded)
    await local.preload()
    // A globally routable address the embedded database does not cover.
    var missing: String?
    for candidate in ["2a0f:ffff:ffff::1", "2c0f:ffff:ffff::1", "240f:ffff:ffff::1", "7.7.7.7"]
    where try await local.resolve(ipv4Addrs: [candidate], timeout: 1.5)[candidate] == nil {
      missing = candidate
      break
    }
    let address = try #require(missing, "every candidate address is in the database")
    let clock = ManualClock()
    // Read 1 takes the deadline and read 2 the cutoff; a third read, after the lookup completed,
    // would find the deadline passed. Inside the 1.5 s budget, so the overall deadline binds.
    clock.jump(by: 2, atRead: 3)
    let deadline = TraceDeadline(
      instant: clock.now() + 1, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let result = try await TestSeams.$monotonicClock.withValue(clock.now) {
      try await SwiftFTR.asnAnswers([address], resolver: local, deadline: deadline)
    }
    #expect(result.answers?[address] == nil)
    #expect(!result.cut)
  }

  @Test("A fallback flight that ends at its own budget, before the caller's deadline, is not a cut")
  func sharedWorkBudgetIsNotACut() async throws {
    // The origin query is silent, so the fallback flight's query ends only at its own budget.
    let fixture = try CymruTXTFixture(answersOrigin: false, name: .silent)
    defer { fixture.stop() }
    let clock = ManualClock()
    // Binds (inside the 1.5 s classification budget), and lies past the flight's own 0.2 s.
    let deadline = TraceDeadline(
      instant: clock.now() + 1, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let hybrid = HybridASNResolver(
      local: EnrichmentLifetimeTests.failingLocalResolver(),
      dns: CachingASNResolver(base: CymruDNSResolver(servers: ["127.0.0.1"])),
      fallbackTimeout: 0.2)
    let address = fixture.address
    let lookup = Task {
      try await fixture.bind(MovableClock()) {
        try await TestSeams.$monotonicClock.withValue(clock.now) {
          try await SwiftFTR.asnAnswers([address], resolver: hybrid, deadline: deadline)
        }
      }
    }
    #expect(await eventually(within: Self.watchdog) { fixture.originQueries.value > 0 })
    // Past the flight's budget, not the caller's deadline: the flight ends, and so the wait.
    clock.jump(by: 0.5)
    let (result, _) = try await measure(within: Self.watchdog) { try await lookup.value }
    #expect(result.answers?[address] == nil)
    #expect(!result.cut)
  }

  // MARK: The event that ended a wait

  @Test("A shared-work wait the deadline won is a cut, even if the work ends before it is read")
  func sharedWaitWinnerIsKept() async throws {
    let gate = StallGate()
    defer { gate.open() }
    let work = SharedASNWork<Void> { _ in await gate.waitAsync(limit: 60) }
    let clock = ManualClock()
    let deadline = clock.now() + 1
    let expired = OSAllocatedUnfairLock(initialState: false)
    let once = Locked(false)
    // Once the wait is decided, and before it reads the work: the work ends.
    let afterDecided: @Sendable () async -> Void = {
      guard
        !once.mutate({ ran in
          defer { ran = true }
          return ran
        })
      else { return }
      gate.open()
      _ = await work.wait(until: nil)
    }
    let waiter = Task {
      await TestSeams.$monotonicClock.withValue(clock.now) {
        await TestSeams.$afterASNWaitDecided.withValue(afterDecided) {
          await ASNDeadlineReport.$expired.withValue(expired) {
            await work.wait(until: deadline)
          }
        }
      }
    }
    #expect(await eventually(within: Self.watchdog) { work.waiterCount == 1 })
    clock.jump(by: 2)
    let (snapshot, _) = try await measure(within: Self.watchdog) { await waiter.value }
    #expect(snapshot.outcome != nil, "the work had not ended before the read")
    #expect(expired.withLock { $0 })
  }

  @Test("A lookup that returned in time is its outcome, however late its caller resumes")
  func inTimeLookupSurvivesLateResume() async throws {
    let clock = ManualClock()
    let discovery = DiscoveryClock(now: clock.now, slice: 0.01)
    let executor = BlockingIOExecutor(maximumConcurrentOperations: 1, name: "test.late-resume")
    struct NoSuchHost: Error {}
    // The wait is decided (the lookup won, in time); the clock passes before its caller resumes.
    let late: @Sendable () async -> Void = { clock.jump(by: 31) }
    let outcome = await TestSeams.$afterLookupDecided.withValue(late) {
      await resultOf {
        try await awaitBlockingLookup(until: clock.now() + 30, clock: discovery, on: executor) {
          () throws -> Int in throw NoSuchHost()
        }
      }
    }
    #expect(throws: NoSuchHost.self) { try outcome.get() }
  }

  /// One exchange on `clock` with `send` in place of the system call and no cutoff wake-up, so
  /// only the path under test can end it; the number of cutoff reports, and the outcome.
  static func exchange(
    clock: ManualClock, timeout: TimeInterval, cutoff: TimeInterval,
    send: @escaping TestSeams.SendDatagram
  ) async throws -> (reports: Int, outcome: Result<UDPExchangeReply, Error>) {
    let reported = FaultCounter()
    let outcome = try await measure(within: Self.watchdog) {
      await TestSeams.$monotonicClock.withValue(clock.now) {
        await TestSeams.$skipCutoffWake.withValue(true) {
          await TestSeams.$sendDatagram.withValue(send) {
            await resultOf {
              try await UDPExchange.perform(
                family: AF_INET, request: [1, 2, 3], timeout: timeout, cutoff: cutoff,
                receiveCapacity: 64, cutoffEnded: { reported.increment() }, configure: { _ in })
            }
          }
        }
      }
    }.0
    return (reported.value, outcome)
  }

  @Test("A send retry the cutoff prevents reports the cutoff, keeping the send's error")
  func cutoffStopsSendRetry() async throws {
    let clock = ManualClock()
    // The interface queue is full (ENOBUFS), and the cutoff passes before the retry.
    let (reports, outcome) = try await Self.exchange(
      clock: clock, timeout: 60, cutoff: clock.now() + 30
    ) { _, _ in
      clock.jump(by: 31)
      errno = ENOBUFS
      return -1
    }
    #expect(reports == 1)
    #expect(throws: UDPExchangeFailure.sendFailed(errno: ENOBUFS)) { try outcome.get() }
  }

  @Test(
    "An exchange whose own timeout was the earlier bound never reports the cutoff, however late")
  func ownTimeoutBoundIsNotACutoff() async throws {
    let clock = ManualClock()
    // Own timeout 2 s, cutoff 2.1 s: the timeout bounds the exchange. The request leaves, and the
    // clock reads 2.2 s by the time the timeout's handler runs.
    let (reports, outcome) = try await Self.exchange(
      clock: clock, timeout: 2, cutoff: clock.now() + 2.1
    ) { _, bytes in
      clock.jump(by: 2.2)
      return bytes.count
    }
    #expect(reports == 0)
    #expect(throws: UDPExchangeFailure.timedOut) { try outcome.get() }
  }

  @Test("A STUN sweep that failed in time is not a timeout, however late it is decided")
  func inTimeSTUNFailureIsNotATimeout() async throws {
    let refusing = try RefusingUDPPort()
    let clock = ManualClock()
    let deadline = clock.now() + 30
    // The attempt has failed in time (the port refused); only then does the clock pass.
    let failed: @Sendable (Int) -> Void = { _ in clock.jump(by: 31) }
    let outcome = try await measure(within: Self.watchdog) {
      await TestSeams.$monotonicClock.withValue(clock.now) {
        await TestSeams.$stunServers.withValue({ _ in [("127.0.0.1", refusing.port)] }) {
          await TestSeams.$observeSTUNOutcome.withValue(failed) {
            await resultOf {
              try await publicIPDiscovery(
                family: .v4, stunTimeout: 60, interface: nil, sourceIP: nil,
                enableLogging: false, until: deadline, requirePublic: false)
            }
          }
        }
      }
    }.0
    #expect(throws: STUNError.self) { try outcome.get() }
  }

  @Test(
    "A STUN sweep the deadline ended for one server is a timeout, though another failed in time")
  func sweepCutForOneServerIsATimeout() async throws {
    let silent = try LoopbackUDPResponder(accepts: DatagramFilter { _ in true }) { _ in nil }
    defer { silent.stop() }
    let refusing = try RefusingUDPPort()
    let clock = ManualClock()
    let deadline = clock.now() + 30
    // The refusing server (listed last) fails in time; then the clock passes the deadline, which
    // ends the silent server's exchange while it is still unanswered.
    let failed: @Sendable (Int) -> Void = { index in if index == 1 { clock.jump(by: 31) } }
    let servers: TestSeams.STUNServers = { _ in
      [("127.0.0.1", silent.port), ("127.0.0.1", refusing.port)]
    }
    let outcome = try await measure(within: Self.watchdog) {
      await TestSeams.$monotonicClock.withValue(clock.now) {
        await TestSeams.$stunServers.withValue(servers) {
          await TestSeams.$observeSTUNOutcome.withValue(failed) {
            await resultOf {
              try await publicIPDiscovery(
                family: .v4, stunTimeout: 60, interface: nil, sourceIP: nil,
                enableLogging: false, until: deadline, requirePublic: false)
            }
          }
        }
      }
    }.0
    #expect(throws: PublicIPDiscoveryTimeout.self) { try outcome.get() }
  }

  @Test("A reverse-DNS wave whose lookups all finished in time is not cut by a late commit")
  func inTimeMissesAreNotACut() async throws {
    let (a, b) = ("192.0.2.20", "192.0.2.21")
    let cache = RDNSCache(lookupDeadline: 60) { _, _ in .noSuchRecord }
    let clock = ManualClock()
    let deadline = TraceDeadline(
      instant: clock.now() + 30, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let recorded = FaultCounter()
    // Both misses are recorded in time; the clock passes before the batch commits its end.
    let observe: @Sendable (String) -> Void = { _ in
      recorded.increment()
      if recorded.value == 2 { clock.jump(by: 31) }
    }
    let result = try await measure(within: Self.watchdog) {
      await TestSeams.$observeBatchAnswer.withValue(observe) {
        await cache.batchLookup([a, b], until: deadline)
      }
    }.0
    #expect(recorded.value == 2)
    #expect(result.names.isEmpty && !result.cut)
  }

  enum BuiltIn: String, CaseIterable, Sendable { case cachingFlight, databaseLoad, teamCymru }

  @Test(
    "Past the deadline a built-in resolver starts nothing, and that is a cut",
    arguments: BuiltIn.allCases)
  func builtInNotStartedIsACut(_ builtIn: BuiltIn) async throws {
    let clock = ManualClock()
    let discovery = DiscoveryClock(now: clock.now, slice: 0.01)
    let deadline = TraceDeadline(instant: clock.now() - 1, clock: discovery)
    let address = uniqueASNTestAddress()
    let base = ScriptedASN([address: ASNInfo(asn: 64505, name: "Never")])
    let store = LocalASNDatabaseStore()
    let resolver: ASNResolver =
      switch builtIn {
      case .cachingFlight: CachingASNResolver(base: base)
      case .databaseLoad: LocalASNResolver(source: .embedded, store: store)
      case .teamCymru: CymruDNSResolver(servers: ["127.0.0.1"])
      }
    let result = try await TestSeams.$monotonicClock.withValue(clock.now) {
      try await SwiftFTR.asnAnswers([address], resolver: resolver, deadline: deadline)
    }
    #expect(result.answers?[address] == nil && result.cut)
    let loads = await store.loadCount
    #expect(base.calls.value == 0 && loads == 0)
  }

  @Test(
    "Past the deadline, an address held off anyway is not a reverse-DNS cut; one that would be asked is"
  )
  func heldOffAddressIsNotACut() async throws {
    let (held, fresh) = ("192.0.2.10", "192.0.2.11")
    let cache = RDNSCache(lookupDeadline: 60) { _, _ in .timedOut }
    // Asked once and unanswered: held off for ten minutes.
    #expect(await cache.lookup(held) == nil)
    #expect(await cache.holdoffCount == 1)
    let clock = ManualClock()
    let passed = TraceDeadline(
      instant: clock.now() - 1, clock: DiscoveryClock(now: clock.now, slice: 0.01))
    let heldResult = await cache.batchLookup([held], until: passed)
    #expect(heldResult.names.isEmpty && !heldResult.cut)
    let freshResult = await cache.batchLookup([fresh], until: passed)
    #expect(freshResult.names.isEmpty && freshResult.cut)
    // Time left at admission (read 1), none by the time the wait starts (read 2): the held-off
    // address, which would not have been asked anyway, is still not a cut.
    let late = ManualClock()
    late.jump(by: 31, atRead: 2)
    let passing = TraceDeadline(instant: 1_030, clock: DiscoveryClock(now: late.now, slice: 0.01))
    let lateResult = await cache.batchLookup([held], until: passing)
    #expect(lateResult.names.isEmpty && !lateResult.cut)
  }

  enum CallerASN: String, CaseIterable, Sendable {
    case neverAnswers, answersAfterTheDefault, answersAfterItsTimeout,
      answersAfterTheDefaultUnbounded
  }

  @Test(
    "A caller's ASN resolver is held to the overall deadline only", arguments: CallerASN.allCases)
  func callerASNResolver(_ behavior: CallerASN) async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let publicAddress = uniqueASNTestAddress()
    let gate = StallGate()
    defer { gate.open() }
    let answers = [publicAddress: ASNInfo(asn: 64503, name: "Caller")]
    let resolver: ScriptedASN
    switch behavior {
    case .neverAnswers: resolver = ScriptedASN(answers, gate: gate)
    case .answersAfterTheDefault, .answersAfterTheDefaultUnbounded:
      resolver = ScriptedASN(answers, jump: (clock, 41))
    case .answersAfterItsTimeout: resolver = ScriptedASN(answers, jump: (clock, 2))
    }
    let total: TimeInterval? = behavior == .answersAfterTheDefaultUnbounded ? .infinity : nil
    let trace = Self.start(
      Self.tracer(Self.config(total: total, noReverseDNS: true), seed: publicAddress),
      on: network, clock: clock.now, asn: resolver)
    if behavior == .neverAnswers {
      #expect(await eventually(within: Self.watchdog) { resolver.calls.value == 1 })
      clock.jump(by: 41)
    }
    let result = try await Self.finish(trace).get()
    switch behavior {
    case .neverAnswers, .answersAfterTheDefault:
      #expect(result.clientASN == nil && result.deadlineExceededPhase == .classification)
    case .answersAfterItsTimeout, .answersAfterTheDefaultUnbounded:
      #expect(result.clientASN == 64503 && result.deadlineExceededPhase == nil)
    }
  }

  @Test("Two callers with different deadlines share one ASN flight; the earlier leaves it running")
  func sharedASNFlight() async throws {
    let clock = ManualClock()
    let address = uniqueASNTestAddress()
    let gate = StallGate()
    defer { gate.open() }
    let base = ScriptedASN([address: ASNInfo(asn: 64504, name: "Shared")], gate: gate)
    let asn = CachingASNResolver(base: base)
    let discovery = DiscoveryClock(now: clock.now, slice: 0.01)
    // Both deadlines fall inside the 1.5 s classification budget, so each binds.
    let early = TraceDeadline(instant: clock.now() + 1.0, clock: discovery)
    let later = TraceDeadline(instant: clock.now() + 1.4, clock: discovery)
    let ask: @Sendable (TraceDeadline) -> Task<([String: ASNInfo]?, Bool), Error> = { deadline in
      Task {
        try await TestSeams.$monotonicClock.withValue(clock.now) {
          let r = try await SwiftFTR.asnAnswers([address], resolver: asn, deadline: deadline)
          return (r.answers, r.cut)
        }
      }
    }
    let first = ask(early)
    #expect(await eventually(within: Self.watchdog) { base.calls.value == 1 })
    let second = ask(later)
    clock.jump(by: 1.2)
    let (firstResult, _) = try await measure(within: Self.watchdog) { try await first.value }
    #expect(firstResult.0?[address] == nil && firstResult.1)
    gate.open()
    let (secondResult, _) = try await measure(within: Self.watchdog) { try await second.value }
    #expect(secondResult.0?[address]?.asn == 64504 && !secondResult.1)
    #expect(base.calls.value == 1)
  }

  // MARK: Precedence

  enum Canceller: String, CaseIterable, Sendable {
    case tracerOnReturn, callerOnReturn, tracerOnThrow
  }

  @Test(
    "A cancellation recorded after the deadline passed, before the decision, is reported",
    arguments: Canceller.allCases)
  func cancellationOutranksDeadline(_ canceller: Canceller) async throws {
    let clock = ManualClock()
    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    let ptr = PTR(gated: ["127.0.0.1"])
    defer { ptr.gate.open() }
    let resolveGate = StallGate()
    defer { resolveGate.open() }
    let release = StallGate()
    defer { release.open() }
    let committing = FaultCounter()
    let resolving = FaultCounter()
    let resolved = network.resolved
    let onThrow = canceller == .tracerOnThrow
    let tracer = Self.tracer(Self.config(total: 30, resolutionTimeout: 60), ptr: ptr)
    let commit: @Sendable () async -> Void = {
      committing.increment()
      await release.waitAsync(limit: 60)
    }
    let trace = TestSeams.$beforeClassifiedCommit.withValue(commit) {
      Self.start(
        tracer, on: network, clock: clock.now,
        resolve: { _, _ in
          resolving.increment()
          if onThrow { resolveGate.wait(limit: 60) }
          return resolved
        })
    }
    if onThrow {
      #expect(await eventually(within: Self.watchdog) { resolving.value == 1 })
    } else {
      #expect(await eventually(within: Self.watchdog) { ptr.count("127.0.0.1") == 1 })
    }
    clock.jump(by: 31)
    #expect(await eventually(within: Self.watchdog) { committing.value == 1 })
    if canceller == .callerOnReturn { trace.cancel() } else { await tracer.cancelActiveTraces() }
    release.open()
    let result = try await Self.finish(trace)
    if canceller == .callerOnReturn {
      #expect(throws: CancellationError.self) { try result.get() }
    } else {
      #expect(throws: TracerouteError.self) { try result.get() }
      let cancelled: Bool
      if case .failure(TracerouteError.cancelled) = result {
        cancelled = true
      } else {
        cancelled = false
      }
      #expect(cancelled)
    }
  }

  // MARK: Configuration and API

  @Test(
    "The default total is the configured sum; invalid totals are refused before anything is sent")
  func optionAndDefault() async throws {
    #expect(SwiftFTRConfig().defaultOverallTimeout == 39.75)
    #expect(SwiftFTRConfig(noReverseDNS: true).defaultOverallTimeout == 29.75)
    #expect(SwiftFTRConfig(publicIPResolver: .disabled).defaultOverallTimeout == 33.75)
    #expect(
      SwiftFTRConfig(resolutionTimeout: 3e9).defaultOverallTimeout
        == ConfigurationLimits.maximumTimeout)
    #expect(SwiftFTRConfig(overallTimeout: 12).effectiveOverallTimeout == 12)
    #expect(SwiftFTRConfig().overallTimeout == nil)
    #expect(TraceDeadline.after(.infinity) == nil)

    // The initializer published before this option, used as a function value with its type stated.
    let previous:
      (
        Int, Int, Int, String?, Bool, Bool, TimeInterval?, Int?, TimeInterval?, TimeInterval?,
        String?, String?, ASNResolverStrategy, PreferredFamily, PublicIPResolverStrategy,
        TimeInterval
      ) -> SwiftFTRConfig = SwiftFTRConfig.init
    let viaPrevious = previous(
      40, 1000, 56, nil, false, false, nil, nil, nil, nil, nil, nil, .dns, .auto, .library, 20)
    #expect(viaPrevious.overallTimeout == nil)

    let network = try FakeICMPNetwork(script: pathScript(destinationTTL: 2))
    defer { network.stop() }
    for total in [0, -0.0, -1, -.infinity, .nan, 3e9] {
      let result = try await Self.finish(
        Self.start(Self.tracer(Self.config(total: total)), on: network, clock: ManualClock().now))
      var invalid = false
      if case .failure(TracerouteError.invalidConfiguration) = result { invalid = true }
      #expect(invalid, "overallTimeout \(total)")
    }
    #expect(network.socketsOpened == 0 && network.probes.value == 0)
    let unbounded = try await Self.finish(
      Self.start(Self.tracer(Self.config(total: .infinity)), on: network, clock: ManualClock().now))
    #expect(try unbounded.get().deadlineExceededPhase == nil)
  }

  @Test("The deadline case and phase are part of the API, and the phase codes as an open string")
  func apiAndCoding() throws {
    func name(_ error: TracerouteError) -> String {
      switch error {
      case .resolutionFailed: "resolutionFailed"
      case .socketCreateFailed: "socketCreateFailed"
      case .setsockoptFailed: "setsockoptFailed"
      case .interfaceBindFailed: "interfaceBindFailed"
      case .sourceIPBindFailed: "sourceIPBindFailed"
      case .sendFailed: "sendFailed"
      case .invalidConfiguration: "invalidConfiguration"
      case .platformNotSupported: "platformNotSupported"
      case .cancelled: "cancelled"
      case .deadlineExceeded: "deadlineExceeded"
      }
    }
    #expect(name(.deadlineExceeded(phase: .publicIP)) == "deadlineExceeded")

    let hop = ClassifiedHop(
      ttl: 1, ip: "127.0.0.1", rtt: 0.001, asn: nil, asName: nil, category: .local)
    let cut = ClassifiedTrace(
      destinationHost: "fake.test", destinationIP: "127.0.0.1", publicIPSource: nil, hops: [hop],
      deadlineExceededPhase: .publicIP)
    let data = try JSONEncoder().encode(cut)
    let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
    #expect(object?["deadlineExceededPhase"] as? String == "publicIP")
    #expect(
      try JSONDecoder().decode(ClassifiedTrace.self, from: data).deadlineExceededPhase == .publicIP)

    // A reader from before the field ignores it.
    struct OlderReader: Decodable {
      let destinationHost: String
      let destinationIP: String
      let hops: [ClassifiedHop]
    }
    let older = try JSONDecoder().decode(OlderReader.self, from: data)
    #expect(older.destinationHost == "fake.test" && older.hops.count == 1)

    // JSON without the field, as an older writer makes it, reads as no cut.
    var withoutField = object ?? [:]
    withoutField.removeValue(forKey: "deadlineExceededPhase")
    let old = try JSONSerialization.data(withJSONObject: withoutField)
    #expect(try JSONDecoder().decode(ClassifiedTrace.self, from: old).deadlineExceededPhase == nil)

    // A phase this build does not know is kept, not a failure.
    var future = object ?? [:]
    future["deadlineExceededPhase"] = "future"
    let newer = try JSONSerialization.data(withJSONObject: future)
    let decoded = try JSONDecoder().decode(ClassifiedTrace.self, from: newer)
    #expect(decoded.deadlineExceededPhase == TracePhase(rawValue: "future"))
  }
}

/// Answers `heldAddress` through `held` and everything else through `base`, as two separate
/// lookups, so one can finish while the other is held.
struct RoutingASN: ASNResolver {
  let base: ASNResolver
  let held: ASNResolver
  let heldAddress: String

  func resolve(ipv4Addrs: [String], timeout: TimeInterval) async throws -> [String: ASNInfo] {
    var out = try await base.resolve(
      ipv4Addrs: ipv4Addrs.filter { $0 != heldAddress }, timeout: timeout)
    if ipv4Addrs.contains(heldAddress) {
      out.merge(try await held.resolve(ipv4Addrs: [heldAddress], timeout: timeout)) { a, _ in a }
    }
    return out
  }
}
