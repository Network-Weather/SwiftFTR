Changelog
=========

All notable changes to this project are documented here. This project follows Semantic Versioning.

Unreleased
----------

### Breaking changes

- **`DNSError` adds `connectionRefused` and `unreachable`**, a source break 0.19 takes
  (decision 10 in docs/BLOCKING-IO.md). An exhaustive `switch` over `DNSError` must handle both;
  `MigratingTo019.md` has the edit. `swift package diagnose-api-breaking-changes v0.18.1` reports
  these and the public-IP breaks below, and `api-breakage-allowlist.txt` lists each for the CI
  gate.
- **`TraceClassifier.classify` no longer discovers the public address** (decision 12). Its
  `interface`, `sourceIP`, `enableLogging` and `publicIPDiscoveryTimeout` parameters, which existed
  only for discovery, are gone, and `publicIP` is required: pass the address, or `nil` to classify
  without one. A call that left `publicIP` out no longer compiles.
- **`SwiftFTR.publicIP` is replaced by `publicIP(for:)`**, which takes an `IPAddressFamily` and
  returns a `PublicIPObservation` (address, family, source). The cache holds one address per
  family, so a single property could no longer say which one it meant.
- **`PublicIPError` has new cases** (#153). `allMethodsFailed(stunError:dnsError:)` described a
  STUN tier and a DNS tier, and the DNS tier is gone. `discoverPublicIPWithHostname()` now throws
  `.discoveryDisabled` when the strategy is `.disabled` and `.noAddress(reason:)` when the
  strategy finds no public IPv4 address in time. An exhaustive `switch` over `PublicIPError`, or
  code that builds `allMethodsFailed`, no longer compiles.
- **`STUNPublicIP` is no longer public.** No public API returned or took it, in 0.18 either.
- **`TracerouteError` adds `deadlineExceeded(phase:)`** (decision 6). A classified trace throws it
  when its overall deadline passes before its probes start. An exhaustive `switch` over
  `TracerouteError` must handle it; `MigratingTo019.md` has the edit, and
  `api-breakage-allowlist.txt` lists it.

### New public API

- **`SwiftFTRConfig.overallTimeout`** (`TimeInterval?`, default `nil`; decision 4): the most a
  `traceClassified` call spends. `nil` uses `SwiftFTRConfig.defaultOverallTimeout`, a
  conservative sum of the configuration's phase budgets plus one second (39.75 s with every
  default, 29.75 s with `noReverseDNS`, 33.75 s with public-IP discovery disabled); `.infinity`
  sets no overall limit; zero, a negative value, NaN or more than Int32.max seconds throws
  `invalidConfiguration` before anything is sent. It comes as a further initializer, so existing
  calls and stated function types keep their meaning. **`ClassifiedTrace.deadlineExceededPhase`**
  (`TracePhase?`) names the phase the deadline cut short; **`TracePhase`** is an open, string-coded
  type (`resolution`, `hopReverseDNS`, `publicIP`, `endpointReverseDNS`, `classification`), so a
  phase a later version adds decodes rather than failing the trace. JSON without the field decodes
  as `nil`, and a complete trace does not encode it.
- **`SwiftFTRConfig.resolutionTimeout`** (default `SwiftFTRConfig.defaultResolutionTimeout`,
  20 s; decision 7): how long `trace`, `traceClassified`, `traceStream`, `ping` and
  `discoverPaths` wait for their destination to resolve. It must be finite and in (0, Int32.max]
  seconds, as `PingConfig.timeout` must; any other value throws `invalidConfiguration` before
  anything resolves, from `ping` too. The option comes as a further initializer, so existing
  calls and stated function types keep their meaning.
- **`PublicIPResolver`**, and `SwiftFTRConfig.publicIPResolver` with a
  `PublicIPResolverStrategy`: `.library` (the default: STUN only, see Behavior changes),
  `.disabled` (send nothing) or `.custom(_:)` (the caller's resolver). A resolver answers a `PublicIPRequest` (one
  `IPAddressFamily`, the tracer's interface and source address, and a `ContinuousClock` deadline)
  with a `PublicIPObservation` or `nil`. The tracer holds a caller's resolver to the deadline: one
  that never returns or ignores cancellation is abandoned there and its task cancelled, and an
  answer handled once the clock has reached the deadline is a miss, never used or cached, whatever
  else happened first. A tracer whose `sourceIP` cannot be bound for the family asked asks
  nothing. The option comes as a further `SwiftFTRConfig` initializer, so existing calls resolve
  as before.
- **`ClassifiedTrace.publicIPSource`** (`PublicIPObservationSource?`) says where `publicIP` came
  from: `.configured`, `.validatedCallerCache` or `.gatewayReported` (a seed), `.stun` (the
  library's resolver), or whatever a caller's resolver names. It is encoded
  beside `publicIP`; JSON without it decodes as `nil`. A further `ClassifiedTrace` initializer
  takes it. **`NetworkTopology.publicIPSource`** does the same for a multipath run, with a further
  `NetworkTopology` initializer.

### Behavior changes

- **A classified trace has an overall deadline** (decisions 4 and 5). Probing is never cut: if
  the deadline has passed when the probes would start, the call throws
  `TracerouteError.deadlineExceeded(phase: .resolution)`; once they start, they run their whole
  window. After that, each enrichment wait (reverse DNS, the public-IP question, the ASN lookup)
  ends at the deadline, keeps what it already had, and the trace is returned with
  `deadlineExceededPhase` set; nothing new is asked once the deadline has passed, but a configured,
  seeded or cached address, cached hostnames and ASN data already held are still used. With the
  default total a phase that keeps to its own budget never meets the deadline; the one change a
  healthy caller can see is that **a caller's own `ASNResolver` passed to `traceClassified` that
  has not answered by the deadline is abandoned**, and the trace returns without its data (0.18
  waited for it however long it took). It is still given 1.5 s as its `timeout` and is not cut
  there. A cancellation, the caller's or the tracer's, now outranks any other outcome of a
  classified trace, a failure or the deadline included.
- **The library's public-IP resolver in a trace ends at the trace's own instant**, passed down
  unchanged, instead of a duration converted back to a deadline after a suspension. A caller's
  resolver is not invoked at all once its request's deadline has passed.
- **`discoverPaths` resolves its target once, before its public-IP question,** and every flow
  probes that one address, keeping the caller's name as its destination. A round-robin name could
  give flows different addresses before. A name that does not resolve now fails the run before
  any public-IP question (no STUN traffic, no caller resolver asked), and
  `NetworkTopology.discoveryDuration` includes the lookup.
- **Forward resolution no longer runs on the tracer actor or a cooperative thread.** `trace`,
  `traceClassified`, `traceStream`, `ping`, `tcpProbe`, `udpProbe` and multipath flows resolve
  their destination in an executor slot. The wait ends at a deadline: `resolutionTimeout` (20 s by
  default) for traces and ping, `config.timeout` from entry for the probes, whose connect or receive window is what resolution
  leaves. A trace or ping whose lookup times out throws `resolutionFailed` with details
  `"timed out"`; a probe reports its usual resolution failure and opens no socket. Cancelling the
  task, `cancelActiveTraces()` or `networkChanged()` during resolution returns at once, and a
  ping cancelled during its lookup throws `CancellationError` even if the lookup then fails.
  Names share the eight executor slots with STUN server names; literals never queue behind
  names (finding 5 in docs/ROBUSTNESS-TESTING.md).
- **The library's public-IP resolver asks every STUN server at once, and the first answer
  decides** (David, 2026-11-24: "return as decisive the first public IP we get … The goal is to
  be as fast as possible"). Each server's request goes out as soon as its name has resolved, on
  the event-based UDP transport, so a silent, slow or refusing server no longer delays the
  others, and no STUN exchange holds an executor thread. The first valid reply from any server
  ends the family's discovery at once; the other attempts are cancelled. For a trace the answer
  must be a public address of the family asked: a private one fails that server and the others
  go on. `getPublicIPs` takes the first address as given. 0.18 also took the first
  answer, but asked the servers one after another, so a silent first server cost its whole
  timeout before the second was asked.
- **A datagram that is not a STUN reply to the request is ignored until the timeout** (empty,
  shorter than a STUN header, another magic cookie, another transaction ID), as DNS ignores a
  foreign reply; 0.18 failed that server at once. A reply carrying the request's transaction ID
  that is otherwise invalid still fails that server, and only that server.
- **`getPublicIPs` waits at most 20 s for each STUN server's name lookup** (it waited as long as
  `getaddrinfo` took); a classified trace waits until the earlier of that and its discovery
  deadline. Cancelling the caller ends the wait at once.
- **The DNS query methods throw `connectionRefused` for a refused port** (they threw
  `sendFailed`): the server's host answered with ICMP port unreachable after the query was sent.
- **The DNS query methods throw `unreachable` for a host or network unreachable report** (they
  threw `timeout`): the ICMP report arrived after the query was sent, at once rather than at the
  timeout, so a caller that retried on `timeout` no longer does for this case.
- **The DNS query methods throw `unreachable` when this machine has no route to the server**
  (they threw `sendFailed`): `connect` or `send` failed with `EHOSTUNREACH`, `EHOSTDOWN`,
  `ENETUNREACH` or `ENETDOWN`. Every other send or connect failure still throws `sendFailed`, and
  `dnsProbe`'s results do not change for any of these.

- **A DNS reply that echoes another question is ignored** (#128). A reply carrying the query's
  transaction ID was accepted whatever question it echoed, and its answers were reported for the
  name that was asked. A datagram whose first question is readable and names another name
  (compared without regard to ASCII case), type or class is now ignored like one with a foreign
  transaction ID (RFC 5452 sections 3 and 9.1), by every DNS query, Team Cymru lookups
  included, and the query waits on to its deadline. A server that sends only such replies now makes
  the query methods throw `DNSError.timeout` (they returned its answers) and `dnsProbe` report
  `outcome == .timedOut`, `isReachable == false` (it reported `.answered`). A reply with no
  question section, such as a header-only REFUSED, still decides the query with its response
  code, and one whose first question cannot be read (a name that is not plain labels, over 255
  bytes or cut short, or a type and class cut short) is still `malformedResponse`. One case moves
  to that rule: a first question whose name is a compression pointer, which can only point into
  the header, was read as the root name and its response code believed; it is now
  `malformedResponse` (`dnsProbe`: `.malformedReply`, still reachable).
- **`seedPublicIP` rejects a NAT64 address embedding a non-global IPv4 address** (#139).
  `64:ff9b::/96` addresses were accepted whatever they embedded; RFC 6052 section 3.1 forbids the
  well-known prefix for non-global IPv4 addresses. `seedPublicIP("64:ff9b::192.168.1.1", …)` now
  returns `false`, and so does `64:ff9b::1`, which embeds `0.0.0.1`; `64:ff9b::8.8.8.8` is
  still accepted.
- **Address and destination strings containing a NUL are rejected** (#139). `inet_pton` and
  `getaddrinfo` read a C string, so `"8.8.8.8\u{0}junk"` was taken as `8.8.8.8`. Now
  `seedPublicIP` returns `false`; `isPrivateIPv4` and `isCGNATIPv4` return `false`;
  `reverseIPv6Nibbles` and `reverseDNS(_:)` return `nil` without a lookup; a DNS query to such a
  server throws `DNSError.invalidIP`; a source address with a NUL fails to bind
  (`TracerouteError.sourceIPBindFailed` for ping and trace, `DNSError.bindFailed` for DNS, an
  error result for the TCP and UDP probes); and
  a destination with a NUL throws `TracerouteError.resolutionFailed` from ping and trace and is
  an unresolved result from the TCP and UDP probes, where each resolved and probed the text before
  the NUL. Interface names are not checked.
- **The CLI describes a failed DNS probe as one that could not complete** (#140). `swift-ftr
  probe dns` printed `failed: the probe could not run` for `outcome == .failed`, which also covers
  a probe whose query was sent and whose receive then failed; it now prints `failed: the probe
  could not complete`.

- **`testBufferbloat` sends its default upload load to Cloudflare's speed test** (#89). With no
  `uploadURL`, the upload load went to `https://httpbin.org/post`, a free community service that
  makes no availability promise. It now goes to `https://speed.cloudflare.com/__up`, the same
  provider as the default download load, which is built for this traffic. The requests are
  unchanged (256 KiB POSTs on each of `parallelStreams` streams until the load phase ends). A
  caller that sets `uploadURL` is unaffected.

- **`getPublicIPs` ends when its caller is cancelled, and no longer blocks Swift's cooperative
  pool** (finding 9 in `docs/ROBUSTNESS-TESTING.md`). Its IPv4 and IPv6 sweeps are child tasks of
  the caller, and each STUN server-name lookup and each STUN attempt runs on the bounded executor.
  A cancelled call returns at once with what it had found, usually both fields `nil`, where it
  used to run on until every server had answered or timed out. `stunTimeout` is still per server;
  the call as a whole still has no bound while a server name is resolving. See
  `MigratingTo019.md`.
- **Public-IP discovery in `traceClassified` and `discoverPaths` stops at
  `publicIPDiscoveryTimeout` instead of running on in an executor slot.** Discovery is async: one
  deadline, `publicIPDiscoveryTimeout` from its start, bounds every STUN name lookup and STUN
  attempt, and is passed down to each. Each STUN attempt is its own executor request, abandoned
  after twice its per-server timeout or at the deadline, whichever is first, so a stalled attempt
  keeps one slot but the discovery moves on to the next server. See `MigratingTo019.md`.
- **The library's public-IP resolver is STUN only** (#153, decision 16 in
  `docs/BLOCKING-IO.md`). When IPv4 STUN failed, discovery asked `1.1.1.1` and `8.8.8.8` for
  `whoami.ds.akahelp.net` TXT, whose `ip` record is built from the client-subnet hint the resolver
  forwards: on one network a different host in the right /24 through one resolver and a different
  /24 through the other, on each of four tries. The fallback is deleted, with nothing in its place.
  Where STUN gets no answer, a trace or multipath run has no public address (`publicIP`,
  `clientASN` `nil`) where it may have had a wrong one, and `discoverPublicIPWithHostname()`
  throws; a host app supplies a known address with `seedPublicIP`, `publicIP` or its own
  `PublicIPResolver`. With STUN silent, discovery ends once both servers time out (about 4 s by
  default), and STUN no longer gives up part of the budget to the fallback.
- **Every STUN socket is bound before anything is sent, its server-name lookup included** (#151).
  The sweep resolved its server names before binding, so a tracer whose bind failed still sent the
  lookups; now a failed bind sends nothing. (The deleted fallback was not bound at all.) The
  lookups still use the system resolver, which is not bound to the interface.
- **`discoverPublicIPWithHostname()` asks the configured `publicIPResolver` strategy** once for a
  fresh IPv4 address (bypassing `SwiftFTRConfig.publicIP` and the cache, caching nothing); it
  ran the library's discovery whatever the strategy. It throws `PublicIPError.discoveryDisabled` for
  `.disabled` and returns only a globally routable IPv4 address, throwing
  `PublicIPError.noAddress(reason:)` otherwise, internal timeouts included. Cancelled during its
  hostname lookup, it throws `CancellationError`; it returned the address with a `nil` hostname.
- **`getPublicIPs` with a `sourceIP` runs only that family's sweep**, bound to it, and returns
  `nil` for the other family, which it used to sweep unbound. A `sourceIP` that is not an IP
  address sends nothing and returns both fields `nil`; it used to run both sweeps unbound.
- **`getPublicIPs` asks the library's resolver**, so it also binds every socket before its
  lookups. A STUN sweep opens its sockets only once admitted, one sweep per executor worker, so
  sweeps waiting their turn hold none. A call cancelled before it starts asks nothing. An IPv6
  source address whose `%zone` is empty or names no interface (`::1%`) now sends nothing for its
  family, where it was bound with no scope.

- **A classified trace asks for its public address once, after its probes, for the family they
  used** (decision 12). It asked for IPv4 before the probes, whatever the destination, and when
  that failed the classifier asked again with the same budget, so a failed discovery cost two
  budgets (finding 6 in `docs/ROBUSTNESS-TESTING.md`); it now costs one, and a deadline that
  passes during the question finds the hops already measured. An IPv6 trace now asks for an IPv6
  address (the library's resolver uses IPv6 STUN) where it was labelled with
  the IPv4 one, so `publicIP` and `clientASN` describe the IPv6 path, or are `nil` where IPv6 STUN
  gets no answer.
- **Public addresses are kept per family and must be public.** A seed fills only its own family's
  slot, so an IPv6 seed no longer labels an IPv4 trace; `SwiftFTRConfig.publicIP` answers only
  traces of its own family (a trace of the other family asks the strategy, which by default sends
  STUN). An address that is not globally routable, whether configured, returned by a resolver or
  found by the library's discovery, is not used: a configured private or documentation address is
  ignored where 0.18 used it, and the trace asks the strategy instead. An IPv4-mapped address
  (`::ffff:a.b.c.d`) from any of them is IPv4, kept as `a.b.c.d`.
- **`swift-ftr trace` and `multipath` with `--public-ip` send no discovery traffic** whatever the
  address; one the library refuses, or of the other family, means no public address.
- **A multipath run asks for its public address once** (decision 12). `discoverPaths` asks for
  IPv4 in the parent, after registering for cancellation and before its first batch of flows, and
  hands the answer, or its absence, to every flow. Each flow used to discover on its own when
  nothing was cached, so a failing discovery cost every flow a budget and a caller's resolver
  would have been asked once per flow. The parent caches an accepted answer per family as a
  classified trace does, where flows never wrote theirs back, and `NetworkTopology.publicIP` is
  that answer rather than the first path's. A network change during the question ends the run
  with `TracerouteError.cancelled` before any flow probes.
- **Reverse DNS for traces asks the system's DNS daemon directly** (`DNSServiceQueryRecord`)
  instead of calling `getnameinfo` on the blocking-I/O executor. A lookup holds no thread, is
  stopped at its deadline, and neither waits for nor holds an executor slot; at most 32 are in
  flight in the process. Names in `/etc/hosts` only (such as `broadcasthost`) are not found, and
  a label byte outside printable ASCII is escaped (`\DDD`). The public `reverseDNS(_:)` still
  calls `getnameinfo`.
- **Only hostnames are cached by reverse DNS.** An address with no name is asked again by the
  next trace, where 0.18 cached "no hostname", a timeout included, for the whole TTL. An address
  whose question got no answer by its deadline is not asked again for ten minutes and reports no
  hostname at once meanwhile (David, 2026-11-24: "10 minutes is a reasonable in-memory cache of
  no response for a reverse DNS lookup"). Within one trace each hop address is asked once.
- **A link-local hop's reverse lookup gets at most one second.** Those addresses are asked by
  multicast on the link, which never answers "no such name".
- **The reverse-DNS stall breaker counts unanswered questions, not slow lookups.** It opens after
  two in a row that were asked and got no answer. A lookup that never got its turn, a link-local
  lookup and an error do not count; an answer or "no such record" resets it; one address counts
  once in a run (proposed by an agent, not yet confirmed by David, 2026-11-24). As in 0.18 an
  open breaker closes only on a reset or an answer to a lookup in flight, never by time.
- **Lookups of one address share one query** (David, 2026-11-24: "Build share lookups"), so the
  flows of a multipath run make one daemon query per hop, not one per flow. One address is one
  PTR question (David, 2026-11-24: "one identity, one write rule"): an IPv4 address and its
  IPv4-mapped spelling share the query, the answer and the holdoff, and a link-local zone keeps
  its interface. A query outlives callers that leave, bounded by its own timeout; traces,
  multipath flows and `discoverPublicIPWithHostname()` are still released at once when cancelled.
- **A network change stops reverse lookups in flight.** `networkChanged()`, `clearCaches()` and
  `invalidateNetworkScopedRDNS()` cancel them, end every holdoff, and let none write or send
  afterwards. A global address being looked up at that moment is asked again by the next trace,
  and a trace's batch of lookups that began before the change asks nothing more after it.
- **A multipath flow cancelled during its own reverse-DNS wave returns at once.** The flow looked
  up the destination and the public address after its trace without racing the wait against
  its cancellation, as `trace` and `traceClassified` already did, so a lookup that ignored
  cancellation held the whole `discoverPaths` call.

- **An ASN lookup's `timeout` bounds the whole call through every built-in resolver**
  (Enrichment Lifetimes in docs/BLOCKING-IO.md). One deadline is taken when `resolve` is called
  and passed down unchanged. `CymruDNSResolver` (`.dns`) ends every origin and AS-name query, on
  every server, by it; it no longer gives each query, server and wave of eight the full timeout
  again, so a silent first server can use up the budget before the second is asked.
  `HybridASNResolver` (the default `.hybrid(.embedded)`), which ignored its timeout, waits for a
  database still loading only until it, and waits for its DNS fallback only until it.
  `LocalASNResolver` waits for its database only until it. `CachingASNResolver` stops each caller
  at it, even when the resolver behind it overruns. Shared work keeps its own budget: a cached
  lookup runs for its own `timeout` (a hybrid fallback for `fallbackTimeout`) from when it
  starts, so a caller with little time left cannot cut it short for another. A passed deadline
  starts nothing but still returns what is known without I/O: cached answers, a database another
  resolver already holds, and what a running lookup has learned. A timeout of zero, below zero or
  NaN has passed on entry; infinity never passes.
- **A lookup returns every answer it has when its time runs out**, an AS number whose name has
  not arrived included, with an empty `name` (David, 2026-11-24: "yes on partials"). Team Cymru's
  origin answers are published as they arrive and passed up through every resolver waiting on
  them, however the resolvers are stacked, so a caller of the cache, the hybrid or `.dns` gets
  them at its deadline. An entry without a name is not cached, so the next lookup asks for
  the name again. A lookup throws only when it has no answer and a lookup it waited on failed.
- **A caller that stops waiting stops nothing shared.** A cached lookup, the database load and a
  hybrid's DNS fallback run on for every other caller when one reaches its deadline or is
  cancelled, and the resolver answers its next lookup from the same load. A cancelled caller of
  `LocalASNResolver.resolve` gets `CancellationError` while the database is loading (it used to
  wait for the load), and a cancelled `preload()` returns while the load continues.

### Bug fixes

- **A ping whose send failed ends once every probe that was sent is answered** (#138). Early
  completion compared the replies with the configured `count`, which a ping with a failed send
  never reaches, so it waited out its whole reply window. Once the send loop has finished, it now
  compares them with the sends that succeeded, whether the loop or the last reply comes last.
  Results are unchanged; a ping with an unanswered probe still waits out the full `timeout` after
  its last send.
- **The README's DNS Probe feature line described the query API** (#136). It now describes
  `dnsProbe`, with the 11-record-type query API (`tracer.dns`) listed separately.

### Tooling

- **`testDatabaseReleasedAfterLastResolverGoesAway` waits for the release** (#189). It failed
  intermittently in CI because it read the store the instant the resolver's scope ended, and the
  release is not that prompt: on 0.18 the task that loaded the database still held it as its
  result until the runtime freed the finished task, after the caller had resumed. Under CPU load
  7 of 300 repetitions found it still resident at that instant, every one released within about
  1 ms, and none with the load's result held elsewhere. Not a leak, so the test now waits for the
  release under a 20 s watchdog.
- **Fixture teardown no longer parks a thread of Swift's cooperative pool** (#129). `stop()` on
  the loopback test fixtures (`FakeICMPNetwork`, `LoopbackUDPResponder`, `LoopbackTCPServer`,
  `ScriptedDNSPeer`, `RefusingThenAnsweringUDPPort`, `EndlessReplies`) and
  `BlockedSendPair.close()` used to wait on a semaphore for the fixture's thread, from `defer` in
  async tests: 547 calls on cooperative threads per offline run, 2.8 s of parked thread time in
  all, up to 21 ms each. They now signal and return, and each fixture thread closes its own socket as it
  exits, under the lock any other sender checks, so a descriptor number is never used after it is
  closed. `LoopbackTCPServer.stopAndWait()` is added for a test that needs the handlers joined.
  With `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` the offline suite ran in 7.4 to 8.8 s before and
  4.6 to 4.9 s after (three runs each, debug, one Mac); with the default pool, 4.05 s against
  4.03 s.
- **The DNS wire-hardening tests pass with the cooperative pool limited.** Their fixture blocked
  in `recvfrom` inside `Task.detached`, and with `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` the
  query it was answering could not run, so a test failed with a timeout. The fixture now
  receives on a thread of its own.
- **Tests that wait for a cancellation to land fail at a watchdog instead of hanging** (#135).
  `cancelActiveTracesInterruptsASNEnrichment` waited forever on its trace when
  `cancelActiveTraces()` did nothing; it now fails after its 20 s watchdog. The same
  `measure(within:)` wrap is on every other test that awaited a task only its cancellation, or a
  deadline under test, could end: in the blocking-I/O bridge, bufferbloat, interface-bound HTTPS,
  multipath, ping lifecycle, TCP probe and DNS wire-hardening tests.
- **`cancelledLookupNotCached` covers the stall breaker.** It cancels two reverse-DNS lookups
  that have each run past the stall threshold and checks that neither opens the breaker, with two
  uncancelled lookups of the same length as the control that does. The previous version, which
  cancelled one lookup at once, passed with the cancellation check moved below the breaker
  update; this one fails.
- **The blocking DNS query is removed**; every DNS query now uses the event-based transport. The
  public-IP test seam is async and receives the resolver's request, and task-local seams point
  STUN servers at loopback fixtures, resolve their names without a lookup, and observe each STUN
  send.

0.18.1 — 2026-11-22
-------------------

Bug fixes found by working through the open issues after 0.18.0. No public API is added, removed
or changed: `swift package diagnose-api-breaking-changes v0.18.0` reports no breaking change.
Three results differ for an unmodified caller, each because 0.18.0 reported the wrong thing; they
are listed first.

### Behavior changes

- **`httpProbe` reports a server that sent its headers and then stalled its body as reachable**
  (#122). URLSession tells the probe about a response only once body bytes follow the headers, so
  such a server reached the timeout and was reported as `isReachable == false`,
  `statusCode == nil`, error `"Timeout"`. When the timeout fires after the first response byte
  arrived, the result is now `isReachable == true`, `rtt` is the time to that byte, and `error`
  begins `"Timeout: "` and says whether the headers were complete. `statusCode` is set when
  URLSession had parsed the headers, which it does once some body bytes have arrived; with none,
  complete headers cannot be told from a partial status line, so it stays `nil`. A timeout before
  any response byte is unchanged. The probe still reports these only at its timeout, not when the
  headers arrive.
- **A DNS error reply that is missing records its header declares is malformed** (#119). The
  question and answer records a reply's header declares are now checked before its response
  code, for every code, as they already were for NOERROR. A reply with the query's transaction
  ID, an error code such as NXDOMAIN, SERVFAIL or REFUSED, and a declared question or answer
  record that is missing or cut short now throws `DNSError.malformedResponse` from the query
  methods (it threw `serverError`), and `dnsProbe` reports `outcome == .malformedReply` with
  `responseCode == nil` (it reported `.answered` with that code). `isReachable` and `rtt` are
  unchanged. Well-formed error replies keep their code, including NXDOMAIN with an SOA in the
  authority section and REFUSED sent as a bare header; authority and additional records are
  not checked, for any code.
- **`seedPublicIP` rejects IPv6 addresses outside the unicast space** (#92). It accepted any IPv6
  address its special-range checks did not name, including deprecated site-local `fec0::/10`
  (RFC 3879), IPv4-compatible `::/96` and other blocks the IANA IPv6 Address Space registry
  reserves, none of which can be a host's public address. It now accepts IPv6 only in `2000::/3`
  (RFC 4291 section 2.4) or the NAT64 prefix `64:ff9b::/96` (RFC 6052), still minus the
  special-purpose ranges it already rejected, and returns `false` for the rest, so discovery runs
  instead. IPv4 checks are unchanged; they already matched the IANA IPv4 registry. Hop
  classification is unchanged.

### Bug fixes

- **`ping` counts only the first reply to each request it sent** (#106). Any echo reply carrying
  the ping's identifier was recorded under its sequence number, and the ping ended once it held
  as many as it sends. A reply to a sequence never sent could end a ping after its first probe
  with no loss reported, or before a later probe's reply with loss reported on a clean path; a
  reply to a sequence not yet sent was taken as that probe's reply, with a negative RTT; a
  duplicate replaced the first reply's RTT and TTL. Such replies are now ignored, including one
  that reached the socket before its request left (while the send was retrying buffer
  pressure), judged by the kernel's arrival stamp (`SO_TIMESTAMP_MONOTONIC`). On a network
  that sends them, `received`, `packetLoss` and the RTTs can differ from 0.18.0, which
  misreported them. `PingConfig.timeout` is now documented as what it always was: the reply
  window after the last request, within which a reply to any earlier request still counts.
- **`tcpProbe` and `udpProbe` no longer probe on a blocking socket when `fcntl` fails** (#107).
  Both ignored the results of the two `fcntl` calls that set `O_NONBLOCK`. A blocking TCP
  `connect` waits for the kernel's own connect timeout, past the probe's timeout and its
  cancellation, and then reports `.error` instead of `.filtered`. Either probe now returns at once
  with the result its other socket-setup failures give (`isReachable == false`, `rtt == nil`,
  `connectionState == .error` for TCP, `responseType == nil` for UDP) and an `error` such as
  `Failed to make socket non-blocking: fcntl F_SETFL failed (errno=22): Invalid argument`, before
  sending anything, with the socket closed.
- **`swift-ftr probe dns` says how an unreachable probe ended** (#113). The pretty output printed
  only `✗ Unreachable` whatever happened; it now adds an `Outcome:` line in plain words (refused:
  host is up, nothing listening on the port; timed out; unreachable; malformed reply; failed),
  and an `Elapsed:` line when something came back without a round trip, such as a refusal. An
  answer prints as before. `--json` output, the flags and the exit status are unchanged: exit 1
  when the server is not reachable (refused, timed out, unreachable, failed), 0 otherwise.
- **Documentation corrections (#96).** The guides and reference say which operations
  `networkChanged()` and `cancelActiveTraces()` end (`trace`, `traceClassified`, `traceStream` and
  `discoverPaths`, not `ping` or the probes), that multipath public-IP discovery honours
  `publicIPDiscoveryTimeout`, and which work uses the blocking-I/O executor (system reverse DNS
  and public-IP discovery, not DNS queries or Team Cymru lookups). The README says that
  `trace --json` never sends private, CGNAT, loopback, link-local, multicast or unspecified
  addresses to Team Cymru, and that `-i` is the interval on `ping`, so cross-command guidance uses
  `--interface`. The EAGAIN page's summary says a trace in which no probe was sent throws rather
  than reporting `.notSent`.

### Tooling

- **The offline test selection no longer reaches the network (#92, #89).** With
  `SKIP_NETWORK_TESTS=1 PTR_SKIP_STUN=1`, classification tests ran live STUN, lifecycle and cache
  tests made real reverse-DNS lookups and traces, `STUNTests` traced 1.1.1.1 and queried Team
  Cymru, and the "unreachable host" probe tests sent packets to 192.0.2.1. Each now uses a loopback
  fixture or a local substitute and keeps its claim. The HTTP probe success and 404 tests, which
  failed whenever the third-party test site was slow, run offline against a loopback server; one
  gated HTTPS smoke test remains, with no assertion on the server's speed.
- **Multipath flow workers carry every `SwiftFTRConfig` field of the tracer that started them**
  (#91). The per-flow configuration was rebuilt field by field and left `rdnsCacheTTL`,
  `rdnsCacheSize`, `rdnsLookupTimeout` and `asnResolverStrategy` at their defaults. Flows did not
  act on those defaults: they share the caller's reverse-DNS cache and ASN resolver, which are
  built from those settings, and tests now pin that a flow's reverse DNS stops at the caller's
  deadline and that it classifies with the caller's resolver. One helper now copies the whole
  configuration except a flow's hop limit, per-probe wait and forced IPv4 family, and a test fails
  if a field added later is not carried over. No caller-visible change.

0.18.0 — 2026-11-22
-------------------

Robustness under a failing network, found by a new offline fault-injection battery that stages
each kind of failure phase by phase. A network change now ends every `trace`, `traceClassified`,
`traceStream` and `discoverPaths` in flight (ping and the probes are not tied to the tracer's
network changes), and several waits are now bounded by the caller's own configuration. DNS
queries, `dnsProbe` and Team Cymru ASN lookups wait for their reply without holding a thread, so
they no longer queue behind stalled reverse-DNS lookups for a blocking-I/O worker.
One public API is added, a structured outcome on `dnsProbe` results; none is removed or changed:
`swift package diagnose-api-breaking-changes v0.17.1` reports no breaking change. Upgrading from
0.17: see the "Migrating to SwiftFTR 0.18" DocC article.

### Behavior changes

What an unmodified caller will see differently. Each has an entry, with before-and-after code, in
the "Migrating to SwiftFTR 0.18" DocC article.

**Cancellation and network changes**

- **`ping` throws `CancellationError` when its task is cancelled.** It threw
  `TracerouteError.cancelled`, the error that means the tracer ended an operation, although ping
  is not tied to `networkChanged()` or `cancelActiveTraces()`.
- **`trace` and `traceClassified` say who cancelled them.** Cancelling the calling task throws
  `CancellationError`; `networkChanged()` or `cancelActiveTraces()` throws
  `TracerouteError.cancelled`, also when the caller cancelled too. A caller's own cancellation
  used to be reported as `TracerouteError.cancelled` in most phases and as `CancellationError` at
  some checkpoints between phases, so a caller that retried on `TracerouteError.cancelled`
  retried after cancelling itself.
- **`discoverPaths` throws `TracerouteError.cancelled` on `networkChanged()` and
  `cancelActiveTraces()`.** It used to ignore both, run to completion and return a topology
  measured on the old network. A topology or flow error that arrives after the invalidation began
  but before the call returned is discarded too. Cancelling the calling task now always
  throws `CancellationError`. In 0.17 it depended on where the cancellation landed:
  `TracerouteError.cancelled` during a flow's probe receive window, where the flow's trace
  reported the caller's cancellation as the tracer's, and `CancellationError` at the
  task-cancellation checkpoints inside and between flows. When both happened,
  `TracerouteError.cancelled` is reported.
- **A network change ends a trace waiting on reverse DNS at once.** `networkChanged()` and
  `cancelActiveTraces()` did not interrupt the hostname lookups at the end of `trace()` and
  `traceClassified()`, so the trace threw `TracerouteError.cancelled` only when the slowest lookup
  reached its deadline (5 s by default). It now throws at once.
- **`dnsProbe` throws `CancellationError` when its task is cancelled.** It returned a result with
  `isReachable == false` and `error == "Unexpected error: CancellationError()"`.

**DNS queries and `dnsProbe`**

- **A refused DNS port is reported as a refusal, not as silence.** When the server's host answers
  that nothing is listening on the port (ICMP port unreachable), the query methods throw
  `DNSError.sendFailed`, and `dnsProbe`'s `error` says "Connection refused - the host is up but no
  DNS server is listening on this port". Both reported `DNSError.timeout` and "Timeout - no
  response", although the refusal arrived at once. `dnsProbe` still reports the server
  unreachable (`isReachable == false`, `rtt == nil`): it answers whether DNS works there. Silence
  is still `DNSError.timeout`.
- **A DNS query ignores datagrams addressed to another query.** A datagram from the server whose
  transaction ID is not the query's, or that is too short to carry one (an empty datagram
  included), is consumed and ignored, and the query keeps waiting, to the same timeout, for its
  own reply. 0.17 let the first datagram decide: a wrong transaction ID threw
  `DNSError.malformedResponse` and `dnsProbe` reported the server reachable with "Malformed
  response", an empty datagram threw `DNSError.timeout` at once, and a one-byte datagram threw
  `DNSError.malformedResponse`. So a stale reply to an
  earlier query on a reused port no longer makes a silent server look like one that answered: a
  server that sends only such datagrams is now `DNSError.timeout`, and `dnsProbe` reports
  `outcome == .timedOut` with `isReachable == false`. A datagram that carries the query's ID but
  is otherwise invalid is still `malformedResponse` and `malformedReply`. The Team Cymru TXT
  lookups, which use the same event-based transport, and the IPv4 whoami fallback, which still
  waits in a blocking `recv`, follow the same rule: after a wrong-ID datagram they keep waiting
  for the rest of that server's timeout before trying the next server, instead of moving on at
  once. The whoami path also treats a reply that arrives after its deadline as a timeout and tries
  the next server.
- **`dnsProbe` reports host and network unreachable as such.** When the network reports the
  server's host or network unreachable after the query is sent, `dnsProbe` returns
  `outcome == .unreachable` with an `error` naming it and its errno ("Host unreachable - …" or
  "Network unreachable - …"). It said "Timeout - no response", although the report arrived before
  the timeout. `isReachable` stays `false`; the query methods still throw `DNSError.timeout`.
- **`dnsProbe` reports no route to the server as unreachable.** When `connect` or `send` fails
  with `EHOSTUNREACH`, `EHOSTDOWN`, `ENETUNREACH` or `ENETDOWN` (no route, or the interface is
  down), `dnsProbe` returns `outcome == .unreachable` with "Network unreachable - this machine has
  no route to the server (errno=…)" or a similar message, and `elapsed == nil`. It said "Failed to
  send query". Other `connect` and `send` failures still start "Failed to send query", now followed
  by the failing call and its errno where there is one, for example "Failed to send query - send
  failed (errno=1: Operation not permitted)". The query methods still throw `DNSError.sendFailed` for all of them.
- **`dnsProbe` names a receive error instead of calling it a timeout.** A socket error while
  waiting for the reply that is not a refusal or an unreachable report says "Receive failed - the
  socket reported an error while waiting for the reply (errno=…)", with `outcome == .failed`. It
  said "Timeout - no response". The query methods still throw `DNSError.timeout` for it.
- **DNS round-trip times no longer include a wait for a worker.** `DNSQueryResult.rttMs` (the
  `tracer.dns` queries), `DNSProbeResult.rtt` (`dnsProbe`), and the `rtt` of `reverseDNS`,
  `reverseIPv6`, `queryA` and `queryAAAA` are now measured from sending the query to reading the
  reply. They were measured from the call, so they included any wait for one of the eight shared
  blocking-I/O workers, which stalled reverse-DNS lookups can hold for seconds, and socket setup.
- **Invalid DNS inputs are reported before any socket is opened.** A query with an invalid
  timeout, name or server address, or a source address of the wrong family for the server, throws
  that error (`invalidTimeout`, `invalidHostname`, `invalidIP`, `bindFailed`) at once. In 0.17 some
  of these checks ran only once a blocking-I/O worker picked up the query, so behind busy workers
  the error could be late. Which ones depended on the entry point: `dnsProbe` checked the timeout
  and name first, the query functions checked less up front, and the server address and the
  source address's family always waited for a worker. `dnsProbe` reports an invalid server
  address or a wrong-family source address in its result's `error` rather than throwing, as
  before.

**Traces and multipath**

- **A trace whose socket cannot be made non-blocking now fails instead of running.** `trace`,
  `traceClassified` and `traceStream` (and `discoverPaths`, whose flows run the same trace) throw `TracerouteError.socketCreateFailed` when either
  `fcntl` call that sets `O_NONBLOCK` fails, before any probe is sent, as `ping` already did.
  Previously the failure was ignored and the trace ran on a blocking socket, where its receive
  loop could wait past its deadline for a reply that never came.
- **`discoverPaths` honours `publicIPDiscoveryTimeout`.** Its flows used the 6 s default whatever
  was configured.

### New public API

- **`DNSProbeResult.outcome` and `DNSProbeResult.elapsed`.** `outcome` is a `DNSProbeOutcome`:
  `answered`, `refused`, `timedOut`, `malformedReply`, `unreachable` or `failed`, so a caller can
  tell a refused port from silence without parsing `error`. It is a struct with static members,
  not an enum, so a later release can add an outcome without breaking a `switch`; keep a
  `default` arm. `elapsed` is the time from sending the query until something came back from the
  network, and `nil` when nothing did; it is the only timing for a refusal, whose `rtt` stays
  `nil`. A new initializer takes both. The existing initializer, and JSON written by
  0.17 without an `outcome` key, still work and derive both from the other fields. Encoding adds
  the `outcome` key, and the `elapsed` key when it has a value; both also appear in
  `swift-ftr probe dns --json` output.

### Bug fixes

- **A cancelled reverse-DNS lookup is no longer cached as "no hostname".** A lookup cut short by
  cancellation was recorded as a negative answer for the full cache TTL (24 h by default), so the
  hop showed no hostname until the cache was cleared. A cancelled lookup also no longer counts
  toward the reverse-DNS stall breaker.
- **A cancelled `discoverPaths` flow stops promptly.** A flow cancelled during public-IP discovery
  no longer goes on to resolve its destination, and one cancelled during classification no longer
  waits on an ASN database load shared with other resolvers.
- **DNS queries and Team Cymru lookups no longer wait for a blocking-I/O worker.** Each query is
  one non-blocking UDP exchange watched by Dispatch sources, so it holds no thread and starts at
  once even while every worker is held. Behind a full executor a DNS query waited without limit,
  and a Cymru lookup gave up after three timeouts without sending anything, so a trace lost its
  ASN data. Cancelling the calling task now also ends the query itself and closes its socket;
  0.17 released the caller at once but left the query running on its worker until its timeout. A
  Cymru lookup waiting for one of its eight query slots now returns at once.
- **A DNS query whose send meets a full interface queue is retried within its timeout.**
  `ENOBUFS` retries after a short timer, where it failed with `DNSError.sendFailed` at once, and
  `EAGAIN` waits for the socket to drain without holding a thread. A send that does not succeed
  before the timeout still throws `sendFailed`.
- **A STUN timeout under one microsecond no longer waits forever.** It truncated to a zero socket
  timeout, which means none. Reachable through `getPublicIPs(stunTimeout:)`.
- **Traces, streams and pings end on time under a flood of irrelevant replies.** Each receive
  loop drained its socket without a limit on the queue that also delivers its deadline, its
  cancellation, ping's sends and a stream's retry. A socket kept readable by well-formed replies
  for another identifier could hold that queue, so the operation outlived its own timeout,
  ignored cancellation, and, for ping, sent no further probes. Each read callback now handles at
  most 64 datagrams and checks for cancellation and its deadline before every read; a longer
  backlog is read over later callbacks, so no reply is lost.
- **A stream cancelled by the tracer just before it ends reports the cancellation.** A
  `cancelActiveTraces()` or `networkChanged()` that landed after a `traceStream` had finished
  probing but before it ended the stream was recorded and then ignored: the consumer saw a normal
  end. The stream now decides its outcome, unregisters and ends in one step on the tracer.
- **A trace cancelled by both its caller and the tracer reports the tracer's cancellation.**
  `traceClassified` cancelled at a checkpoint between phases, public-IP discovery among them,
  reported `CancellationError` even when `networkChanged()` had also ended it.
- **A trace's socket is closed only once dispatch has let go of it.** The trace paths closed the
  descriptor as the call returned, while the cancelled read source could still hold it, so the
  number could be reused under it. The descriptor is now closed from the read source's
  cancellation handler, before the call returns, as ping and the TCP and UDP probes already did.

### Tooling

- An offline fault-injection battery (`FaultInjection*Tests`) stages failing networks phase by
  phase through task-local test seams and loopback fixtures, with watchdogs to catch an operation
  that does not return and result checks to catch one that returns the wrong answer. See
  `docs/ROBUSTNESS-TESTING.md`.
- Tests that wait for a fixture to start, become ready or be cancelled, or poll until a fixture
  has run, now fail after ten seconds instead of hanging the run when that never happens (#105).
  Waits that cannot fail to end (a fixture's own stop path, a stall the test itself releases, a
  call with its own timeout) are left as they are.
- The offline tests no longer assert wall-clock upper bounds, which failed on slow CI runners
  while the library behaved correctly (#118). A test that an operation ends early gives it a
  window longer than a watchdog; a test that a caller was released asserts it returned while the
  stall was still in force.

### Dependencies

- **SwiftIP2ASN floor raised to 0.6.0.** For `.remote` and `.hybrid(.remote)` ASN strategies, a
  refresh no longer goes through URLSession's local HTTP cache, which fixes a warm-cache refresh
  that could fail with HTTP 404. CIDR containment is corrected for prefixes that end inside a
  byte (IPv4 /25, IPv6 /127). The bundled database is the 2026-11-16 build: 459,655 IPv4 ranges,
  119,798 IPv6 ranges and 86,901 ASNs. Lookup APIs are source-compatible.

0.17.1 — 2026-11-21
-------------------

A robustness release for the bridge that carries the library's blocking lookups: reverse DNS,
DNS and ASN queries, and public-IP discovery during a classified trace. A cancellation at the wrong instant could crash the
process or leave the caller suspended forever, and callers that gave up on queued work leaked it.
All three are fixed, one more unbounded wait is bounded, and the embedded ASN database is
refreshed.

No public API changes: `swift package diagnose-api-breaking-changes v0.17.0` reports none.
Upgrading is a version bump, and it raises the SwiftIP2ASN floor to 0.5.2.

### Bug fixes

- **A cancelled call with a deadline no longer crashes the process.** When the calling task was
  cancelled in the instant between the bridge's cancellation check and arming its deadline timer,
  the timer was created, cancelled and released without ever being resumed, which libdispatch
  treats as a client bug and traps on (`EXC_BREAKPOINT` in `_dispatch_queue_xref_dispose`). Every
  blocking call that carries a deadline went through this path. A downstream consumer saw it in
  the field as rare crashes. The timer is now created only when it will be armed.
- **A call cancelled while it was being submitted no longer hangs forever.** Blocking
  lookups (reverse DNS, DNS and ASN queries, public-IP discovery during a classified trace) cross
  one bridge onto a bounded executor. If the caller was cancelled in the short window while that bridge was
  submitting the work, nothing was left to resume the caller: it stayed suspended permanently,
  deadline or not. In a test that cancels 10,000 calls at varying moments, some never returned;
  now all do. An operation that finishes for any reason resumes its caller if nothing else has.
- **Abandoned blocking calls are released.** An operation whose caller gave up while it was
  still queued, by cancellation or by deadline, was never freed, and a deadline that fired first
  also kept its timer. During an outage, when queued lookups time out one after another, that was
  one leaked operation per lookup.
- **A Team Cymru ASN lookup no longer waits without limit for a free worker.** The DNS fallback
  that `.dns` and `.hybrid` use bounded each query once it was running, but not the time it spent
  queued for one of the eight shared blocking-I/O slots. With every slot held by stalled resolver
  calls from sibling tracers, ASN enrichment waited for as long as they stalled. Each lookup now
  gives up three query timeouts after it is submitted (two server attempts, plus one timeout of
  queueing) and that address is reported without ASN data, as it already is when the query itself
  times out. This is one of the unbounded waits identified in #84; whether it is what holds
  `traceClassified` past 60 seconds in the field is not yet established.

### Dependencies

- **SwiftIP2ASN floor raised from 0.4.1 to 0.5.2.** The embedded database, the default ASN source
  since 0.17.0, moves to iptoasn data of 2026-11-02 (459,655 IPv4 and 119,798 IPv6 ranges across
  86,901 ASNs). SwiftFTR's own API is unchanged. Callers that also import SwiftIP2ASN directly
  should read its 0.5.0 notes: `UltraCompactError` gained a `validationFailed(_:)` case, so an
  exhaustive `switch` over it needs the new case.

### Tooling

- `SendBurstDegradationTests` used a socket it had just closed as its "always fails" descriptor.
  Under the parallel suite another test could be handed the same descriptor number, so the test
  failed intermittently and could send probes on that other test's socket. It now uses a
  descriptor that is never open (#86).
- Probe tests force-unwrapped the round-trip time of a live probe, so an unreachable external test
  site killed the test process with a trap instead of recording one failed expectation. They now
  fail the expectation.
- The self-hosted integration workflow uses `actions/checkout@v7`, matching the other workflows.

0.17.0 — 2026-09-03
-------------------

Two themes. A caller no longer has to replace the `SwiftFTR` actor to react to a network change:
cancellation, reverse-DNS eviction, public-IP freshness, and hop budgets are now independently
controllable. And ASN enrichment no longer depends on the network by default, because the
embedded database is now the default source and is loaded once per process rather than once per
tracer.

Everything here is additive. `swift package diagnose-api-breaking-changes v0.16.0` reports no
breaking changes, so upgrading is a version bump. Read the behavior changes below, since two of
them alter what an unmodified caller does at runtime.

### Behavior changes

- **ASN lookups now use the embedded database by default.** The default `asnResolverStrategy`
  changes from `.dns` to `.hybrid(.embedded)`: the local database answers first, and DNS is
  consulted only for addresses it does not cover. Until now the embedded database shipped but was
  never loaded unless a caller opted in, so every ASN lookup was a Team Cymru DNS query.

  Measured by `AsnStrategyBench` on a fixed set of ten public addresses, release build, 2026-09-03:
  every strategy resolves 10/10, so this is a latency and reliability change rather than a coverage
  change. Cold resolution of the set drops from 0.187s on `.dns` to 0.059s on `.hybrid(.embedded)`,
  where the local figure is dominated by the one-time database load and the DNS figure varies with
  the resolver in front of you. The point is less the millisecond count than what the common path
  depends on: nothing on the network. That matters because a cold DNS lookup against an
  unresponsive resolver stalls for 30 seconds, and callers that discard caches on a network change
  re-pay the cold path every time.

  The cost is memory. One loaded database is about 15 MB, and the first load takes process
  footprint to roughly 50 MB, because the decoder's scratch buffers are retained by the allocator
  rather than returned to the system. That is paid once per process however many tracers exist.
  Callers who want the old behavior can pass `asnResolverStrategy: .dns`; those who want no
  network under any circumstances can pass `.embedded`. Call `preloadASNDatabase()` early to move
  the first-load cost off the first trace.

- **`isPrivateIPv4(_:)` and `isCGNATIPv4(_:)` validate addresses strictly.** Both now use the same
  byte-based parser as scope classification. Malformed dotted strings return `false` instead of
  being classified from only their first one or two components. Valid IPv4 behavior is unchanged.

### New public API: network-transition lifecycle

`networkChanged()` cancels traces and clears every cache as one operation, so a caller with
evidence that only part of the network state changed had to either over-invalidate or replace the
actor. Replacing the actor risks orphaned tasks on the shared blocking-I/O executor. Each control
below is now independently callable, and `networkChanged()` remains the conservative composition
of all of them.

- `cancelActiveTraces()` cancels in-flight traces while preserving cached reverse-DNS entries, the
  discovered public IP, and ASN results. Cancellation interrupts in-flight reverse-DNS and ASN
  enrichment rather than letting those phases run to completion. Traces registered while
  cancellation is in progress stay tracked for the next call rather than being silently dropped.
- `invalidateNetworkScopedRDNS()` evicts only network-scoped entries — private, CGNAT, link-local,
  loopback and unique-local — and resets the reverse-DNS stall breaker. Globally routable
  hostnames survive, and in-flight global lookups finish normally.
- `seedPublicIP(_:source:)` seeds a validated public address into the actor's cache for the current
  generation, so a caller that already knows the answer can skip discovery without the permanent
  suppression that setting `SwiftFTRConfig.publicIP` implies. It rejects non-global addresses
  (RFC 1918, CGNAT, link-local, loopback, unique-local, multicast), malformed input, zone-suffixed
  addresses, and placeholder sentinels; it canonicalizes what it accepts, so a seeded address reads
  back in the same form the rest of the API reports; and it supersedes any in-flight discovery, so a
  slower lookup already running cannot overwrite it. A seed does not survive `invalidatePublicIP()`,
  `clearCaches()` or `networkChanged()`. `PublicIPSource` (`.validatedCallerCache`,
  `.gatewayReported`) makes the caller state where the address came from, but the library does not
  retain it and treats every accepted address identically; whether to persist and act on the
  distinction is an open question, and until it is answered the parameter is documentation at the
  call site rather than behavior.
- `TraceOptions` carries per-operation overrides, currently `maxHops`, via `trace(to:options:)` and
  `traceClassified(to:vpnContext:resolver:options:)`. Out-of-range values throw
  `TracerouteError.invalidConfiguration`.

The existing `trace(to:)` and `traceClassified(to:vpnContext:resolver:)` entry points keep their
exact shapes, so callers and DocC symbol links continue to resolve unchanged.

### Performance and reliability

- **The local ASN database is loaded once per process and shared.** Every `LocalASNResolver`, and
  so every `SwiftFTR` and `HybridASNResolver` built for the same source, reads one copy through a
  process-wide store that also coalesces concurrent loads. Until now each instance decompressed and
  held its own copy, and `preloadASNDatabase()` warmed only the instance it was called on. This
  matters for callers that hold one tracer per interface, since interface binding is fixed at
  construction.

  Measured in a release build on Apple M4 with `swift run -c release asnloadprobe 8`: constructing
  and preloading 16 tracers took the process from 6 MB to 508 MB resident at 56–62 ms per tracer;
  it now reaches 57 MB after one 57 ms load, and every further tracer is free. The copy is released
  when the last resolver using it goes away, so a caller that wants it resident keeps one instance
  alive. No API change; the reproducer ships as `Tests/TestSupport/asnloadprobe`.

- **Public-IP discovery fails over between independent providers, concurrently.** The STUN server
  list previously held multiple Google hostnames that resolved to a single address, so it paid
  several DNS lookups for no IP-level redundancy, serially, with each unanswered lookup able to
  stall for 30 seconds. The list is now Google and Cloudflare on distinct networks, resolved
  concurrently. `stunGetPublicIPWithFallback` also validates its timeout before starting DNS
  resolution rather than after.

### Dependencies

- SwiftIP2ASN: the requirement remains `from: "0.4.1"`, which permits any 0.x at or above that.
  This release is tested against 0.5.1, which adds observable database freshness and conditional-GET
  refreshes. `Package.resolved` is deliberately not committed, and SwiftPM ignores a library's
  resolution when it is consumed as a dependency, so consumers resolve to the newest permitted
  version independently of what our CI pins. SwiftFTR never referenced `UltraCompactError`, so the
  breaking change in 0.5.0 does not reach us.

### Tooling

- Pull requests are gated on the DocC documentation build: broken doc links and documentation
  warnings fail CI instead of surfacing at release time.

0.16.0 — 2026-08-31
-------------------

A hop can now tell you what actually happened to it, rather than leaving you to infer it from
which fields came back empty. That closes a gap 0.15.0 opened: transient send-pressure retry
could still lose a whole trace when its budget ran out, and now it loses one hop instead.

### Hops report an outcome

`HopOutcome` on `TraceHop`, `ClassifiedHop` and `StreamingHop` names the four things that can
happen at a hop: the probe never left the host (with its `errno`), it was sent and nothing came
back, a router reported it undeliverable (with the ICMP code), or it drew a normal reply.

Two distinctions were previously unrecoverable:

- **A router that forwarded your probe and a router that refused to route it produced identical
  hops** — same address, same round-trip time, same `reachedDestination: false`. The ICMP code
  explaining the refusal was parsed and then discarded.
- **A probe we never sent looked exactly like a probe the network ignored.** Both render as
  `* * *`.

`ICMPUnreachableReason` names the IPv4 Destination Unreachable codes, with a `displayName` and an
`isAdministrative` flag, so a firewall dropping traffic deliberately reads differently from a
network that could not deliver it. `HopOutcome.unreachableReason` parses the code.

### A probe that never left no longer fails the trace

When transient send pressure keeps a probe off the wire past the retry budget, that TTL is now
reported as `.notSent(errno:)` and the trace continues. You lose one hop of a topology instead of
the topology.

Two guards keep this from hiding real failures. A burst where **no** probe reached the wire still
throws, because a result full of holes would claim we measured something when we measured nothing.
Every **non-transient** errno still aborts on the first attempt, so `EHOSTUNREACH`, `ENETDOWN`,
`ENETUNREACH` and `EACCES` arrive exactly as promptly as before.

The streaming API emits unsent hops immediately rather than at the deadline, since a failed send is
known at once.

### CLI

`swift-ftr --json` gains `outcome` on each hop, plus `unreachable_reason` where one applies. Both
are additive; every existing key keeps its name and meaning.

### Compatibility

Additive throughout. The hop types keep `ipAddress`/`ip`, `rtt` and `reachedDestination`, and keep
their previous initializers, which infer an outcome from the fields they have. Existing call sites
compile and behave unchanged.

0.15.0 — 2026-08-31
-------------------

This release makes traceroute survive two conditions that previously destroyed a measurement:
momentary send-buffer pressure, and a system resolver that stops answering. Both were found in
downstream production telemetry rather than in testing.

### Traces no longer fail on transient send pressure

Probe sockets are non-blocking and a trace pushes every hop's probe out in one burst, so a single
`sendto` returning `EAGAIN`/`EWOULDBLOCK`/`ENOBUFS` — the kernel saying "no room right now" — used
to fail the entire traceroute with `TracerouteError.sendFailed`. This was the most common traceroute
failure observed in the field.

Those three errnos are now retried: `poll(POLLOUT)` for socket-buffer pressure, and a 1 ms sleep for
`ENOBUFS`, which reports the interface output queue and leaves the socket reporting itself writable.
The budget is 250 ms shared across the whole burst rather than per probe, so the default 1 s receive
window is not at risk. Ping applies the same retry with a 50 ms per-send budget, so transient
pressure no longer silently drops a packet from the sample.

**Every other errno still fails on the first attempt with no added latency.** Callers that map
`EHOSTUNREACH`, `ENETDOWN`, `ENETUNREACH` and `EACCES` to offline or permission states see them
exactly as promptly as before. When the retry budget is exhausted, the same `sendFailed(errno:)` is
thrown as in 0.14.

### `traceClassified()` is now bounded and cancellable

`traceClassified()` completes, or throws, within a budget derived from its own configuration, and
honors task cancellation during enrichment as it already did during the probe phase. A cancelled
classified trace now returns in about 0.1s, where it previously returned only when a slot on the
shared blocking-I/O executor happened to free.

The enrichment phase could previously run far past any caller watchdog while ignoring cancellation.
`getaddrinfo` (once per STUN hostname, walked serially) and `getnameinfo` (once per hop) have no
timeout of their own and stall 30 seconds against a resolver that drops queries silently, so
public-IP discovery alone could consume 90 seconds before a single hostname lookup began.

### Reverse DNS now degrades rather than stalling — read this if you rely on hostnames

**This is the one change that can take something away.** Reverse DNS gives up after
`rdnsLookupTimeout` (default 5s), and two consecutive stalled lookups suppress further attempts
until the cache is cleared, which callers already do on a network change. Hops whose lookup does not
finish in time report numerically.

Previously a slow-but-working resolver would eventually return a hostname — after up to 30 seconds.
**On genuinely slow links, hostnames that used to appear may now be absent.** If you see fewer
hostnames after upgrading, raise `SwiftFTRConfig.rdnsLookupTimeout`; the budget bounds the
reverse-DNS phase as a whole rather than being paid per hop, because lookups run concurrently, so
raising it costs one wall-clock wait and not one per hop.

Public-IP discovery degrades the same way: classification proceeds without a public address when
discovery exceeds its budget.

### New public API

- `SwiftFTRConfig.rdnsLookupTimeout` and `SwiftFTRConfig.publicIPDiscoveryTimeout` set the
  enrichment budgets. Both are optional and fall back to the defaults when absent or invalid,
  matching the existing `rdnsCacheTTL` / `rdnsCacheSize` pattern.
- `SwiftFTRConfig.defaultRDNSLookupTimeout` (5s) and `SwiftFTRConfig.defaultPublicIPDiscoveryTimeout`
  (6s) expose those defaults, so callers can adjust relative to them.
- `TraceClassifier.classify(...)` gains a defaulted `publicIPDiscoveryTimeout` parameter for callers
  that reach discovery without a config in hand.

All additions are additive and defaulted; existing call sites compile unchanged.

### Known limitation

A blocking syscall that has already started still occupies its executor slot until it returns — up
to 30 seconds for a stalled resolver. The calling trace is released; the slot is not. Removing this
requires not calling `getnameinfo` at all, which depends on discovering the effective system
resolver. Tracked in [ROADMAP.md](ROADMAP.md).

0.14.0 — 2026-07-22
-------------------

This release hardens SwiftFTR's network protocols and async lifecycle, preserves the exact endpoint
used by traceroute, adds IPv4/IPv6 UDP route binding, and removes numbered BSD-name guesses for
physical Wi-Fi/Ethernet roles. See
[Migrating to SwiftFTR 0.14](Sources/SwiftFTR/SwiftFTR.docc/MigratingTo014.md) for adopter-focused
examples and a checklist.

### Public API and compatibility

- `TraceResult.resolvedIP` reports the exact numeric address used for probing. Classified trace and
  multipath enrichment reuse that address instead of resolving the hostname a second time.
  [#29](https://github.com/Network-Weather/SwiftFTR/pull/29)
- `UDPProbeConfig` and `udpProbe(...)` accept an exact `interface` and family-matched `sourceIP`.
  Empty `Data` now sends a true zero-byte datagram rather than one NUL byte.
  [#34](https://github.com/Network-Weather/SwiftFTR/pull/34)
- `DNSError` adds `invalidTimeout` and `setsockoptFailed`. Exhaustive downstream switches must add
  both known cases. An ordinary `default` handles grouped errors; `@unknown default` does not stand
  in for currently known cases.
  [#43](https://github.com/Network-Weather/SwiftFTR/pull/43)
- Compatibility overloads retain the callable 0.13 initializer/function shapes for `TraceResult`,
  `UDPProbeConfig`, and `udpProbe`. The API compatibility diagnostic against v0.13.0 therefore
  reports only the two intentional `DNSError` additions.

### Behavior changes

- Invalid numeric, range, duration, and payload-size values for trace, streaming trace, ping,
  TCP/UDP, bufferbloat, and multipath operations are validated before network work. Nonthrowing
  configuration initializers retain values instead of trapping; throwing operation paths report
  `TracerouteError.invalidConfiguration`. Host resolution and route binding retain their existing
  API-specific error channels.
  [#32](https://github.com/Network-Weather/SwiftFTR/pull/32)
  [#33](https://github.com/Network-Weather/SwiftFTR/pull/33)
- `httpProbe` completes when response headers arrive and cancels the body transfer. `rtt` therefore
  measures through header receipt rather than full-body download. URLSession's `networkRTT` and
  `tcpHandshakeRTT` remain best-effort and may be `nil`. Only absolute HTTP/HTTPS URLs with a host
  and finite positive timeouts are accepted.
  [#37](https://github.com/Network-Weather/SwiftFTR/pull/37)
- `swift-ftr probe tcp` exits with a failure status when its structured result reports an
  unreachable target or route-binding error. Successful probes, including reachable closed ports,
  continue to exit successfully.
- Loaded bufferbloat tests reject effective interface or source-address binding because URLSession
  load traffic cannot be guaranteed to follow the bound ping route. Bound baseline-only runs remain
  available with `loadDuration: 0`.
  [#38](https://github.com/Network-Weather/SwiftFTR/pull/38)
- Multipath remains IPv4-only and rejects forced IPv6 or IPv6 source configurations before
  launching workers. Empty decoded topologies no longer trap during divergence analysis.
  [#29](https://github.com/Network-Weather/SwiftFTR/pull/29)
  [#40](https://github.com/Network-Weather/SwiftFTR/pull/40)
- `reverseDNS` returns `nil` when no PTR hostname exists instead of returning the numeric address.
  [#35](https://github.com/Network-Weather/SwiftFTR/pull/35)
- Classification handles IPv6 unique-local, link-local, loopback, unspecified and multicast
  scopes, IPv4-mapped IPv6, CGNAT, and VPN-local addresses consistently. Non-global addresses are
  not sent to ASN resolvers, and exact destination identity takes precedence over ASN heuristics.
  [#36](https://github.com/Network-Weather/SwiftFTR/pull/36)
- Physical interface type comes from macOS SystemConfiguration metadata. Unknown names are `.other`;
  callers must discover interfaces dynamically and must not infer Wi-Fi or Ethernet from a BSD-name
  prefix or numeric suffix.
  [#48](https://github.com/Network-Weather/SwiftFTR/pull/48)

### Cancellation, concurrency, and caching

- Ending a streaming trace or reacting to `networkChanged()` cancels its active socket, timers,
  producer, and retry work.
  [#27](https://github.com/Network-Weather/SwiftFTR/pull/27)
- Ping lifecycle cleanup is serialized; setup failures close sockets, sender tasks are joined, and
  cancellation is idempotent.
  [#30](https://github.com/Network-Weather/SwiftFTR/pull/30)
- TCP and UDP probes propagate task cancellation promptly instead of remaining alive until timeout.
  [#34](https://github.com/Network-Weather/SwiftFTR/pull/34)
  [#42](https://github.com/Network-Weather/SwiftFTR/pull/42)
- Bufferbloat and multipath work remains in the caller's structured task tree. Sibling work is
  canceled and joined on failure or cancellation.
  [#38](https://github.com/Network-Weather/SwiftFTR/pull/38)
  [#39](https://github.com/Network-Weather/SwiftFTR/pull/39)
- Selected legacy DNS, STUN/public-IP enrichment, ASN, and cached-rDNS blocking calls run on a
  Dispatch-backed queue capped at eight operations instead of Swift's cooperative executor. Once
  submitted, cancellation waits for a synchronous operation to finish; configured socket timeouts
  bound the calls that have them.
  [#41](https://github.com/Network-Weather/SwiftFTR/pull/41)
- Public-IP and rDNS cache generations prevent work started on an old network from repopulating
  cleared caches. Concurrent ASN misses are coalesced by resolver identity, address, and timeout.
  [#31](https://github.com/Network-Weather/SwiftFTR/pull/31)
  [#51](https://github.com/Network-Weather/SwiftFTR/pull/51)

### Protocol and parser hardening

- STUN sockets connect to the selected server, and responses must match the Binding Success type,
  declared length, magic cookie, transaction ID, and requested address family.
  [#25](https://github.com/Network-Weather/SwiftFTR/pull/25)
- DNS UDP responses must come from the selected resolver and match the transaction ID, response bit,
  opcode, truncation state, and response code. TXT queries use the same validated path. Truncated
  UDP replies are rejected; DNS-over-TCP fallback is not yet implemented.
  [#28](https://github.com/Network-Weather/SwiftFTR/pull/28)
- DNS validates timeouts and QNAME/PTR inputs before socket conversion. Compressed names and
  name-bearing RDATA are bounded to their records and reject invalid pointers, cycles, overlong
  expansion, and cross-record borrowing.
  [#43](https://github.com/Network-Weather/SwiftFTR/pull/43)
  [#45](https://github.com/Network-Weather/SwiftFTR/pull/45)
- ICMP error correlation validates the quoted IP protocol, header shape, Echo Request type/code,
  and IPv6 Next Header before matching identifiers and sequences.
  [#44](https://github.com/Network-Weather/SwiftFTR/pull/44)

### CLI changes

- `swift-ftr --version` reports the same release version embedded in trace JSON output.
- `swift-ftr ping` uses `-i` for interval and `-I` for interface; long options are unchanged.
  [#46](https://github.com/Network-Weather/SwiftFTR/pull/46)
- Trace JSON honors `--no-rdns` and avoids all reverse lookups when it is present.
  [#47](https://github.com/Network-Weather/SwiftFTR/pull/47)
- `swift-ftr interfaces` shows active interfaces by default; `--include-inactive` includes down
  interfaces.
  [#49](https://github.com/Network-Weather/SwiftFTR/pull/49)

### Routing contracts

- Interface names represent the caller's exact OS-discovered selection. Binding applies only to an
  API's documented probe sockets. Hostname resolution, system rDNS, DNS-whoami fallback, Team Cymru
  ASN queries, and URLSession HTTP traffic remain system-routed.
- `getPublicIPs()` is uncached, dual-stack, and STUN-only. `SwiftFTRConfig.publicIP` applies to
  classified trace and multipath enrichment, not standalone public-IP calls.
- Public HTTP/HTTPS probes do not expose production interface or source-address binding.

[#50](https://github.com/Network-Weather/SwiftFTR/pull/50)

### Dependencies

- The SwiftIP2ASN floor is now 0.4.1, adding self-healing disk cache behavior, cache-poisoning
  prevention, robust missing-file refresh, and the July 2026 dual-stack database.

### Development and release tooling

- CI separates deterministic offline checks from opt-in live-network tests and validates
  documentation commands.
  [#26](https://github.com/Network-Weather/SwiftFTR/pull/26)
- UDP loopback tests have bounded waits and deterministic cancellation cleanup; production behavior
  is unchanged.
  [#52](https://github.com/Network-Weather/SwiftFTR/pull/52)
- Address-copy helpers explicitly discard `memcpy` return values so Swift 6.3 builds remain
  warning-free.
- The security policy lists the 0.14.x release line as supported.
- The release workflow uses current Node 24 action generations, requires an existing annotated
  version tag with a matching CLI version, and emits one explicitly named CycloneDX SBOM instead of
  allowing the SBOM action to upload a duplicate asset.
- An internal `NWConnection` HTTPS spike validates exact-interface IPv4/IPv6 TLS, SNI, default
  trust, Host, User-Agent, bounded headers, and cancellation. It is dormant, not wired into
  `httpProbe`, and is not production API. The production roadmap retains URLSession for
  unconstrained probes and forbids silent route fallback.
  [#53](https://github.com/Network-Weather/SwiftFTR/pull/53)

0.13.0 — 2026-05-28
-------------------

**Full IPv6 feature parity.** Every diagnostic surface — `ping()`, `trace()`, `traceClassified()`, `traceStream()`, `tcpProbe()`, `udpProbe()`, STUN-based public-IP discovery — now accepts IPv6 literals and IPv6-resolving hostnames through the same entry points as their IPv4 counterparts. Family is auto-detected from the resolved address; opt-in `PreferredFamily` forces a specific family per operation. v6 hops in classified traces carry full ASN annotations via `swift-ip2asn` 0.4.0. v4 literals on v6-only NAT64 networks "just work" via system-level synthesis.

### New public API (additive; no source breakage)

- `public enum PreferredFamily { case v4, v6, auto }` — opt-in family preference.
- `PingConfig.preferredFamily` and `SwiftFTRConfig.preferredFamily` — both default `.auto`.
- `TCPProbeConfig.preferredFamily` and `UDPProbeConfig.preferredFamily` — same.
- `public struct PublicIPs { let v4: String?; let v6: String? }` with `any: String?` accessor (v6-preferred).
- `public func getPublicIPs(stunTimeout:interface:sourceIP:enableLogging:) async -> PublicIPs` — runs v4 and v6 STUN sweeps in parallel via `async let`. Never throws.
- `STUNPublicIP.family: Int32` — distinguishes v4 vs v6 results without string parsing. Defaults to `AF_INET` for back-compat.
- `stunGetPublicIPv6` / `stunGetPublicIPv6WithFallback` — single-family v6 entry points; existing v4 entry points unchanged.
- `public struct ResolvedHost` — exposed so it can flow through library internals; useful for callers building atop the low-level helpers.

### Behavior changes (no source breakage)

- **`PingResponse.ttl`** now carries the IPv6 hop limit for v6 replies (same field, same units 1–255). Doc-comment updated to describe the dual meaning. Same shape, no new field added.
- **Canonical-form contract**: every emitted address (`PingResult.resolvedIP`, `TraceHop.ipAddress`, `STUNPublicIP.ip`, `ParsedICMP.sourceAddress`) is in `inet_ntop` canonical form. Round-tripping `String → resolve → String` is stable. Link-local addresses keep their `%<ifname>` zone suffix via `if_indextoname` — downstream consumers use these strings as dictionary keys, and consistency matters.
- **`interface: "en0"`** binds v6 sockets via `IPV6_BOUND_IF` (mirrors v4 `IP_BOUND_IF`). Same `interface` field as before.
- **`sourceIP`** auto-routes to the matching family's bind path for `getPublicIPs` (v6 source-IP doesn't try to bind a v4 socket and vice versa).
- **`.auto` mode + v4 literal** now goes through `getaddrinfo(AI_V4MAPPED | AI_ADDRCONFIG)` rather than the `inet_pton` fast path. On dual-stack hosts behavior is unchanged; on v6-only NAT64 networks macOS synthesizes a v6 mapping per RFC 6147 and the trace/probe completes transparently. Matches [Apple's IPv6 guidance](https://developer.apple.com/library/archive/documentation/NetworkingInternetWeb/Conceptual/NetworkingOverview/SupportingIPv6DNS64NAT64/SupportingIPv6DNS64NAT64.html). Force modes (`.v4` / `.v6`) keep the `inet_pton` fast path.

### Implementation highlights

- **ICMPv6 codec** in `ICMP.swift`: `makeICMPv6EchoRequest`, `parseICMPv6Message`. Kernel computes the ICMPv6 checksum (it needs the IPv6 pseudo-header). Embedded IPv6 + ICMPv6 packet parsing for Time Exceeded / Destination Unreachable.
- **Sockets**: `AF_INET6 / SOCK_DGRAM / IPPROTO_ICMPV6` with `IPV6_UNICAST_HOPS` and `IPV6_RECVHOPLIMIT` (cmsg-delivered hop limit). No root or special entitlements required.
- **STUN v6**: `XOR-MAPPED-ADDRESS` Family `0x02` parsing per RFC 5389 §15.2 — bytes 4..15 un-XOR against the 12-byte transaction ID.
- **v6 ASN labels**: `CymruDNSResolver` now queries `origin6.asn.cymru.com` with the IPv6 nibble-reverse form (new `reverseIPv6Nibbles` helper in `Utils.swift`). `LocalASNResolver` transparent for v6 via `swift-ip2asn` 0.4.0's dual-stack `UltraCompactDatabase.lookup`.
- **Shared infrastructure** in `Hostname.swift`: `resolveHost(host:prefer:) -> ResolvedHost` is the single resolver across ping/trace/probes/STUN; `bindSourceIP(sockfd:family:sourceIP:)` and `bindInterface(sockfd:family:ifIndex:)` are the single bind helpers, used everywhere. `Traceroute`'s `bindTraceInterface` / `bindTraceSourceIP` are thin wrappers translating string errors to typed `TracerouteError` cases.

### Bug fixes

- **`VPNContext.vpnLocalIPs` is finally populated**. Pre-existing bug: `vpnLocalIPs: Set<String>` has been declared since the initial implementation but was always returned as an empty set. `VPNContext.forInterface(_:)` now walks `getifaddrs` and collects every v4 and v6 address bound to any detected VPN interface (`utun*`, `ipsec*`, `ppp*`, `tun*`, `tap*`, `wg*`, `gpd*`, `ztun*`). v6 link-local addresses keep their `%zone` suffix so set entries match what the classifier sees from a parsed hop.

### Tooling

- **`icmpv6fuzz`** — new defense-in-depth fuzz target for the v6 parsers. Feeds random buffers (sized 0..4096 bytes) to `parseICMPv6Message` and `swiftftrParseV6PingMessage`; plants the expected identifier at canonical offsets every ~16 iterations so post-identifier-match code paths get exercised. 500K iterations, zero crashes. `ITER=500000 swift run -c release icmpv6fuzz`.
- **`icmpv6probe`**, **`ip2asnv6probe`**, **`traceroute6probe`** — diagnostic spike executables that empirically validated Darwin's `SOCK_DGRAM IPPROTO_ICMPV6` behavior, swift-ip2asn 0.4.0's v6 lookups, and real-world ICMPv6 Time Exceeded delivery. Ship in the repo as reproducible diagnostics.

### Dependencies

- `swift-ip2asn` floor bumped from `0.3.1` to `0.4.0` — adds dual-stack `UltraCompactDatabase.lookup` accepting both v4 and v6 strings transparently.

### Documentation

- New [`docs/IPV6.md`](docs/IPV6.md) — architectural contracts (canonical form, link-local scope, single dest-string entry, family-agnostic errors), CI/CD considerations, env vars (`SKIP_NETWORK_TESTS`, `SKIP_IPV6_TESTS`, `FORCE_IPV6_TESTS`), known limitations.
- `README.md` updated for dual-stack support and the new public API.

### Testing

- `IPv6Reachability` helper gates network-gated v6 tests on actual routable v6 connectivity — skips cleanly on v4-only CI runners. GitHub-hosted macOS runners notably lack public v6, so the v6 integration tests skip there.
- All **168** unit tests pass with `PTR_SKIP_STUN=1 SKIP_NETWORK_TESTS=1 swift test`.

0.12.4 — 2026-05-27
-------------------
### Bug Fixes

**Fix false packet-loss reports from `ping()` under realistic scheduler jitter**
- The `PingOperation` overall timer used `(count - 1) * interval + timeout`, which assumed every `Task.sleep(interval)` returned exactly on time. On Darwin, `Task.sleep` only guarantees a lower bound and routinely oversleeps by 1–10 ms, so the budget silently slipped — for the last few percent of sequences in long runs the kernel timer fired before their replies arrived, marking them as timeouts indistinguishable from real loss.
- Repro: `ping 1.1.1.1 -c 500 -i 0.01 -t 0.3` reported ~5.8% loss while system `/sbin/ping` reported 0%, with the timeouts clustered at the trailing sequences (472–500). Worse at higher `count`/shorter `interval`.
- Fix: the operation timer is now anchored to the actual `sendto` wall-clock — armed initially at `now + timeout`, re-armed on each successful send to `(send-time + config.timeout)`. The most recent send always wins, so the final ping gets a full `timeout` budget regardless of accumulated `Task.sleep` drift.
- A defensive safety-net upper bound is kept as a backstop against pathological hangs.

**Fix incorrect `ttl` field in `PingResponse`**
- `parsePingMessage` read `bytes[icmpOffset + 8]`, which lands inside the synthetic ICMP payload (`'a'` = 0x61 = 97) rather than at byte 8 of the IPv4 header where TTL actually lives (RFC 791 §3.1). Every reply reported `ttl == 97`.
- Fix: read `bytes[8]` when the IP header is present in the buffer; report `nil` when the kernel stripped the IP header (the typical Darwin `SOCK_DGRAM` ICMP path).

**Fix RTT inflation from queue-dispatch latency**
- `sendTime` was captured in the `Task.detached` send loop before the `queue.async` block ran the actual `sendto`. Any time spent in the serial queue processing prior read events was charged against RTT.
- Fix: capture `sendTime` on the serial queue immediately before `sendto`.

**Report actual sends in `PingStatistics.sent`**
- `stats.sent` used `config.count` rather than the number of sends that actually went out. Local send failures (e.g. `ENOBUFS`) silently inflated the loss percentage.
- Fix: use `sentTimes.count`. When all sends succeed this is identical to `config.count`.

### Dependency Update
- Bump `swift-ip2asn` floor to 0.3.1 (was 0.3.0). Picks up the latest bundled IP-to-ASN database.

### Note
The 0.12.3 CHANGELOG entry shipped without a corresponding `Version.swift` bump; 0.12.4 brings the constant back into sync.

0.12.3 — 2026-04-03
-------------------
### Bug Fix

**Fix wrong public IP on cellular/CGNAT networks**
- Increased STUN timeout from 0.8s to 2.0s per server. The previous timeout was too tight for cellular networks where UDP round-trip takes 200-500ms with packet loss, causing STUN to fail and fall through to the DNS fallback.
- The DNS whoami fallback (`whoami.ds.akahelp.net` TXT query) returns the IP visible to the recursive DNS resolver, not the actual exit IP. On carrier networks with CGNAT (e.g., T-Mobile), DNS traffic exits through a different NAT pool than HTTP/STUN traffic, returning a wrong IP (e.g., 172.32.0.x instead of 172.56.x.x). Added documentation warning. Callers should prefer STUN or HTTP-based discovery.
- DNS fallback timeout increased from 2.0s to 3.0s.

0.12.2 — 2026-03-12
-------------------
### Dependency Update

**Bump swift-ip2asn to 0.3.0**
- Improved robustness against crashes when the `ip2asn.ultra` database file is missing
- Updated bundled IP-to-ASN database

0.12.1 — 2026-02-13
-------------------
### Bug Fix

**Fix actor deadlock in `TraceClassifier.classify()` when `publicIP` is nil**
- `classify()` called `getPublicIPv4()` synchronously, blocking STUN/DNS socket I/O on the cooperative thread pool
- When called from actor-isolated `traceClassified()`, this starved the executor and caused deadlock under concurrent load (99 hang events + 101 timeouts across 9 hosts in 30 days)
- Wrapped the call in `runDetachedBlockingIO()` to offload blocking I/O to a detached task, matching the pattern already used by `discoverPublicIP()`

0.12.0 — 2026-02-10
-------------------
### Non-Blocking I/O Modernization

**Traceroute I/O: poll(2) replaced with DispatchSourceRead**
- `TraceReceiveOperation` and `StreamingTraceReceiveOperation` now use kqueue-backed `DispatchSourceRead` for ICMP socket readiness, replacing the legacy `poll(2)` busy loop
- `DispatchSourceTimer` replaces manual deadline arithmetic for both the overall timeout and the streaming retry timer
- Eliminates thread-blocking: the cooperative thread pool is never stalled waiting for socket data
- Completes the I/O modernization started in v0.11.2 (TCP/UDP probes) and v0.8.0 (ping), bringing all socket-based operations to event-driven I/O

### Concurrency Bug Fixes

**Data race elimination in trace operations**
- `TraceReceiveOperation.cancel()` now sets the finished flag under lock and dispatches source cleanup to the serial queue, preventing races between cancellation (any thread) and `handleRead()`/`setupSources()` (serial queue)
- Same fix applied to `StreamingTraceReceiveOperation.cancel()`
- `finish()` in both operations simplified to only run on the serial queue — `hops`, `reachedTTL`, and `receivedTTLs` no longer need lock-protected copies since they're only mutated on that same queue
- `setupSources()` now guards against setup after `cancel()` has already completed, preventing leaked DispatchSources that would hold strong references to the operation

**HTTPProbe delegate thread safety**
- `NoRedirectDelegate` and `MetricsDelegate` now protect `taskMetrics` with `NSLock`, eliminating a theoretical data race between URLSession's internal queue and the caller's `extractTimingMetrics()` read

### Config Validation

- `SwiftFTRConfig.init()`: precondition that `maxHops` is 1...255, `maxWaitMs` is positive, `payloadSize` is non-negative
- `StreamingTraceConfig.init()`: precondition that `maxHops` is 1...255, `probeTimeout` is positive
- Prevents runtime crashes from `1...0` range construction when `maxHops == 0`

### Compatibility
- No breaking changes to public APIs
- All 157 tests passing
- Requires macOS 13+, Swift 6.1+

0.11.5 — 2026-02-10
-------------------
### IPv6 DNS Transport Support

**Dual-Stack DNS Queries**
- All DNS query functions (`performDNSQueryInternal`, `DNSClient.queryTXTOnce`) now support both IPv4 and IPv6 DNS servers
- Socket creation, interface binding, sendto/recvfrom all branch on detected address family
- Link-local IPv6 servers (e.g. `fe80::1%en0`) fully supported with `sin6_scope_id` from `%zone` suffix
- Uses `IPV6_BOUND_IF` / `IPPROTO_IPV6` for IPv6 interface binding (vs `IP_BOUND_IF` / `IPPROTO_IP` for IPv4)
- Source IP binding validates that source and server address families match

**New APIs**
- `DNSQueries.reverseIPv6(ip:server:timeout:interface:sourceIP:)` — PTR lookup via `ip6.arpa`
- `reverseIPv6(ip:server:...)` — standalone free function matching the existing `reverseDNS()` pattern
- `_formatReverseDNS()` now handles IPv6 (expands via `inet_pton`, reverses nibbles, appends `.ip6.arpa`)
- `reverseDNS()` in Utils.swift now resolves both IPv4 and IPv6 addresses via `getnameinfo`

**New Utilities**
- `detectAddressFamily()` — returns `AF_INET`, `AF_INET6`, or `-1`; strips `%zone` suffixes
- `parseIPv6Scoped()` — extracts bare IP and numeric scope ID from link-local addresses

**Why This Matters**
- iPhone tethering on IPv6-only / NAT64 networks provides link-local IPv6 DNS servers
- Without this change, all DNS queries fail with `sendFailed` because sockets were hardcoded to `AF_INET`
- Default DNS server remains `8.8.8.8` — callers opt in to IPv6 by passing an IPv6 server address

**Testing**
- 4 new offline unit tests: `testFormatReverseDNSIPv6`, `testDetectAddressFamily`, `testParseIPv6Scoped`, existing IPv4 tests unbroken
- Live-verified all query types (A, AAAA, TXT, PTR, PTR6, NS) through `fe80::28d5:b1ff:fe4d:3564%en0`

0.11.4 — 2026-02-02
-------------------
### Bug Fixes

**Fixed URLSession Memory Leak in HTTP Probe**
- `httpProbe()` was leaking `URLSession` objects due to missing invalidation
- Sessions with delegates create retain cycles if not explicitly invalidated
- Added `defer { session.finishTasksAndInvalidate() }` to both redirect and metrics code paths
- Fixes leak of `NSURLSessionConfiguration`, `SecCertificate`, and related CFNetwork objects

0.11.3 — 2025-12-27
-------------------
### Resilient Public IP Discovery

**Multi-Server STUN Fallback**
- Public IP discovery now tries multiple STUN servers in sequence for resilience
- Server list: Google (primary + backup) and Cloudflare on different ports
- Improves success rate in restrictive network environments

**DNS-Based Fallback via Akamai whoami**
- NEW: If all STUN servers fail, falls back to DNS TXT query to `whoami.ds.akahelp.net`
- DNS queries work in captive portal environments where STUN/UDP may be blocked
- Parses the `ip` field from Akamai's response to extract public IPv4

**Unified `getPublicIPv4()` Function**
- Tiered discovery: STUN (fast, ~10-50ms) → DNS (reliable, ~50-100ms)
- Both `Segmentation.swift` and `Traceroute.swift` now use the unified approach
- New error type `PublicIPError` provides details when all methods fail

**Why This Matters**
- Hotel/corporate networks often block non-standard UDP ports (STUN)
- Captive portals must allow DNS for the portal itself to function
- This change significantly improves public IP detection in edge cases

0.11.2 — 2025-12-04
-------------------
### Multi-Protocol Probing Enhancements

**Modernized I/O Architecture**
- TCP and UDP probes now use `DispatchSource` for non-blocking async I/O
- Replaced blocking `select()` loops with event-driven `DispatchSourceWrite`/`DispatchSourceRead`
- Uses `DispatchSourceTimer` for precise timeouts
- Monotonic clock (`mach_absolute_time()`) for accurate RTT measurement
- Follows the same pattern as the v0.8.0 ping refactor (kqueue/epoll via libdispatch)

**TCP Probe: Connection State Visibility**
- NEW: `TCPConnectionState` enum with four distinct states:
  - `.open` — Port is listening (SYN-ACK received)
  - `.closed` — Port is closed (RST received, host is up)
  - `.filtered` — No response (timeout, possibly firewalled)
  - `.error` — Other error (network unreachable, etc.)
- NEW: `connectionState` field in `TCPProbeResult`
- Distinguishes "host reachable with closed port" from "port is open"
- Matches nmap-style port state terminology

**CLI Probe Subcommand**
- NEW: `swift-ftr probe <protocol> <args>` with four sub-subcommands:
  - `swift-ftr probe tcp <host> <port>` — TCP port reachability
  - `swift-ftr probe udp <host> <port>` — UDP port reachability
  - `swift-ftr probe http <url>` — HTTP/HTTPS server reachability
  - `swift-ftr probe dns <server> [query]` — DNS server reachability
- All commands support `--timeout`, `--json`, and protocol-specific options
- TCP probe shows port state in output (open/closed/filtered)
- Interface binding support (`-i/--interface`, `-s/--source`)

**Example Output**:
```bash
$ swift-ftr probe tcp 1.1.1.1 53
TCP probe to 1.1.1.1:53
  Resolved IP: 1.1.1.1
  Status: ✓ Reachable
  Port State: open (SYN-ACK)
  RTT: 12.216 ms

$ swift-ftr probe tcp 127.0.0.1 9999
TCP probe to 127.0.0.1:9999
  Resolved IP: 127.0.0.1
  Status: ✓ Reachable
  Port State: closed (RST)
  RTT: 0.251 ms
```

### Technical Details
- `TCPProbeOperation` class manages socket lifecycle with DispatchSource
- `UDPProbeOperation` class handles connected UDP socket with read events
- Both use `CheckedContinuation` to bridge DispatchSource callbacks to async/await
- Serial `DispatchQueue` per operation ensures thread-safe event handling
- Proper socket cleanup in `finish()` method (sources cancelled, socket closed)

### Compatibility
- No breaking changes to existing probe APIs
- `TCPProbeResult` gains new `connectionState` field (additive)
- All 19 probe tests passing
- Works on macOS 13+ without sudo/root privileges

0.11.1 — 2025-12-04
-------------------
### VPN Classification Improvements

**VPN-Aware Hop Classification**
- When tracing through a VPN interface (utun, ipsec, ppp, etc.), hops are now properly classified:
  - Private/CGNAT IPs (100.64.x, 192.168.x, 10.x) → `VPN` (tunnel infrastructure)
  - Public IPs → `TRANSIT` (exit node's upstream network)
  - Destination → `DESTINATION`
- Fixes misclassification of VPN exit node's ISP as "ISP" (it's transit from our perspective)

**Example VPN Trace Classification**:
```
TTL 1: 100.120.205.29 (vpn-peer.ts.net)        → VPN      (CGNAT = tunnel)
TTL 2: 192.168.1.1 (exit-router.local)         → VPN      (private = tunnel)
TTL 3: 157.131.132.109 (isp.sonic.net)         → TRANSIT  (exit's upstream)
TTL 4: 1.1.1.1 (one.one.one.one)               → DESTINATION
```

### Testing
- 18 classification tests (9 VPN-specific + 9 standard)
- New tests: full path classification, ISP internal routing, public IP without ASN

### Internal
- Simplified VPN classification logic (removed hostname-based detection)
- Moved `VPN_CLASSIFICATION_PROPOSAL.md` to `docs/development/`

0.11.0 — 2025-12-03
-------------------
### Major Features

**Streaming Traceroute API**
- NEW: `traceStream(to:config:)` returns `AsyncThrowingStream<StreamingHop, Error>` for real-time hop updates
- NEW: `StreamingHop` struct with TTL, IP address, RTT, and destination flag
- NEW: `StreamingTraceConfig` with probe timeout, retry threshold, and timeout placeholder options
- Hops emitted in **arrival order** (as ICMP responses arrive), not sorted by TTL
- Automatic retry: Re-probes unresponsive TTLs after configurable threshold (default 4s)
- Smart filtering: Hops beyond destination TTL are not emitted
- Accurate RTT timing from `sendto()` using monotonic clock

**CLI Stream Subcommand**
- NEW: `swift-ftr stream <host>` for real-time traceroute display
- Shows hops as they arrive with immediate feedback
- Sorted summary table after trace completes
- Options: `-m/--max-hops`, `-t/--timeout`, `--retry-after`, `--no-retry`

**Usage Example**:
```swift
let tracer = SwiftFTR()

// Stream hops as they arrive
for try await hop in tracer.traceStream(to: "1.1.1.1") {
    if let ip = hop.ipAddress, let rtt = hop.rtt {
        print("TTL \(hop.ttl): \(ip) - \(String(format: "%.1f", rtt * 1000))ms")
    } else {
        print("TTL \(hop.ttl): *")
    }
    if hop.reachedDestination {
        print("  <-- destination reached")
    }
}

// With custom config
let config = StreamingTraceConfig(
    probeTimeout: 15.0,    // Total timeout
    retryAfter: 5.0,       // Retry unresponsive TTLs after 5s
    emitTimeouts: true,    // Emit timeout placeholders
    maxHops: 30
)
for try await hop in tracer.traceStream(to: "example.com", config: config) { ... }
```

### Testing
- 19 new tests for streaming API covering types, emission behavior, RTT timing, cancellation, and error handling
- Disabled flaky `ActorSchedulingTests` timing test (unrelated to streaming API)

### Compatibility
- No breaking changes to existing APIs
- `traceStream()` is `nonisolated` - can be called from any context
- Existing `trace()` and `traceClassified()` APIs unchanged

0.10.0 — 2025-12-01
-------------------
### Major Features

**VPN-Aware Trace Classification**
- NEW: VPN interface detection and classification for accurate path analysis
- NEW: `HopCategory.vpn` for all hops through a VPN tunnel
- NEW: `VPNContext` struct for passing VPN state to classification
- NEW: Automatic VPN context detection from interface name (utun*, ipsec*, ppp*, wg*, gpd*, ztun*)

**Network Interface Discovery**
- NEW: `NetworkInterfaceDiscovery` actor for enumerating system network interfaces
- NEW: `NetworkInterface` struct with type, addresses, MTU, and status
- NEW: `NetworkInterfaceSnapshot` with filtered views (physical, VPN, active)
- NEW: `InterfaceType` enum: wifi, ethernet, vpnTunnel, vpnIPSec, vpnPPP, bridge, loopback, other
- NEW: CLI `swift-ftr interfaces` subcommand with `--json`, `--vpn-only`, `--physical-only` options

**Classification Improvements**
- CGNAT IPs (100.64.0.0/10) classified as VPN when tracing through VPN interface
- All private IPs after VPN hops classified as VPN (exit node LAN is part of VPN solution)
- Tailscale hostnames (.ts.net) always classified as VPN
- Simple category model: VPN segment covers everything until traffic exits to the public internet

**Use Cases**
- WFH diagnostics: Check BOTH VPN path AND direct residential path
- Multi-interface monitoring: Enumerate WiFi, Ethernet, and VPN interfaces separately
- Tailscale exit node tracing: Correctly identify VPN hops vs ISP CGNAT

**Usage Example**:
```swift
let tracer = SwiftFTR()

// Discover available interfaces
let snapshot = await tracer.discoverInterfaces()
for iface in snapshot.vpnInterfaces {
  print("\(iface.name): \(iface.ipv4Addresses)")
}

// Trace with automatic VPN detection (uses config.interface)
let trace = try await tracer.traceClassified(to: "example.com")

// Or provide explicit VPN context
let vpnContext = VPNContext(traceInterface: "utun3", isVPNTrace: true, vpnLocalIPs: [])
let trace = try await tracer.traceClassified(to: "example.com", vpnContext: vpnContext)

// VPN hops include tunnel endpoint + exit node's local network
for hop in trace.hops where hop.category == .vpn {
  print("VPN: \(hop.hostname ?? hop.ip ?? "?")")
}
```

### Defaults
- CHANGED: Default `maxHops` increased from 30 to 40 (parallel probes make this essentially free)

### Testing
- 22 new tests for network interface discovery and classification
- 7 new tests for VPN-aware trace classification
- All 143 tests passing

### Compatibility
- No breaking changes to existing APIs
- New `vpnContext` parameter in `traceClassified()` is optional with default `nil`
- VPN context auto-detected when `SwiftFTRConfig.interface` is set to a VPN interface

0.9.0 — 2025-11-24
------------------
### Major Features

**Offline ASN Resolution**
- NEW: Local IP-to-ASN lookups via Swift-IP2ASN integration (no network required)
- Configurable via `SwiftFTRConfig(asnResolverStrategy:)`:
  - `.dns` (default): Team Cymru DNS WHOIS queries (backward compatible)
  - `.embedded`: Use bundled ~3.4MB database (ships with Swift-IP2ASN)
  - `.remote(bundledPath:url:)`: Download database with bundled fallback for mobile apps
  - `.hybrid(source:fallbackTimeout:)`: Local DB first, DNS fallback for missing IPs
- New `LocalASNResolver` actor with lazy loading and task deduplication
- New `HybridASNResolver` struct for best of both worlds
- `preloadASNDatabase()` API to eliminate first-lookup latency

**Performance Characteristics** (benchmarked on M1 Mac):
| Strategy | Load Time | Lookup (10 IPs) | Memory | Notes |
|----------|-----------|-----------------|--------|-------|
| `.dns` | N/A | 2.7ms cold | +1.4 MB | Network per query |
| `.embedded` | 51ms | 0.07ms | +30 MB | 40x faster lookups |
| `.hybrid` | 48ms | 0.05ms | +30 MB | Best coverage |
| `.remote` | 332ms (download) | 0.02ms | +30 MB | One-time download |

**Tradeoffs**:
- Local DB adds ~30MB memory but provides 40x faster lookups
- DNS misses some IPs (no Cymru record); local DB has 100% coverage
- For memory-constrained apps, use `.dns` (default)

**Usage Example**:
```swift
// Offline mode - fast, private, no network
let config = SwiftFTRConfig(asnResolverStrategy: .embedded)
let tracer = SwiftFTR(config: config)

// Hybrid mode - local DB with DNS fallback
let config = SwiftFTRConfig(asnResolverStrategy: .hybrid(.embedded, fallbackTimeout: 1.0))
let tracer = SwiftFTR(config: config)

// Mobile app - download database with bundled fallback
let bundlePath = Bundle.main.path(forResource: "ip2asn", ofType: "ultra")
let config = SwiftFTRConfig(asnResolverStrategy: .remote(bundledPath: bundlePath, url: nil))
let tracer = SwiftFTR(config: config)
await tracer.preloadASNDatabase() // Preload for instant lookups
```

### Dependencies
- Added Swift-IP2ASN v0.2.1 for local ASN database support

### Testing
- 10 new tests for LocalASNResolver and HybridASNResolver
- Tests cover embedded DB lookups, performance, preload, IP filtering, and config strategies
- Fixed flaky ActorSchedulingTests: changed from absolute timing thresholds to relative comparison (detached vs actor-bound) which is robust under parallel test execution
- All 122 tests passing (verified with 10 consecutive runs)

0.8.1 — 2025-11-24
------------------
### Performance Improvements

**Parallel ASN Resolution**
- `CymruDNSResolver.resolve()` now executes DNS queries in parallel with bounded concurrency (max 8)
- Two-phase resolution: parallel origin ASN lookups, then deduplicated AS name lookups
- **Performance**: 5-10x faster ASN resolution for typical traces (40s worst case → 5s)
- Uses actor-based semaphore for rate limiting to avoid overwhelming DNS servers
- Blocking DNS calls wrapped in `Task.detached` to prevent cooperative thread pool starvation

**Improved Reverse DNS Handling**
- `RDNSCache` now uses `runDetachedBlockingIO` for consistency with other blocking I/O patterns

### Documentation

**Cleanup**
- Consolidated AI assistant context files (AGENTS.md, GEMINI.md) into CLAUDE.md
- Removed obsolete planning documents
- Updated SECURITY.md with current supported versions (0.7.x, 0.8.x)

0.8.0 — 2025-11-09
------------------
### What's New

**Massive Ping Scalability**
- Refactored `ping()` to use event-driven I/O (kqueue/epoll) via `DispatchSource`
- Eliminated thread starvation issues when running many concurrent pings
- **Performance**: 35x throughput improvement (573 pings/sec vs 16 pings/sec in v0.7.0)
- **Efficiency**: Efficient resource usage (~17KB per ping) with zero thread starvation
- Zero external dependencies (uses `libdispatch` standard library)
- Fully thread-safe and robust against race conditions

**DNS Queries with Rich Metadata**
- Query DNS records with `tracer.dns.a()`, `tracer.dns.aaaa()`, `tracer.dns.reverseIPv4()`
- Get structured results with TTL, RTT (0.1ms precision), server, and timestamp
- Support for 11 record types: A, AAAA, PTR, TXT, MX, NS, CNAME, SOA, SRV, CAA, HTTPS
- Query your gateway for its hostname to detect network devices (UniFi, NETGEAR, cable modems)

**Example**:
```swift
let tracer = SwiftFTR()

// Get IPv4 addresses with metadata
let result = try await tracer.dns.a(hostname: "google.com")
print("RTT: \(result.rttMs)ms")
for record in result.records {
  if case .ipv4(let addr) = record.data {
    print("\(addr) (TTL: \(record.ttl)s)")
  }
}

// Reverse DNS your gateway
let ptr = try await tracer.dns.reverseIPv4(ip: "10.1.10.1")
// Might return: "Docsis-Gateway.hsd1.ca.comcast.net"

// Check mail servers
let mx = try await tracer.dns.query(name: "gmail.com", type: .mx)
for record in mx.records {
  if case .mx(let priority, let exchange) = record.data {
    print("Priority \(priority): \(exchange)")
  }
}

// Certificate authority authorization
let caa = try await tracer.dns.query(name: "google.com", type: .caa)
// Returns which CAs can issue certificates

// HTTP/3 service discovery
let https = try await tracer.dns.query(name: "cloudflare.com", type: .https)
// Returns ALPN protocols and connection hints
```

### Migration from 0.7.0

Since 0.7.1 was never shipped, this is the first DNS API for SwiftFTR.

### What You Get
- **No subprocesses**: Pure Swift DNS queries, no `Process()` or `/usr/bin/host` hacks
- **High precision**: 0.1ms RTT measurement using `mach_absolute_time()`
- **Full metadata**: TTL, timestamps, record priorities, not just bare IP strings
- **Modern records**: CAA for certificate authorities, HTTPS for HTTP/3 discovery
- **Type safety**: Structured `DNSRecordData` enum, not string parsing

0.7.0 — 2025-11-05
------------------
### Major Features
- **NEW**: Per-operation interface and source IP binding
  - Added `interface` and `sourceIP` parameters to `PingConfig`, `TCPProbeConfig`, `DNSProbeConfig`, and `BufferbloatConfig`
  - Operation-level config overrides global `SwiftFTRConfig` settings
  - Maximum flexibility for multi-interface monitoring (WiFi + Ethernet + VPN scenarios)
  - **Use case**: downstream hop monitoring can now bind pings to specific interface per-operation
  - **Benefits**: Eliminates 83% packet loss during interface transitions
  - **API**: `ping(to: "1.1.1.1", config: PingConfig(interface: "en14"))` - per-operation override
  - **Backward compatible**: nil values default to global SwiftFTRConfig settings

### Implementation Details
- **Ping**: `PingExecutor.applyBindings()` now reads operation-level config with fallback to global
- **TCP Probe**: Added interface/source IP binding after socket creation using `IP_BOUND_IF` and `bind()`
- **DNS Probe**: Added interface/source IP binding after socket creation for UDP DNS queries
- **Bufferbloat**: Passes interface/sourceIP through to underlying ping operations
- **Override semantics**: Operation config takes precedence, then global config, then system default
- **Platform support**: macOS uses `IP_BOUND_IF`, returns clear error on unsupported platforms

### Breaking Changes
- **BREAKING**: `ASNResolver` protocol is now async
  - `func resolve(ipv4Addrs:timeout:)` now requires `async throws`
  - All custom ASNResolver implementations must be updated
  - `TraceClassifier.classify()` is now async

### Performance Improvements
- **PERFORMANCE**: Multipath flow discovery now runs in parallel
  - Batched parallel execution using `withThrowingTaskGroup`
  - **5x speedup**: 10 flows complete in 1.20s vs 6.06s (sequential)
  - Maintains early stopping support with batch size of 5
  - 30% improvement in multipath performance tests (10.4s → 7.1s)

### Refactoring
- **MODERNIZED**: ASN cache converted to Swift 6 actor-based architecture
  - Replaced `_ASNMemoryCache` class+NSLock with actor
  - Eliminated `@unchecked Sendable` patterns
  - Compiler-enforced thread safety throughout ASN resolution pipeline
  - No performance impact (safety improvement only)

### Testing
- **ENHANCED**: Added concurrency bottleneck reproduction tests
  - Test suite to measure and verify concurrency improvements
  - Baseline metrics documented in `docs/development/Concurrency-Bottleneck-Baseline.md`

### Documentation
- Updated API reference with async signatures
- Updated examples for async ASNResolver implementations
- Documented concurrency modernization results

0.6.0 — 2025-10-14
------------------
### Major Features
- **NEW**: Multi-protocol probing for network reachability testing
  - TCP SYN probe: Tests TCP port reachability without full connection
  - UDP probe: Connected-socket approach detects ICMP Port Unreachable (no root required)
  - DNS probe: Direct DNS query testing to verify DNS server availability
  - HTTP/HTTPS probe: Web server reachability testing with any response code = success
  - All probes return structured results with RTT, error details, and response types

### Implementation Details
- **TCP Probe (`tcpProbe()`)**:
  - Non-blocking socket with `select()` for timeout handling
  - Returns success for both connection success AND RST (port reachable, connection refused)
  - Use case: Nodes that block ICMP but respond to TCP
- **UDP Probe (`udpProbe()`)**:
  - Uses connected UDP socket to receive ICMP errors via `errno`
  - No raw sockets required - works without sudo on macOS
  - Detects ICMP Port Unreachable (ECONNREFUSED) as positive signal
  - Comprehensive error handling: EAGAIN, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN
  - Use case: Testing if node processes UDP traffic
- **DNS Probe (`dnsProbe()`)**:
  - Manual DNS packet construction with proper encoding
  - Returns success for ANY response (NOERROR, NXDOMAIN, SERVFAIL)
  - Timeout on no response only
  - Use case: Testing if node acts as DNS server
- **HTTP/HTTPS Probe (`httpProbe()`)**:
  - URLSession-based with configurable timeout
  - Treats any HTTP response code (200, 404, 500) as success
  - SSL/TLS errors count as reachable (certificate invalid but server responds)
  - Use case: Web servers, proxies, gateways with web UI

### Testing
- Comprehensive test suite with Swift Testing framework (not XCTest)
- Network tests gated with `SKIP_NETWORK_TESTS` for CI/CD compatibility
- Tests organized into focused suites: TCPProbeTests, UDPProbeTests, DNSProbeTests, HTTPProbeTests
- Concurrency tests verify parallel probe execution
- All tests pass locally with real network targets

### Technical Details
- All probes use async/await patterns
- No blocking I/O - probes stay fully async
- Proper timeout handling with non-blocking sockets
- Structured error types with detailed messages
- All result types are `Codable` and `Sendable` (Swift 6 compliant)

### Use Cases
- **Multi-protocol node monitoring**: Discover which protocols each network node responds to
- **ICMP-blocking nodes**: Use TCP/UDP/HTTP probes when ICMP is filtered
- **Service-specific testing**: Test DNS servers, web servers, or custom UDP services
- **Gateway detection**: Probe gateway with HTTP to fingerprint vendor/model

### Compatibility
- No breaking changes to existing traceroute API
- All new features are additive (new probe functions)
- Swift 6.1 strict concurrency compliance maintained
- Works on macOS 13+ without sudo/root privileges

0.5.3 — 2025-10-04
------------------
### Bug Fixes
- **FIXED**: Ping operations now exit immediately when all responses received
  - Removed unconditional timeout sleep that delayed returns even when all packets arrived
  - Removed unnecessary +1s deadline buffer in receiver task
  - Significant performance improvement for multi-destination monitoring (e.g., hop-monitor)
  - PingParallelismTests completion spread: 2s → 63ms

### Code Quality
- Fixed linter warnings (line length, import ordering)
- Improved test code formatting

### Testing
- **ENHANCED**: Major test coverage improvements
  - Added comprehensive Bufferbloat test suite (16 structure tests, 2 integration tests)
  - Added STUN test suite (10 error handling tests, 5 network integration tests)
  - Coverage improvements: Bufferbloat 10.5% → 84.8% (+74.3%), STUN 61.5% → 63.3% (+1.8%)
  - Overall project coverage: 73.0% → 84.7% (+11.7%)
  - All network-dependent tests now conditional via `SKIP_NETWORK_TESTS` env var
  - CI skips network tests (fast, isolated), local runs include them (comprehensive)
  - Test count: 71 → 78 tests

### Documentation
- Added concurrent ping execution examples to DocC
- Updated README with parallel ping usage pattern
- Documented 6.4x speedup performance characteristics

0.5.2 — 2025-10-03
------------------
### Performance Improvements
- **FIXED**: `ping()` now runs in parallel, not serially
  - Changed `ping()` from actor-isolated to `nonisolated` method
  - Changed internal `PingExecutor` from actor to struct
  - **Performance**: 6.4x speedup for concurrent ping operations
  - Multiple concurrent `ping()` calls now execute truly in parallel
  - Before: 20 concurrent pings would take ~7.2s (serialized)
  - After: 20 concurrent pings take ~1.1s (parallel, 54ms spread)

### Testing
- Added `PingParallelismTests` demonstrating concurrent execution with high-RTT target
- Test: 20 concurrent pings to Tanzania (360ms RTT)
- Verifies completion spread <500ms for parallel operations
- All 45 tests passing

### Technical Details
- `PingExecutor` converted to struct (no mutable state, doesn't need actor isolation)
- Each ping operation creates its own socket for true independence
- `ResponseCollector` remains actor for thread-safe response handling
- No breaking changes to public API

0.5.1 — 2025-10-02
------------------
### Major Features
- **NEW**: Bufferbloat detection with RPM scoring
  - `testBufferbloat()` method with `BufferbloatConfig` and `BufferbloatResult`
  - Measures network responsiveness under saturating load
  - Detects latency spikes that impact video call quality (Zoom/Teams)
  - A-F grading based on latency increase under load
  - RPM (Round-trips Per Minute) scoring per IETF draft-ietf-ippm-responsiveness
  - Video call impact assessment (jitter and latency thresholds)
  - Supports upload, download, and bidirectional load testing
  - CLI: `swift-ftr bufferbloat` subcommand with configurable duration and load type

### Implementation Details
- **Efficient single-session ping architecture**
  - Uses PingExecutor's multi-ping capability (one socket + one Task per phase)
  - Baseline phase: measures idle latency (default 5s)
  - Load phase: parallel TCP streams while measuring latency (default 10s)
  - Load generation: URLSession with 4 parallel upload/download streams
- **Test duration:** ~15 seconds (5s baseline + 10s load by default)
- **Grading scale:** A (<25ms), B (25-75ms), C (75-150ms), D (150-300ms), F (>300ms)
- **RPM tiers:** Excellent (>6000), Good (1000-6000), Fair (300-1000), Poor (<300)

### CLI Updates
- Added `swift-ftr bufferbloat` subcommand
  - Options: `--target`, `--baseline`, `--load`, `--load-type`, `--streams`, `--no-rpm`, `--json`
  - Human-readable output with grade, latency increase, RPM score, video call impact
  - JSON output for programmatic analysis

### Documentation
- DocC documentation for all bufferbloat APIs
- Examples demonstrating WFH network troubleshooting
- Explains video conferencing sensitivity to bufferbloat

### Testing
- All 44 existing tests pass
- Real network validation with multiple configurations
- Tested with 2s-15s durations and various load types

### Compatibility
- No breaking changes to existing APIs
- All new features are additive (bufferbloat method)
- Swift 6.1 strict concurrency compliance maintained

0.5.0 — 2025-09-29
------------------
### Major Features
- **NEW**: Ping API for ICMP echo monitoring
  - `ping()` method with `PingConfig`, `PingResult`, and `PingStatistics`
  - Single ping, multiple pings, or continuous monitoring workflows
  - Configurable count, interval, timeout, and payload size
  - Statistics: min/avg/max RTT, packet loss, standard deviation, jitter
  - CLI: `swift-ftr ping <host>` subcommand with `--count`, `--interval`, `--timeout`, `--json`
- **NEW**: Multipath discovery (Dublin Traceroute-style ECMP enumeration)
  - `discoverPaths()` method with `MultipathConfig` and `NetworkTopology` result
  - ECMP path enumeration using ICMP ID field variations
  - Smart path deduplication for intermittent hop responders
  - Early stopping when no new unique paths found (configurable threshold)
  - Utility methods: `uniqueHops()`, `commonPrefix()`, `divergencePoint()`
  - CLI: `swift-ftr multipath <host>` subcommand with `--flows`, `--max-paths`, `--early-stop`, `--json`

### Improvements
- **ENHANCED**: Flow identifier control for reproducible traces
  - Optional `flowID` parameter in `trace()` and `traceClassified()` methods
  - Stable flow identifiers enable consistent path discovery
  - Used internally by multipath discovery for ECMP enumeration

### Technical Details
- ICMP-based multipath using ICMP ID field variation (16-bit space)
- Path deduplication via signature-based comparison of hop sequences
- `NetworkTopology` struct with `Codable` support for JSON export
- Comprehensive test suite: 44 tests across 12 suites
- Integration tests validate real network behavior with ECMP targets

### Known Limitations
- **ICMP multipath may discover fewer paths than UDP-based tools**
  - Many ECMP routers do not hash ICMP ID field for load balancing
  - UDP-based tools vary destination port (5-tuple hashing)
  - Testing: ICMP found 1 path to 8.8.8.8, UDP (dublin-traceroute) found 7 paths
  - Use case: ICMP accurately reflects ping diversity, UDP reflects TCP/UDP app diversity
  - **UDP multipath support planned for v0.5.5** (high priority, see ROADMAP.md)

### Documentation
- **ENHANCED**: Updated `docs/guides/EXAMPLES.md` with v0.5.0 features
  - 4 ping examples: basic, continuous monitoring, fast reachability, concurrent
  - 6 multipath examples: basic discovery, monitoring workflow, path analysis, ECMP detection
  - Key example: Extract unique hops from multipath for monitoring (downstream use case)
  - ICMP vs UDP limitation explanation with reference to ROADMAP
- **ENHANCED**: Updated `docs/development/ROADMAP.md`
  - Added v0.5.5 UDP-based multipath discovery section (high priority)
  - Documented ICMP limitations with real-world test results
  - Implementation plan for raw UDP socket support

### CLI Updates
- Added `swift-ftr ping <host>` subcommand
  - Options: `-c/--count`, `-i/--interval`, `-t/--timeout`, `--payload-size`, `--json`
  - Human-readable and JSON output formats
- Added `swift-ftr multipath <host>` subcommand
  - Options: `--flows`, `--max-paths`, `--early-stop`, `-m/--max-hops`, `-t/--timeout`, `--json`
  - Displays discovered paths, divergence point, unique path count

### Compatibility
- No breaking changes to existing traceroute API
- All new features are additive (ping and multipath methods)
- Swift 6.1 strict concurrency compliance maintained
- All 44 tests passing (15 multipath unit, 7 multipath integration, 22 ping)

0.4.0 — 2025-09-15
------------------
### Major Features
- **NEW**: Network interface selection support
  - Specify interface via `SwiftFTRConfig(interface:)` or CLI `-i/--interface`
  - Binds both ICMP and STUN sockets to selected interface
  - Early validation with detailed error messages
  - No silent fallbacks - explicit failure if interface unavailable
- **NEW**: Source IP binding capability
  - Specify source IP via `SwiftFTRConfig(sourceIP:)` or CLI `-s/--source`
  - Precise control when interface has multiple IPs
  - Works in conjunction with interface selection
  - Validates IP format and binding capability

### Improvements
- **ENHANCED**: Context-aware hop classification
  - Fixed private IP classification after public IPs
  - ISP internal routing (10.x.x.x) now correctly identified
  - Tracks first public hop and ASN context
  - Better handling of CGNAT and ISP infrastructure
- **ENHANCED**: Error reporting with OS-level details
  - All binding errors include errno values
  - Contextual error messages for troubleshooting
  - Interface validation errors provide suggestions
  - Source IP errors explain common causes

### Technical Details
- Uses `IP_BOUND_IF` socket option on macOS for interface binding
- Uses `bind()` system call for source IP selection
- Interface names converted via `if_nametoindex()`
- Both ICMP and STUN sockets honor interface/IP selection

### CLI Updates
- Added `-i/--interface` parameter (e.g., `-i en0`)
- Added `-s/--source` parameter (e.g., `-s 192.168.1.100`)
- Help text includes usage examples for both options

0.3.0 — 2025-09-10
------------------
### Major Features
- **NEW**: Actor-based architecture for thread safety
  - SwiftFTR converted from struct to actor
  - TraceHandle actor for cancellation support
  - RDNSCache actor for reverse DNS lookups
- **NEW**: Comprehensive caching system
  - Reverse DNS lookups cached with configurable TTL (default: 86400s)
  - STUN public IP cached until network changes
  - LRU eviction for memory efficiency
- **NEW**: Trace cancellation support
  - Cancel in-flight traces via TraceHandle
  - Responsive 100ms polling intervals
  - Automatic resource cleanup
- **NEW**: Network change management
  - `networkChanged()` API to handle network transitions
  - Cancels active traces and clears all caches
  - Ideal for mobile/laptop network changes
- **NEW**: Enhanced data models
  - Added `hostname` field to TraceHop
  - Added hostname fields to ClassifiedTrace
  - rDNS data integrated throughout

### Configuration
- **NEW**: rDNS configuration options
  - `noReverseDNS`: Disable rDNS lookups
  - `rdnsCacheTTL`: Configure cache TTL
  - `rdnsCacheSize`: Set maximum cache entries

### Code Quality
- **NEW**: Periphery integration for unused code detection
  - Added `.periphery.yml` configuration
  - Removed 109 lines of unused CymruWhoisResolver
  - Removed deprecated `host` property from TraceHop

### Documentation
- **NEW**: Comprehensive AI_REFERENCE.md (1000+ lines) - see docs/reference/
  - Complete API documentation
  - Real-world data samples
  - Usage patterns and best practices
- **NEW**: PERIPHERY_ANALYSIS.md documenting code cleanup - see docs/development/

### Performance
- rDNS lookups: ~50ms uncached → ~0ms cached
- STUN discovery: ~200ms uncached → ~0ms cached
- Memory-efficient with LRU cache eviction

### Compatibility
- No breaking changes - fully backward compatible
- Maintains Swift 6.1 strict concurrency compliance
- All 44 tests passing

0.2.0 — 2025-09-08
-------------------
- **BREAKING**: Minimum Swift version now 6.1 (was 5.10)
  - Package now builds exclusively in Swift 6 language mode
  - Requires Xcode 16.4 or later
- **BREAKING**: Removed all environment variable dependencies in favor of configuration API
  - Replaced `PTR_SKIP_STUN` and `PTR_PUBLIC_IP` with `SwiftFTRConfig` struct
  - All configuration now passed explicitly via `SwiftFTRConfig` initialization
- **NEW**: Configuration-based API with `SwiftFTRConfig` struct
  - `maxHops`: Maximum TTL to probe (default: 30)
  - `maxWaitMs`: Timeout in milliseconds (default: 1000)
  - `payloadSize`: ICMP payload size in bytes (default: 56)
  - `publicIP`: Override public IP detection (optional)
  - `enableLogging`: Enable debug logging (default: false)
- **NEW**: Enhanced CLI with additional flags
  - `--verbose`: Enable verbose debug logging
  - `--payload-size`: Configure ICMP payload size
  - `--public-ip`: Override public IP (replaces PTR_PUBLIC_IP env var)
  - Removed `--no-stun` flag (now implied when `--public-ip` is set)
- **NEW**: Swift 6.1 full compliance
  - All types marked `Sendable`
  - All public methods marked `nonisolated`
  - Thread-safe without MainActor requirements
  - Strict concurrency checking passes with no warnings
- **NEW**: Comprehensive test suite additions
  - Configuration tests validating no environment variable dependency
  - Thread safety tests with concurrent tracers
  - Integration tests accounting for real-world network topology
- **NEW**: Enhanced error handling with detailed error messages
  - `TracerouteError` now includes contextual details for debugging
  - Platform-specific error messages for better troubleshooting
- **NEW**: Documentation improvements
  - Added EXAMPLES.md with SwiftUI integration examples - see docs/guides/
  - Added MIGRATION.md guide for v0.1.0 to v0.2.0 transition
  - Updated ROADMAP.md with Swift-IP2ASN integration plans - see docs/development/
- **FIXED**: Test reliability improvements
  - Tests now account for missing TRANSIT segments in direct ISP peering
  - Integration tests only run on self-hosted runners
  - Removed rigid network topology assumptions

0.1.0 — 2025-09-05
-------------------
- Initial public release of SwiftFTR.
- Async/await traceroute over ICMP datagram sockets (no sudo on macOS).
- Monotonic RTT timing and receive buffer reuse for performance.
- ASN-based classification with hole-filling and CGNAT/PRIVATE heuristics.
- STUN-based public IP discovery with `PTR_SKIP_STUN` and `PTR_PUBLIC_IP` overrides.
- DNS-based ASN resolver (Team Cymru WHOIS) with in-memory caching.
- CLI tool (`swift-ftr`) with plain text or JSON output and optional reverse DNS.
- DocC documentation, XCTest suite, CI for macOS, and MIT license.
