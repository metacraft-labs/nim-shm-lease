## `nim-shm-lease` — the OBSERVATION RING: a bounded multi-producer /
## single-consumer channel carrying execution observations from clients to the
## RunQuota daemon, in its **own segment**, with **counted** drops and a consumer
## that **never polls**.
##
## What it obeys, in order of precedence:
##   * the conventions every segment obeys: position independence,
##     publish-before-write, anchoring, format versioning, page-size awareness,
##     schedule hooks, a portable no-op arm;
##   * bounded, with counted drops, and a consumer that waits without spinning;
##   * every drop is visible, so a reader can tell how complete the captured
##     observations are;
##   * the observation ring's acceptance gate, which lives in
##     `tests/test_shm_lease_obs_multiprocess.nim`.
##
## WHY A RING AND NOT A SET. `nim-shm-gset` dedups at the source, which is right
## for path probes and FATAL for events: two executions of the same test are two
## facts, not one. The ring preserves multiplicity, and every observation
## transport must. That is stated here because it is the reason this module exists
## at all rather than a reuse of the sibling library.
##
## WHAT IT RIDES. The coordination protocol is NOT reimplemented here: the
## ticket-CAS reservation, the release-store publish, the single-consumer drain and
## the atomic SIGNALLED drop counter all come from `nim-shm-queue`'s Layer 1
## (`shm_queue/ring`), through its `EmbeddedRing` view — the shape it already
## provides for "a caller who owns a shared region and wants the same MPSC ring as a
## sub-structure at a fixed byte offset", which is exactly reprobuild's action-cache
## control region and now exactly this. So there is one MPSC implementation in the
## organisation, not two, and this module owns only what is genuinely new:
##
##   1. the SEGMENT (header, anchoring, publish-before-write, page-aware sizing);
##   2. the WAIT WORD and the SIGNALLING RULE that keep the consumer off the CPU;
##   3. the COMPLETENESS accounting that makes a truncated window un-presentable
##      as a complete one.
##
## ------------------------------------------------------------------------------
## THE FIVE RULES THIS MODULE EXISTS TO ENFORCE
## ------------------------------------------------------------------------------
##
## **1. Publishing never blocks, never fsyncs, never fails an execution.**
## `publish` is a ticket CAS, a `memcpy` and a release store. On a full ring it does
## NOT wait for a slot: it bumps the ring's atomic drop counter and returns
## `oprDropped`. Losing an observation is always preferable to perturbing the work
## being observed, so there is no `opBlockProducer` arm here even though the
## substrate offers one — that policy is right for io-mon's dependency queue, whose
## records are load-bearing, and wrong for observations, which are advisory.
##
## **2. Publishing adds no round trip.** There is no reply, no acknowledgement and
## no handle to wait on. A producer never learns that its observation was accepted
## by the daemon; it learns only whether the ring took the bytes.
##
## **3. Drops are counted AND surfaced.** `droppedCount` is the ring's
## kernel-of-the-matter number and `windowCompleteness` turns it into a verdict:
## a window across which the drop counter moved is `ccTruncated` and MUST NOT be
## presented as complete. A thinned sample presented as complete is worse than no
## data, because it reads as authoritative.
##
## **4. The consumer never polls.** An idle consumer blocks on the wait word (the
## cross-process wait primitive, `shm_lease/waitword`). A quiet ring therefore costs
## ZERO consumer wakeups and zero CPU — see `awaitRecord`.
##
## **5. Producers signal only on the empty-to-non-empty transition.** Signalling on
## every append would reinstate the per-observation syscall this whole design exists
## to remove. That is a GATE, not an optimisation, and it is measured by counting
## wake syscalls rather than asserted.
##
## ------------------------------------------------------------------------------
## THE SIGNALLING RULE, STATED PRECISELY (and why the obvious form is WRONG)
## ------------------------------------------------------------------------------
##
## The obvious implementation of "signal on the empty-to-non-empty transition" is to
## snapshot `tail - head` before appending and signal when the snapshot was zero.
## **That is a lost wakeup.** Consider two producers and a consumer:
##
##   1. P2 reads `tail - head` and observes the ring NON-empty, so it has already
##      decided not to signal;
##   2. the consumer drains everything, observes the ring empty, and parks;
##   3. P2 appends — and the consumer sleeps on a non-empty ring.
##
## Nothing in that sequence is exotic; it is the ordinary case where a producer is
## slightly ahead of its own append. So the emptiness test is taken from the party
## that actually knows: **the consumer publishes an IDLE TOKEN before it sleeps, and
## a producer signals only if it CLAIMS that token.** The token is the consumer's own
## statement "I have seen the ring empty and I am about to sleep" — the
## empty-to-non-empty condition, asserted by the only party in a position to assert
## it correctly.
##
## Claiming is a CAS from 1 to 0, so **exactly one producer signals per transition**
## however many are appending. That is strictly stronger than a plain "is anybody
## waiting" test, which lets every producer inside the wake-latency window issue its
## own redundant syscall: measured at ELEVEN signals for a single transition under a
## 5000-append burst before the token existed, and exactly one after.
##
## That leaves exactly one race, and it is closed the same way the wait word's is —
## by a SEQ-CST STORE/LOAD PAIR (a Dekker pattern) on both sides, with an explicit
## seq-cst fence rather than relying on the ordering that a particular CAS mapping
## happens to give:
##
##   producer: publish the record   ... FENCE(seq_cst) ... load the idle token
##   consumer: store the idle token ... FENCE(seq_cst) ... load `tail - head`
##
## In the single total order the fences impose, at least one of the two loads must
## observe the other side's store: either the producer sees the token and wakes the
## consumer, or the consumer sees the pending record and does not park. And even if
## both were to fail, the KERNEL's atomic compare-and-park is a second guard — the
## consumer parks against the wait-word VALUE it read, and a signal that bumps that
## value between the check and the park makes the park return immediately instead of
## sleeping. `tests/test_shm_lease_hooks.nim` drives exactly that interleaving
## through the `slpBeforeObsConsumerPark` seam.
##
## The cost of the rule on the hot path is one seq-cst fence and one 32-bit load —
## no syscall, and no contention with other producers (the token shares the wait
## word's cache line, which is a line away from the ring's `tail`).
##
## ------------------------------------------------------------------------------
## THE SEGMENT — offsets only, position independent
## ------------------------------------------------------------------------------
##
## Its OWN segment, format version 1. The wait word established that pattern for the
## wait segment and the design applies it to every structure: a ring-format change
## must not be able to destabilise admission, so the observation ring shares no
## bytes with the lease segment and its format version moves independently.
##
##   | offset | size | contents                                                  |
##   |--------|------|-----------------------------------------------------------|
##   | 0      | 128  | header (magic written LAST, release; anchors; geometry)   |
##   | 128    | 64   | the consumer's WAIT WORD, on its own cache line          |
##   | 192    | ...  | the embedded `shm_queue` ring: header then `capacity` slots|
##
## Nothing in the segment is an address, so every process may map it at a different
## virtual base and the wake still lands (the wait word's inode+offset keying
## rule). The total size is rounded to the HOST page size via
## `sysconf(_SC_PAGESIZE)` — never 4096, which is 16 KiB on Apple Silicon and is the
## hazard that bit the packed-budget segment and is carried forward as a known
## hazard through the wait word and this ring.
##
## ------------------------------------------------------------------------------
## NO DAEMON ATTACHED
## ------------------------------------------------------------------------------
##
## The ring is usable with no consumer. `publish` never consults consumer liveness —
## that would put a `kill(2)` probe on the hot path — so with nobody draining, a
## client simply fills the ring and then drops, and every drop is counted. A client
## that wants the standalone-mode fallback (append to the local store directly) asks
## `consumerVerdict` / `consumerAttached` OUT OF BAND, at whatever cadence it likes.
## A missing daemon is never an error and never fails a run.

# `hooks` and `waitword` are imported INSIDE the supported branch rather than here,
# so the portable arm carries no unused import — `just lint`'s `nim check
# --os:windows` pass would otherwise report one, and that cross-check exists
# precisely to keep the portable arm clean rather than merely compiling.
import ./anchor

const obsRingSupported* = defined(linux) or defined(macosx)
  ## Compile-time platform support. Windows and anything else land on the portable
  ## no-op arm at the bottom of this file: everything compiles, everything reports
  ## unavailable, and a consumer degrades rather than failing to build.

const
  ObsRingBackend* =
    when obsRingSupported:
      "shm_queue Layer 1 embedded ring + shm_lease wait word"
    else:
      "none — portable no-op arm"

  ObsSegMagic* = 0x534C_4F42_5352_01'u64   ## "SLOBSR" — a shm_lease observation ring
  ObsSegFormatVersion* = 2'u32
    ## Bumped on ANY change to the layout below. Per-segment, and deliberately
    ## independent of the lease and wait segments' versions. Version 2: the
    ## consumer-pid word is CLAIMED by CAS, carries the consumer's start-time bits
    ## beside its pid, and may hold the transient claim marker
    ## (`ObsConsumerClaiming`); a version-1 reader would take either for a pid.

  # --- header (128 bytes) ----------------------------------------------------
  ObsOffMagic* = 0              ## u64, written LAST with release ordering
  ObsOffFormatVersion* = 8      ## u32
  ObsOffFlags* = 12             ## u32, reserved
  ObsOffBootId* = 16            ## u64 — anchor
  ObsOffOwnerPid* = 24          ## u64 — anchor
  ObsOffOwnerStartTime* = 32    ## u64 — anchor; defeats pid reuse
  ObsOffCapacity* = 40          ## u64 — ring slots (power of two)
  ObsOffMaxRecordLen* = 48      ## u64 — bytes per record
  ObsOffWaitOff* = 56           ## u64 — byte offset of the consumer wait word
  ObsOffRingOff* = 64           ## u64 — byte offset of the embedded ring header
  ObsOffSegmentSize* = 72       ## u64
  ObsOffSignals* = 80           ## u64 — empty-to-non-empty signals issued
  ObsOffConsumerPid* = 88       ## u64 — 0 when no daemon has attached; the
                                ## claim word: pid in bits 0..31, start-time
                                ## bits in 32..62 (see `registerConsumer`)
  ObsOffConsumerBoot* = 96      ## u64
  ObsOffConsumerStart* = 104    ## u64
  ObsOffReserved1* = 112        ## u64 — reserved
  ObsOffReserved2* = 120        ## u64 — reserved
  ObsHeaderSize* = 128

  ObsConsumerClaiming* = 1'u64 shl 63
    ## Set in the consumer-pid word while a registration is between winning the
    ## claim and publishing its boot id and start time. The rest of the word is,
    ## as in a published anchor, the claimant's pid (low 32 bits) and the low 31
    ## bits of its start time (bits 32..62), so a half-written anchor is judged by
    ## the claimant's OWN identity and is never mistaken for the previous, dead
    ## consumer's.
  ObsConsumerPidMask* = 0xFFFF_FFFF'u64
    ## The pid field of the consumer-pid word.
  ObsConsumerStartMask* = 0x7FFF_FFFF'u64
    ## The start-time bits the consumer-pid word carries (shifted left by 32).

  ObsWaitOff* = 128
    ## The consumer's wait word (`u32 value` + `u32 waiters`, the wait word's
    ## layout), on its OWN 64-byte line. Producers read the idle token below on
    ## every append and CAS `tail` on every append; putting the two in one line
    ## would make the signalling check contend with the reservation it is supposed
    ## to be free of.
  ObsOffIdle* = ObsWaitOff + 8
    ## u32 IDLE TOKEN. 1 means "the consumer has observed the ring empty and is
    ## parking"; a producer CASes it 1 -> 0 to CLAIM the empty-to-non-empty
    ## transition, so exactly one producer signals per transition.
  ObsWaitBlockSize* = 64
  ObsRingOff* = ObsWaitOff + ObsWaitBlockSize   ## 192

  MaxObsCapacity* = 1 shl 20
  MaxObsRecordLen* = 1 shl 16

  # --- the optional record TAG ----------------------------------------------
  #
  # Extension payloads ride the same ring, tagged with `extension_id` and
  # `schema_version`, and the tag is OPAQUE TO THE TRANSPORT. Opaque is the
  # operative word: the ring neither reads nor validates the tag. These helpers
  # exist so the two clients agree on where the tag lives without the ring
  # acquiring an opinion about what follows it.
  ObsTagSize* = 8
  ObsTagOffExtensionId* = 0     ## u32
  ObsTagOffSchemaVersion* = 4   ## u16
  ObsTagOffKind* = 6            ## u16

type
  ObsPublishResult* = enum
    ## What one append did. NONE of these is a failure of the execution being
    ## observed; a caller that treats any of them as fatal has violated the rule
    ## that publishing never fails an execution.
    oprPublished    ## appended, and signalled iff the consumer was idle
    oprDropped      ## the record was not kept and the drop counter moved: the
                    ## ring was full (SIGNALLED drop), or its tickets are used up
                    ## (`prExhausted`, which this layer counts itself)
    oprOversize     ## longer than `maxRecordLen`; the ring is UNCHANGED and this
                    ## is NOT counted as a drop — it is a caller bug, not pressure
    oprUnavailable  ## no segment attached (portable arm, or attach failed)

  ObsDrainResult* = enum
    odrEmpty        ## nothing to drain, or the head slot is not yet published
    odrGot          ## a record was copied into the caller's buffer
    odrOverflowBuf  ## the caller's buffer is smaller than the stored record
    odrMalformed    ## the published record's stored length exceeds
                    ## `maxRecordLen`: a producer forged it. The record was
                    ## retired uncopied and COUNTED AS A DROP, so the window
                    ## that contains it reads `ccTruncated`

  ObsRegisterResult* = enum
    ## What one `registerConsumer` did. The drain is MPSC, so registration is a
    ## CLAIM: it never overwrites a live consumer's anchor.
    orrRegistered   ## the anchor now names this process: it was empty, or it
                    ## named a consumer shown dead and this process took over
    orrAlreadyConsumer ## the anchor already named this process; nothing changed
    orrRefusedLive  ## the anchor names ANOTHER live consumer (or one mid-claim);
                    ## nothing changed, and this process must not drain
    orrUnavailable  ## no segment attached (portable arm, or attach failed)

  ObsWaitResult* = enum
    owrReady        ## the ring is non-empty — drain it
    owrTimedOut     ## the bounded wait elapsed with the ring still empty
    owrUnavailable  ## no wait primitive here, or no segment attached

  CaptureCompleteness* = enum
    ## "Drops are counted and surfaced", in one type. A window is complete only if
    ## the drop counter did not move across it; anything else is `ccTruncated` and
    ## MUST be recorded as such.
    ccComplete
    ccTruncated

  ObsTag* = object
    extensionId*: uint32
    schemaVersion*: uint16
    kind*: uint16

  DrainStallVerdict* = enum
    ## **Crash safety.** Whether the in-order drain is moving, and if not, whether
    ## it has been stopped long enough to say so. See the detector below the
    ## accounting section for what this can and cannot be acted on.
    dsFlowing        ## nothing pending, or the head slot is published and
                     ## drainable right now
    dsPendingFresh   ## the head slot is unpublished but the drain moved recently
                     ## — a producer mid-write looks exactly like this
    dsStalled        ## the head slot has been unpublished, with records reserved
                     ## behind it, for longer than the threshold

  DrainStallDetector* = object
    ## PROCESS-LOCAL, like every other timeout in this library: an interval one
    ## process observed says nothing to another, and putting it in the segment
    ## would invite exactly that mistake.
    thresholdNs*: int64
    seen*: bool
    lastHead*: uint64
    lastNs*: int64
    stalls*: uint64        ## how many times this detector has reported `dsStalled`

const DefaultDrainStallNs* = 250_000_000'i64
  ## How long the head ticket must sit unpublished, with the drain not moving,
  ## before the condition is REPORTED. Long relative to a `memcpy` of one record
  ## and deliberately so — the cost of being late is a delayed report and the cost
  ## of being early is a false one, and this detector's output goes into a
  ## completeness verdict a human reads.

proc newDrainStallDetector*(thresholdNs: int64 = DefaultDrainStallNs):
    DrainStallDetector =
  DrainStallDetector(thresholdNs: thresholdNs)

# --- tag helpers (pure, available on every arm) -------------------------------

proc encodeObsTag*(buf: var openArray[byte]; tag: ObsTag): bool =
  ## Write the 8-byte tag prefix into the caller's buffer. The caller assembles
  ## `tag ++ payload` in its OWN buffer and then calls `publish`, so the hot path
  ## still allocates nothing and the transport still copies exactly once.
  if buf.len < ObsTagSize: return false
  let e = tag.extensionId
  buf[ObsTagOffExtensionId + 0] = byte(e and 0xFF)
  buf[ObsTagOffExtensionId + 1] = byte((e shr 8) and 0xFF)
  buf[ObsTagOffExtensionId + 2] = byte((e shr 16) and 0xFF)
  buf[ObsTagOffExtensionId + 3] = byte((e shr 24) and 0xFF)
  buf[ObsTagOffSchemaVersion + 0] = byte(tag.schemaVersion and 0xFF)
  buf[ObsTagOffSchemaVersion + 1] = byte((tag.schemaVersion shr 8) and 0xFF)
  buf[ObsTagOffKind + 0] = byte(tag.kind and 0xFF)
  buf[ObsTagOffKind + 1] = byte((tag.kind shr 8) and 0xFF)
  true

proc decodeObsTag*(buf: openArray[byte]; tag: var ObsTag): bool =
  ## Read the tag prefix back. Returns false for a buffer too short to hold one —
  ## the ring does not validate tags, so this is the consumer's own check.
  if buf.len < ObsTagSize: return false
  tag.extensionId = uint32(buf[ObsTagOffExtensionId + 0]) or
    (uint32(buf[ObsTagOffExtensionId + 1]) shl 8) or
    (uint32(buf[ObsTagOffExtensionId + 2]) shl 16) or
    (uint32(buf[ObsTagOffExtensionId + 3]) shl 24)
  tag.schemaVersion = uint16(buf[ObsTagOffSchemaVersion + 0]) or
    (uint16(buf[ObsTagOffSchemaVersion + 1]) shl 8)
  tag.kind = uint16(buf[ObsTagOffKind + 0]) or
    (uint16(buf[ObsTagOffKind + 1]) shl 8)
  true

when obsRingSupported:
  import ./backing
  import ./hooks
  import ./waitword
  import std/[os, posix, times]
  from shm_queue/ring import EmbeddedRing, initEmbeddedRing, resetEmbeddedRing,
    tryPush, tryDrainOne, PushResult, DrainResult, prPushed, prDropped,
    prOversize, prExhausted, prConsumerGone, drEmpty, drGot, drOverflowBuf, drMalformed,
    embeddedRingSize,
    embeddedRingHeaderSize
  from shm_queue/segment import RingOffTail, RingOffHead, RingOffDropped,
    SlotOffReady, ringSlotsBaseOffset, slotStrideFor

  type ShmBase = ptr UncheckedArray[byte]
    ## Deliberately NOT exported, for the reason `waitword` gives: `shm_lease`
    ## already exports a structurally identical `ShmBase` and a second exported one
    ## would make the name ambiguous. The two are the same type.

  # --- offset-addressed atomics ---------------------------------------------

  template atField(base: ShmBase; offset: int; T: typedesc): ptr T =
    cast[ptr T](addr base[offset])

  proc loadU64Acquire(base: ShmBase; off: int): uint64 {.inline.} =
    atomicLoadN(atField(base, off, uint64), ATOMIC_ACQUIRE)
  proc loadU64Relaxed(base: ShmBase; off: int): uint64 {.inline.} =
    atomicLoadN(atField(base, off, uint64), ATOMIC_RELAXED)
  proc storeU64Relaxed(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(atField(base, off, uint64), v, ATOMIC_RELAXED)
  proc storeU64Release(base: ShmBase; off: int; v: uint64) {.inline.} =
    atomicStoreN(atField(base, off, uint64), v, ATOMIC_RELEASE)
  proc addU64SeqCst(base: ShmBase; off: int; d: uint64): uint64 {.inline.} =
    atomicAddFetch(atField(base, off, uint64), d, ATOMIC_SEQ_CST)
  proc loadU32Acquire(base: ShmBase; off: int): uint32 {.inline.} =
    atomicLoadN(atField(base, off, uint32), ATOMIC_ACQUIRE)
  proc loadU32SeqCst(base: ShmBase; off: int): uint32 {.inline.} =
    atomicLoadN(atField(base, off, uint32), ATOMIC_SEQ_CST)
  proc storeU32Relaxed(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(atField(base, off, uint32), v, ATOMIC_RELAXED)
  proc storeU32Release(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(atField(base, off, uint32), v, ATOMIC_RELEASE)
  proc addU32SeqCst(base: ShmBase; off: int; d: uint32): uint32 {.inline.} =
    atomicAddFetch(atField(base, off, uint32), d, ATOMIC_SEQ_CST)
  proc subU32SeqCst(base: ShmBase; off: int; d: uint32): uint32 {.inline.} =
    atomicSubFetch(atField(base, off, uint32), d, ATOMIC_SEQ_CST)
  proc storeU32SeqCst(base: ShmBase; off: int; v: uint32) {.inline.} =
    atomicStoreN(atField(base, off, uint32), v, ATOMIC_SEQ_CST)
  proc casU32(base: ShmBase; off: int; expected: uint32; desired: uint32): bool {.inline.} =
    var exp = expected
    atomicCompareExchangeN(atField(base, off, uint32), addr exp, desired,
      false, ATOMIC_SEQ_CST, ATOMIC_SEQ_CST)
  proc casU64(base: ShmBase; off: int; expected: uint64; desired: uint64): bool {.inline.} =
    var exp = expected
    atomicCompareExchangeN(atField(base, off, uint64), addr exp, desired,
      false, ATOMIC_ACQ_REL, ATOMIC_ACQUIRE)

  proc fullFence() {.inline.} =
    ## The seq-cst fence of the Dekker pair described in this module's header. It is
    ## written explicitly rather than left to whatever ordering the CAS mapping
    ## happens to provide, because "the compiler emitted a barrier there on this
    ## architecture" is not a memory-model argument and ARM64 is exactly where that
    ## reasoning fails.
    atomicThreadFence(ATOMIC_SEQ_CST)

  # --- geometry --------------------------------------------------------------

  # THE BORROWED GEOMETRY IS PINNED. Everything from `ObsRingOff` onwards is
  # `nim-shm-queue`'s Layer-1 layout, which this segment's format version cannot
  # speak for: a change to the embedded ring header or the slot stride would
  # silently change what an `ObsSegFormatVersion == 1` segment means. Asserting the
  # borrowed constants here turns that into a BUILD failure — at which point the
  # right response is to bump `ObsSegFormatVersion`, not to update the numbers.
  static:
    doAssert embeddedRingHeaderSize() == 24,
      "shm_queue's embedded ring header changed size; bump ObsSegFormatVersion"
    doAssert embeddedRingSize(4, 48) == 24 + 4 * 64,
      "shm_queue's slot stride changed; bump ObsSegFormatVersion"

  proc obsSegmentSize*(capacity, maxRecordLen: int): int =
    ## Page-rounded total size. `pageSize()` comes from `waitword` and asks
    ## `sysconf(_SC_PAGESIZE)` rather than assuming 4096 (16 KiB on Apple Silicon).
    let raw = ObsRingOff + embeddedRingSize(capacity, maxRecordLen)
    let ps = pageSize()
    ((raw + ps - 1) div ps) * ps

  type
    ObsRing* = object
      ## An attached view of an observation-ring segment. `available` is false after
      ## any create/attach failure, so a caller degrades instead of faulting.
      available*: bool
      isOwner*: bool
      path*: string
      base*: ShmBase
      size*: int
      fd: cint
      capacity*: int
      maxRecordLen*: int
      waitOff*: int
      ring*: EmbeddedRing

  proc mapFd(fd: cint; size: int; wantBase: pointer): ShmBase =
    ## `MAP_FIXED` when `wantBase` is non-nil. A first-class API for the same reason
    ## it is one for the lease and wait segments: correct at a different virtual
    ## base in every process is only PROVABLE if the test can choose the bases, and
    ## two forked children both calling `mmap(nil, ...)` would very likely land at
    ## the same address and prove nothing.
    if wantBase != nil:
      let pf = mmap(wantBase, size, PROT_READ or PROT_WRITE,
        MAP_SHARED or MAP_FIXED, fd, 0)
      if pf == MAP_FAILED: return nil
      return cast[ShmBase](pf)
    let p = mmap(nil, size, PROT_READ or PROT_WRITE, MAP_SHARED, fd, 0)
    if p == MAP_FAILED: return nil
    cast[ShmBase](p)

  proc obsHeaderValid(base: ShmBase; boot: uint64; size: int): bool =
    ## Validated on attach with ACQUIRE loads. A consumer that does not recognise
    ## the format version REFUSES rather than interpreting unknown bytes.
    if loadU64Acquire(base, ObsOffMagic) != ObsSegMagic: return false
    if loadU32Acquire(base, ObsOffFormatVersion) != ObsSegFormatVersion: return false
    if loadU64Relaxed(base, ObsOffBootId) != boot: return false
    let cap = loadU64Relaxed(base, ObsOffCapacity)
    if cap == 0 or cap > uint64(MaxObsCapacity): return false
    if (cap and (cap - 1)) != 0: return false        # power of two: `mod` is a mask
    let mrl = loadU64Relaxed(base, ObsOffMaxRecordLen)
    if mrl == 0 or mrl > uint64(MaxObsRecordLen): return false
    if loadU64Relaxed(base, ObsOffWaitOff) != uint64(ObsWaitOff): return false
    if loadU64Relaxed(base, ObsOffRingOff) != uint64(ObsRingOff): return false
    if loadU64Relaxed(base, ObsOffSegmentSize) != uint64(size): return false
    if ObsRingOff + embeddedRingSize(int(cap), int(mrl)) > size: return false
    true

  proc createObsRing*(path: string; capacity, maxRecordLen: int): ObsRing =
    ## OWNER (daemon) side: create + map a fresh segment.
    ##
    ## PUBLISH-BEFORE-WRITE, the convention every segment in this design obeys:
    ## the segment is built under a unique temp name, every field is written, the
    ## magic is release-stored LAST, and only then is it `rename`d into place. A
    ## reader that observes the magic has, by that release, observed everything
    ## written before it; a crash before the rename leaves nothing discoverable.
    result.available = false
    result.isOwner = true
    result.fd = -1
    result.path = path
    if capacity <= 0 or capacity > MaxObsCapacity: return
    if (capacity and (capacity - 1)) != 0: return   # power of two (ticket masking)
    if maxRecordLen <= 0 or maxRecordLen > MaxObsRecordLen: return
    let size = obsSegmentSize(capacity, maxRecordLen)
    let boot = bootId()
    try:
      let dir = parentDir(path)
      if dir.len > 0: createDir(dir)
    except CatchableError: return
    let uniq = int(epochTime() * 1_000_000) mod 1_000_000
    let tmp = path & ".tmp." & $getpid() & "." & $uniq
    let tfd = open(tmp.cstring, O_RDWR or O_CREAT or O_EXCL, 0o600)
    if tfd < 0: return
    if ftruncate(tfd, Off(size)) != 0:
      discard close(tfd); discard unlink(tmp.cstring); return
    # Every block is allocated before the mapping exists, so a full file system
    # (or one the user is over quota on) refuses here with an errno, rather than
    # faulting the first store below with SIGBUS. See `backing.nim`.
    if allocateBacking(tfd, size) != 0:
      discard close(tfd); discard unlink(tmp.cstring); return
    let base = mapFd(tfd, size, nil)
    if base.isNil:
      discard close(tfd); discard unlink(tmp.cstring); return
    storeU32Relaxed(base, ObsOffFlags, 0)
    storeU64Relaxed(base, ObsOffCapacity, uint64(capacity))
    storeU64Relaxed(base, ObsOffMaxRecordLen, uint64(maxRecordLen))
    storeU64Relaxed(base, ObsOffWaitOff, uint64(ObsWaitOff))
    storeU64Relaxed(base, ObsOffRingOff, uint64(ObsRingOff))
    storeU64Relaxed(base, ObsOffSegmentSize, uint64(size))
    storeU64Relaxed(base, ObsOffSignals, 0)
    storeU64Relaxed(base, ObsOffConsumerPid, 0)
    storeU64Relaxed(base, ObsOffConsumerBoot, 0)
    storeU64Relaxed(base, ObsOffConsumerStart, 0)
    storeU64Relaxed(base, ObsOffReserved1, 0)
    storeU64Relaxed(base, ObsOffReserved2, 0)
    storeU32Relaxed(base, ObsWaitOff + WwOffValue, 0)
    storeU32Relaxed(base, ObsWaitOff + WwOffWaiters, 0)
    storeU32Relaxed(base, ObsOffIdle, 0)
    resetEmbeddedRing(initEmbeddedRing(base, ObsRingOff, capacity, maxRecordLen))
    scheduleHook(slpBeforeAnchorPublish)
    storeU64Relaxed(base, ObsOffBootId, boot)
    storeU64Relaxed(base, ObsOffOwnerPid, uint64(getpid()))
    storeU64Relaxed(base, ObsOffOwnerStartTime, processStartTime(int(getpid())))
    storeU32Release(base, ObsOffFormatVersion, ObsSegFormatVersion)
    scheduleHook(slpBeforeMagicPublish)
    storeU64Release(base, ObsOffMagic, ObsSegMagic)
    discard munmap(cast[pointer](base), size)
    discard close(tfd)
    scheduleHook(slpBeforeSegmentRename)
    try:
      moveFile(tmp, path)
    except OSError:
      discard unlink(tmp.cstring); return
    scheduleHook(slpAfterSegmentRename)
    let fd = open(path.cstring, O_RDWR)
    if fd < 0: return
    let mapped = mapFd(fd, size, nil)
    if mapped.isNil:
      discard close(fd); return
    if not obsHeaderValid(mapped, boot, size):
      discard munmap(cast[pointer](mapped), size); discard close(fd); return
    result.base = mapped
    result.size = size
    result.fd = fd
    result.capacity = capacity
    result.maxRecordLen = maxRecordLen
    result.waitOff = ObsWaitOff
    result.ring = initEmbeddedRing(mapped, ObsRingOff, capacity, maxRecordLen)
    result.available = true

  proc attachObsRing*(path: string; wantBase: pointer = nil): ObsRing =
    ## PRODUCER (or a restarted consumer) side. NEVER creates and never repairs: a
    ## missing file, a wrong size, an unrecognised format version or a stale boot id
    ## yields an unavailable ring, and the caller degrades — a client whose daemon
    ## has not started yet must not race a half-initialised segment into existence.
    ##
    ## The geometry is read back from the header, so an attacher never has to agree
    ## with the creator out of band.
    result.available = false
    result.isOwner = false
    result.fd = -1
    result.path = path
    if not fileExists(path): return
    var size = 0
    try: size = int(getFileSize(path))
    except CatchableError: return
    if size <= ObsRingOff: return
    let fd = open(path.cstring, O_RDWR)
    if fd < 0: return
    let base = mapFd(fd, size, wantBase)
    if base.isNil:
      discard close(fd); return
    if not obsHeaderValid(base, bootId(), size):
      discard munmap(cast[pointer](base), size); discard close(fd); return
    result.base = base
    result.size = size
    result.fd = fd
    result.capacity = int(loadU64Relaxed(base, ObsOffCapacity))
    result.maxRecordLen = int(loadU64Relaxed(base, ObsOffMaxRecordLen))
    result.waitOff = int(loadU64Relaxed(base, ObsOffWaitOff))
    result.ring = initEmbeddedRing(base, int(loadU64Relaxed(base, ObsOffRingOff)),
      result.capacity, result.maxRecordLen)
    result.available = true

  proc detach*(r: var ObsRing) =
    if not r.base.isNil:
      discard munmap(cast[pointer](r.base), r.size)
      r.base = nil
    if r.fd > 0: discard close(r.fd)
    r.fd = -1
    r.size = 0
    r.available = false

  proc mappedBase*(r: ObsRing): pointer {.inline.} = cast[pointer](r.base)

  # --- accounting ------------------------------------------------------------

  proc acceptedCount*(r: ObsRing): uint64 {.inline.} =
    ## Records the ring ACCEPTED (the ticket counter). `accepted + dropped` is what
    ## the producers offered, plus any malformed records (accepted, then retired
    ## by the consumer and counted as drops, see `drainOne`); `accepted - pending`
    ## is what the consumer has taken.
    if not r.available: return 0
    loadU64Acquire(r.base, ObsRingOff + RingOffTail)

  proc drainedCount*(r: ObsRing): uint64 {.inline.} =
    ## Records the consumer has retired (the consumer-owned head ticket).
    if not r.available: return 0
    loadU64Acquire(r.base, ObsRingOff + RingOffHead)

  proc droppedCount*(r: ObsRing): uint64 {.inline.} =
    ## SIGNALLED ring-full drops, from `nim-shm-queue`'s atomic counter, plus the
    ## malformed records `drainOne` retired and the appends `publish` lost to an
    ## exhausted ring (`prExhausted`). This is the number the rule "drops are
    ## counted and surfaced" is about: it is what makes a truncated window admit to
    ## being truncated instead of presenting as complete.
    if not r.available: return 0
    loadU64Acquire(r.base, ObsRingOff + RingOffDropped)

  proc pendingCount*(r: ObsRing): uint64 {.inline.} =
    ## Reserved-but-not-yet-drained tickets. Bounded by `capacity`.
    if not r.available: return 0
    loadU64Acquire(r.base, ObsRingOff + RingOffTail) -
      loadU64Acquire(r.base, ObsRingOff + RingOffHead)

  proc signalCount*(r: ObsRing): uint64 {.inline.} =
    ## How many empty-to-non-empty signals have been issued. The instrument for the
    ## "signal only on the transition" gate that does not need a syscall counter —
    ## and the one that still works on Linux, where no cheap in-process syscall
    ## counter exists.
    if not r.available: return 0
    loadU64Acquire(r.base, ObsOffSignals)

  proc consumerIdle*(r: ObsRing): bool {.inline.} =
    ## Is the consumer's idle token published — i.e. has the consumer observed the
    ## ring empty and committed to sleeping? Observability only: producers use the
    ## CAS in `publish`, never this. Tests use it to establish the precondition the
    ## signalling rule is defined against instead of sleeping and hoping.
    if not r.available: return false
    loadU32Acquire(r.base, ObsOffIdle) != 0

  proc windowCompleteness*(r: ObsRing; dropsAtWindowStart: uint64;
      drainStalled: bool = false): CaptureCompleteness =
    ## "Drops are counted and surfaced", as a verdict rather than a number a caller
    ## may forget to look at. A window across which the drop counter moved is
    ## TRUNCATED, and a truncated window must never be recorded as complete:
    ## statistics over a silently thinned sample are worse than absent statistics,
    ## because they read as authoritative.
    ##
    ## **Crash safety adds the second way a window can be incomplete, and it is the
    ## one the original ring left silent.** A producer killed between its ticket
    ## reservation and its release-store publish leaves the in-order drain stopped
    ## at that ticket (`drainStallVerdict` below). Every record behind it is then
    ## undeliverable, and a window that contains one is truncated for a reason the
    ## DROP COUNTER cannot see — nothing was dropped, the ring is not full, and the
    ## counter does not move. Defaulted to `false` so every existing caller keeps
    ## its exact previous meaning, and so the new fact has to be passed in
    ## deliberately by a consumer that ran the detector.
    if not r.available: return ccTruncated   # unknown loss is not completeness
    if drainStalled: return ccTruncated
    if r.droppedCount() > dropsAtWindowStart: ccTruncated else: ccComplete

  # --- crash safety: the STRANDED-TICKET detector ---------------------------
  #
  # THE DEBT THIS DISCHARGES, AND THE HALF IT CANNOT. The transport's kill-injection
  # requirement is that a producer killed mid-publish neither corrupts the ring nor
  # strands a partially written record, and the original ring recorded it as UNMET
  # with the mechanism spelled out: `nim-shm-queue`'s `drainBlob` returns `drEmpty`
  # without advancing `head` when `ready != head + 1`, so a producer killed between
  # its ticket CAS and its release-store leaves the drain stopped at that ticket
  # forever.
  #
  # **THE NO-CORRUPTION HALF IS MET AND IS PROVEN HERE** (see
  # `tests/test_shm_lease_kill_injection.nim`): a real SIGKILL in that window
  # leaves every already-published record intact and delivers no torn record,
  # because publication is a release-store of a ticket-tagged word and an
  # unpublished slot simply never matches.
  #
  # **THE NO-STRAND HALF IS DEFERRED, WITH NAMED REASONS, AND IT IS NOT AN
  # IMPOSSIBILITY.** Skipping the stuck ticket is safe if and only if the producer
  # that owns it can never write again, and a ticket's owner is not recorded
  # anywhere: the reservation and the publication are both inside `nim-shm-queue`'s
  # `pushBlob`, with no seam between them and no owner field in its slot layout. So
  # AS BUILT this layer has the BOUNDED TIMEOUT half of the rule the arbiter
  # established for the steal detector and NOT the anchor half — and the arbiter's
  # finding is that the two halves buy different things. For reclamation the anchor
  # is the safety half, so having only the timeout means this detector may REPORT
  # and MUST NOT REPAIR: a slow producer and a dead one are indistinguishable from
  # here, and skipping a slow one's slot would let it later overwrite a record
  # belonging to a different ticket.
  #
  # WHAT IS AND IS NOT STRUCTURAL, STATED EXACTLY, because "cannot" would be an
  # overstatement and an overstatement in a deferral is how a debt stops being
  # paid. Two of the shortcuts really are unsound: a producer REGISTRY does not
  # help, because the question is per-TICKET attribution rather than "is any
  # producer alive"; and an in-PAYLOAD anchor does not help either, because
  # `drainBlob` never zeroes a slot's blob, so an unpublished slot's bytes are
  # indistinguishable from the previous occupant's. But the layer is not without
  # reach: `reserveTicketWithoutPublish` below performs the ticket CAS from HERE,
  # against `nim-shm-queue`'s exported geometry and without entering that library
  # at all, and this module owns its own segment layout and a bumpable format
  # version — so a per-ticket owner SIDE TABLE, written between the ticket CAS and
  # the blob copy, is constructible at this layer.
  #
  # THE REASONS NOT TO DO IT HERE ARE THE ONES THAT DECIDE IT. (1) THE
  # SINGLE-MPSC-IMPLEMENTATION INVARIANT this module opens with: the ticket-CAS
  # reservation belongs to `nim-shm-queue`'s Layer 1 and there is deliberately ONE
  # copy of it in the organisation. A side table that must be kept in step with a
  # reservation the lease layer does not own would be a second, divergent half of
  # that protocol, maintained across a library boundary and correct only while the
  # two agree. (2) SCOPE: changing `nim-shm-queue`'s slot format was out of the
  # crash-safety work's scope. The repair therefore belongs where the reservation
  # already lives: `nim-shm-queue` must be able to attribute a reserved but
  # unpublished slot to its owner, so that a dead producer's slot can be skipped.
  #
  # What the detector therefore buys is the difference between a silent wedge and
  # a declared one: a stalled drain becomes `ccTruncated` instead of a window that
  # presents as complete because the drop counter never moved. The repair needs a
  # per-ticket owner anchor in the slot, which is `nim-shm-queue`'s format.

  proc headSlotReady*(r: ObsRing): bool =
    ## Is the ticket the drain is waiting on actually published? Computed from
    ## `nim-shm-queue`'s own exported geometry rather than a second copy of it, so
    ## a stride change over there is a compile error here rather than a silent
    ## misread.
    if not r.available: return false
    let head = loadU64Acquire(r.base, ObsRingOff + RingOffHead)
    let tail = loadU64Acquire(r.base, ObsRingOff + RingOffTail)
    if head >= tail: return false             # nothing reserved past head
    let so = ObsRingOff + ringSlotsBaseOffset() +
      int(head mod uint64(r.capacity)) * slotStrideFor(r.maxRecordLen)
    loadU64Acquire(r.base, so + SlotOffReady) == head + 1

  proc drainStallVerdict*(d: var DrainStallDetector; r: ObsRing;
      nowNs: int64): DrainStallVerdict =
    ## Observe the drain once. The caller supplies the clock so a test can drive
    ## the threshold deterministically instead of sleeping through it.
    if not r.available: return dsFlowing
    let head = loadU64Acquire(r.base, ObsRingOff + RingOffHead)
    let tail = loadU64Acquire(r.base, ObsRingOff + RingOffTail)
    if head >= tail or r.headSlotReady():
      d.seen = true
      d.lastHead = head
      d.lastNs = nowNs
      return dsFlowing
    if (not d.seen) or d.lastHead != head:
      d.seen = true
      d.lastHead = head
      d.lastNs = nowNs
      return dsPendingFresh
    if nowNs - d.lastNs < d.thresholdNs: return dsPendingFresh
    inc d.stalls
    dsStalled

  proc reserveTicketWithoutPublish*(r: ObsRing): bool =
    ## **TEST SUPPORT ONLY.** Reserve a ticket and return WITHOUT publishing it —
    ## byte-for-byte the state a producer killed between `pushBlob`'s ticket CAS
    ## and its release-store leaves behind.
    ##
    ## It exists because the two steps live inside `nim-shm-queue`'s `pushBlob`
    ## with no schedule hook between them, so a kill-injection test cannot land in
    ## that window through the shipping API. The KILL in the test is real; this is
    ## only how the victim is put in the right place first, and the state it
    ## produces is the same state, checked by asserting the head slot is unready
    ## with `pending > 0`.
    if not r.available: return false
    var tail = loadU64Acquire(r.base, ObsRingOff + RingOffTail)
    while true:
      let head = loadU64Acquire(r.base, ObsRingOff + RingOffHead)
      if tail - head >= uint64(r.capacity): return false      # full
      if casU64(r.base, ObsRingOff + RingOffTail, tail, tail + 1): return true
      tail = loadU64Acquire(r.base, ObsRingOff + RingOffTail)

  # --- consumer identity (standalone-mode support) ---------------------------

  # One consumer at a time, and the rule is enforced at registration rather than
  # left to the consumers' good behaviour.
  #
  # The consumer-pid word is the CLAIM WORD. A registration reads the anchor,
  # refuses while it names a live consumer, and otherwise CASes the word from the
  # value it judged to the claim marker; only then does it write its boot id and
  # start time and release-store its identity word (pid plus start-time bits,
  # marker bit clear). The CAS is what makes the claim
  # atomic among claimants: of any number that judged the same anchor, exactly
  # one wins, and every loser re-reads and finds the winner. The marker is what
  # keeps a half-written anchor from being judged by the previous consumer's
  # boot id and start time: it carries the claimant's own pid and start-time
  # bits, so a claimant that is alive reads as live and one that died mid-claim
  # reads as dead and can be taken over.
  #
  # The published word carries the start-time bits, not the bare pid, so the
  # CAS also defeats ABA through pid reuse: a claimant that judged pid P dead
  # cannot CAS over a NEW process that reused P and registered in between,
  # because that process published P with its own, different start-time bits.
  # (Only when the start time is unreadable, and so recorded as zero, does the
  # word fall back to the bare pid.)
  #
  # The anchor's three words are read seqlock-style: pid (acquire), boot and
  # start (acquire, pairing with the claimant's release stores), then pid again.
  # A changed pid means a claim landed in between, and the read is retried rather
  # than judged on a mixture of two consumers' fields.

  proc identityWord(pid, start: uint64): uint64 {.inline.} =
    ## A published anchor's claim word: pid and start-time bits, marker clear.
    ((start and ObsConsumerStartMask) shl 32) or (pid and ObsConsumerPidMask)

  proc claimMarker(pid, start: uint64): uint64 {.inline.} =
    ObsConsumerClaiming or identityWord(pid, start)

  proc claimingVerdict(word: uint64): AnchorVerdict =
    ## The verdict on a claim marker: the claimant's pid and the start-time bits
    ## it recorded. A zero recorded value or an unreadable start time is UNKNOWN
    ## and falls back to the pid alone, the convention `anchorVerdict` states. The
    ## segment is per boot (`obsHeaderValid` refuses another boot's), so the
    ## marker needs no boot id of its own.
    let pid = word and ObsConsumerPidMask
    if not pidAlive(pid): return avOwnerGone
    let recorded = (word shr 32) and ObsConsumerStartMask
    let now = processStartTime(int(pid))
    if recorded != 0'u64 and now != 0'u64 and
        (now and ObsConsumerStartMask) != recorded:
      return avPidReused
    avLive

  proc readConsumerAnchor(r: ObsRing; word: var uint64): AnchorVerdict =
    ## A consistent read of the anchor and its verdict; `word` is the claim word
    ## the verdict was taken on, which is what a takeover must CAS from.
    while true:
      let cur = loadU64Acquire(r.base, ObsOffConsumerPid)
      word = cur
      if cur == 0: return avNoOwner
      if (cur and ObsConsumerClaiming) != 0: return claimingVerdict(cur)
      let boot = loadU64Acquire(r.base, ObsOffConsumerBoot)
      let start = loadU64Acquire(r.base, ObsOffConsumerStart)
      if loadU64Acquire(r.base, ObsOffConsumerPid) != cur: continue
      return anchorVerdict(boot, cur and ObsConsumerPidMask, start)

  proc registerConsumer*(r: ObsRing): ObsRegisterResult =
    ## CLAIM the consumer anchor for this process, with the full anchor every
    ## segment uses (boot id + pid + process START TIME), so a producer asking
    ## whether a daemon is attached cannot be fooled by pid reuse.
    ##
    ## While the anchor names another live consumer (or one mid-claim) this
    ## REFUSES with `orrRefusedLive` and changes nothing: the drain is MPSC and a
    ## second drainer would corrupt `head`. An anchor whose consumer is shown dead
    ## (`avStaleBoot`, `avOwnerGone`, `avPidReused`) is taken over. The result is
    ## not discardable on purpose: a caller that ignores a refusal and drains
    ## anyway is the defect this proc exists to prevent.
    if not r.available: return orrUnavailable
    let me = uint64(getpid())
    let myBoot = bootId()
    let myStart = processStartTime(int(me))
    while true:
      var cur: uint64
      let verdict = r.readConsumerAnchor(cur)
      if verdict == avLive:
        # Live and naming this process (pid AND start time, which the verdict
        # checked): a repeat registration. A marker is never "already": it is a
        # claim in flight, possibly by another thread of this process.
        if (cur and ObsConsumerClaiming) == 0 and
            (cur and ObsConsumerPidMask) == me:
          return orrAlreadyConsumer
        return orrRefusedLive
      # Empty, or a consumer shown dead: claim it from exactly the word judged. A
      # failed CAS means another claimant (or a deregistration) moved the word
      # since, so the anchor is judged afresh.
      if not casU64(r.base, ObsOffConsumerPid, cur, claimMarker(me, myStart)):
        continue
      storeU64Release(r.base, ObsOffConsumerBoot, myBoot)
      storeU64Release(r.base, ObsOffConsumerStart, myStart)
      storeU64Release(r.base, ObsOffConsumerPid, identityWord(me, myStart))
      return orrRegistered

  proc deregisterConsumer*(r: ObsRing) =
    ## Clean shutdown. Clears the anchor only when it names THIS process, so a
    ## process that was refused, or was taken over after being judged dead, cannot
    ## evict the consumer that holds it. Producers keep publishing (and keep
    ## counting drops); they do not fail, and they are not told.
    if not r.available: return
    let me = uint64(getpid())
    discard casU64(r.base, ObsOffConsumerPid,
      identityWord(me, processStartTime(int(me))), 0)

  proc consumerVerdict*(r: ObsRing): AnchorVerdict =
    ## Which anchor check fired, rather than a boolean — the same reason the lease
    ## segment gives:
    ## reclamation and diagnostics must be able to log WHY, and `avPidReused` is a
    ## different fact from `avOwnerGone`. A registration caught mid-claim is
    ## judged by the claimant's own pid and start-time bits.
    ##
    ## Deliberately NOT called by `publish`: consulting it costs a `kill(2)` probe,
    ## and putting a syscall on the observation hot path is precisely the thing this
    ## module exists to avoid. A client polls it out of band to decide whether to
    ## use standalone mode.
    if not r.available: return avNoOwner
    var word: uint64
    r.readConsumerAnchor(word)

  proc consumerAttached*(r: ObsRing): bool {.inline.} =
    r.consumerVerdict() == avLive

  # --- the producer hot path -------------------------------------------------

  proc signalConsumer(r: ObsRing) {.inline.} =
    ## Bump the wait word and wake. The bump is what makes a consumer that arrives
    ## AFTER it take the fast path and never park at all; the wake is gated inside
    ## `wakeAll` on the waiter count, so it costs a syscall only when somebody is
    ## genuinely parked.
    scheduleHook(slpBeforeObsSignal)
    discard addU64SeqCst(r.base, ObsOffSignals, 1)
    discard bumpAndWake(r.base, r.waitOff)

  proc countExhausted(r: ObsRing): ObsPublishResult {.inline.} =
    ## The substrate refused the append because the ring's tickets are used up
    ## (`prExhausted`: `nim-shm-queue`'s ticket counters never wrap, so a ring
    ## whose tickets are spent refuses the append instead of reusing a ticket). The
    ## ring is unchanged and the substrate counted no drop, but the observation is
    ## lost all the same, so this layer adds it to the drop counter that
    ## `windowCompleteness` reads (the same counter `drainOne` charges a forged
    ## record to). A window that lost a record must read `ccTruncated` (drops are
    ## counted and surfaced),
    ## whatever the reason it was lost. Producers add to the counter atomically,
    ## so this add is atomic too.
    discard addU64SeqCst(r.base, ObsRingOff + RingOffDropped, 1)
    oprDropped

  proc publish*(r: ObsRing; rec: openArray[byte]): ObsPublishResult =
    ## THE HOT PATH. One ticket CAS, one `memcpy`, one release store, one seq-cst
    ## fence and one 32-bit load. No syscall, no fsync, no blocking, no reply, and
    ## no way to fail the execution being observed.
    ##
    ## On a full ring this DROPS and the ring's atomic drop counter moves
    ## (`oprDropped`). It does not wait for a slot: the substrate offers a
    ## block-on-full policy and it is deliberately not used here, because blocking a
    ## monitored process to preserve an advisory record inverts the priority this
    ## whole component exists to enforce. A ring whose tickets are used up
    ## (`prExhausted`) loses the record too, and returns `oprDropped` with the
    ## drop counter moved, so the window reads `ccTruncated`.
    if not r.available: return oprUnavailable
    scheduleHook(slpBeforeObsPublish)
    let pr = r.ring.tryPush(rec)
    scheduleHook(slpAfterObsPublish)
    case pr
    of prOversize: return oprOversize
    of prDropped: return oprDropped
    of prExhausted: return r.countExhausted()
    of prConsumerGone: return oprDropped    # unreachable: this ring is drop-on-full
    of prPushed: discard
    # THE SIGNALLING RULE. See this module's header for why the emptiness test is
    # the consumer's idle token rather than a `tail - head` snapshot: only the
    # consumer knows it has decided to sleep, and a producer's own emptiness
    # snapshot is a lost wakeup waiting to happen. The CAS makes the claim
    # exclusive, so a burst of producers issues ONE signal between them.
    fullFence()
    if loadU32SeqCst(r.base, ObsOffIdle) != 0 and casU32(r.base, ObsOffIdle, 1, 0):
      r.signalConsumer()
    oprPublished

  proc publishForcedSignal*(r: ObsRing; rec: openArray[byte]): ObsPublishResult =
    ## THE NEGATIVE CONTROL, exported for the gate and for nothing else: the naive
    ## implementation that signals on EVERY append, which would restore the
    ## per-observation syscall this design exists to remove.
    ##
    ## It exists so the "signal only on the empty-to-non-empty transition" claim is
    ## measured against something rather than asserted: under an identical workload
    ## this arm makes one wake syscall per append and `publish` makes one per
    ## transition, and the two numbers are counted with the KERNEL's own counter.
    if not r.available: return oprUnavailable
    let pr = r.ring.tryPush(rec)
    case pr
    of prOversize: return oprOversize
    of prDropped: return oprDropped
    of prExhausted: return r.countExhausted()
    of prConsumerGone: return oprDropped
    of prPushed: discard
    scheduleHook(slpBeforeObsSignal)
    discard addU64SeqCst(r.base, ObsOffSignals, 1)
    let cur = waitWordValue(r.base, r.waitOff)
    publishValue(r.base, r.waitOff, cur + 1)
    discard wakeRaw(r.base, r.waitOff)      # UNCONDITIONAL: always a syscall
    oprPublished

  # --- the consumer ----------------------------------------------------------

  proc drainOne*(r: ObsRing; outBuf: var openArray[byte];
      outLen: var int): ObsDrainResult =
    ## SINGLE-consumer drain of the next ready ticket. A slot a producer is still
    ## writing reads as `odrEmpty` and is retried, never returned as garbage — that
    ## is the substrate's release-store publish protocol, and it is why "no torn
    ## records" is a property of the structure rather than of a checksum.
    ##
    ## **The producers are untrusted**: the ring is an untrusted channel, and the
    ## consumer validates what it reads. A published record whose stored length
    ## exceeds `maxRecordLen` is retired by the substrate without being copied; this
    ## layer then adds it to the ring's drop counter and returns `odrMalformed`, so
    ## one producer's forged length neither stalls the drain for every other
    ## producer nor lets the window that lost it read as complete. Pass a buffer of
    ## at least `maxRecordLen`: then `odrOverflowBuf` cannot happen, and no record
    ## can hold the drain by its length.
    outLen = 0
    if not r.available: return odrEmpty
    case r.ring.tryDrainOne(outBuf, outLen)
    of drEmpty: odrEmpty
    of drGot: odrGot
    of drOverflowBuf: odrOverflowBuf
    of drMalformed:
      # The drop counter is the one `windowCompleteness` reads. Producers add to
      # it atomically on a full ring, so the consumer's add must be atomic too.
      discard addU64SeqCst(r.base, ObsRingOff + RingOffDropped, 1)
      odrMalformed

  proc awaitRecord*(r: ObsRing; timeoutNs: int64 = 0;
      parks: ptr int = nil): ObsWaitResult =
    ## BLOCK until the ring is non-empty. **This is the whole "consumer MUST NOT
    ## poll" requirement in one procedure**: an idle consumer is parked in the
    ## kernel, consuming no CPU and costing zero wakeups, until a producer's
    ## empty-to-non-empty signal arrives.
    ##
    ## The protocol, and every step of it is load-bearing:
    ##
    ##   1. if the ring is already non-empty, return — NO syscall (the common case
    ##      for a busy daemon, and the reason a backlog costs nothing);
    ##   2. read the wait word's value;
    ##   3. publish the IDLE TOKEN and register as a waiter (both seq-cst) — this is
    ##      the consumer telling every producer "I have seen the ring empty and I am
    ##      about to sleep", and the token is what the signalling rule keys on;
    ##   4. FENCE, then re-check the ring: a record published before the token
    ##      became visible must not be slept through;
    ##   5. re-check the value: a signal that landed between 2 and 3 must not be
    ##      slept through either;
    ##   6. park against the value read in 2. The KERNEL's atomic compare-and-park
    ##      is the final guard — a signal landing between 5 and 6 bumps the value
    ##      and the park returns immediately rather than sleeping.
    ##
    ## `parks`, when non-nil, accumulates how many times the loop actually entered
    ## the kernel. That is the number the idle gate asserts is ZERO over a
    ## multi-second quiet window, and a polling implementation could not produce it.
    if not r.available: return owrUnavailable
    if not waitWordAvailable(): return owrUnavailable
    # THE PREFAULT (the hazard carried forward from the wait word). On macOS a park
    # on a page this process has not touched fails INSTANTLY with EFAULT, which
    # reads as "the primitive does not work" rather than as a paging detail. This
    # consumer reaches for `parkRaw` directly — the case `shm_lease/waitword` says
    # MUST prefault itself.
    #
    # BE HONEST ABOUT WHAT THIS CALL IS WORTH HERE: it is BELT AND BRACES, not the
    # guard. Removing it was mutation-tested and changed NOTHING, because the wait
    # word is faulted in three times over before any park — `attachObsRing` reads the
    # header magic, which is on the SAME page (asserted structurally in
    # `tests/test_shm_lease_obsring.nim`), and steps 2 and 3 below load the value and
    # RMW the waiter count. The call stays because it makes the requirement explicit
    # and survives a future reordering of those steps; the claim that it is
    # load-bearing here would be false, and such a claim must be checked by
    # mutation rather than assumed.
    prefaultWaitWord(r.base, r.waitOff)
    while true:
      if r.pendingCount() > 0: return owrReady        # step 1 — no syscall
      let v = waitWordValue(r.base, r.waitOff)        # step 2
      scheduleHook(slpBeforeObsIdlePublish)
      storeU32SeqCst(r.base, ObsOffIdle, 1)                       # step 3
      discard addU32SeqCst(r.base, r.waitOff + WwOffWaiters, 1)
      fullFence()                                     # step 4 — the Dekker pair
      if r.pendingCount() > 0:
        discard subU32SeqCst(r.base, r.waitOff + WwOffWaiters, 1)
        storeU32SeqCst(r.base, ObsOffIdle, 0)
        return owrReady
      if loadU32SeqCst(r.base, r.waitOff + WwOffValue) != v:      # step 5
        discard subU32SeqCst(r.base, r.waitOff + WwOffWaiters, 1)
        storeU32SeqCst(r.base, ObsOffIdle, 0)
        continue
      scheduleHook(slpBeforeObsConsumerPark)
      let wr = parkRaw(r.base, r.waitOff, v, timeoutNs)           # step 6
      discard subU32SeqCst(r.base, r.waitOff + WwOffWaiters, 1)
      storeU32SeqCst(r.base, ObsOffIdle, 0)
      if not parks.isNil: inc parks[]
      case wr
      of wrTimedOut:
        if r.pendingCount() > 0: return owrReady
        return owrTimedOut
      of wrUnavailable, wrError:
        return owrUnavailable
      else:
        discard   # woken (possibly spuriously): the loop re-validates

  proc storedPointerCheck*(r: ObsRing): bool =
    ## Position-independence audit: no 8-byte-aligned word in the header, the wait
    ## block or the ring header may fall inside THIS mapping's address window, which
    ## is what a leaked absolute pointer would look like. A HEURISTIC, exactly as
    ## the lease and wait segments' checks are (a record payload could in principle
    ## collide with an address, which is why the slot area is excluded and why the
    ## primary proof is the differing-bases gate).
    if not r.available: return false
    let lo = cast[uint](r.base)
    let hi = lo + uint(r.size)
    var off = 0
    while off + 8 <= ObsRingOff + 24:
      let w = uint(loadU64Relaxed(r.base, off))
      if w >= lo and w < hi: return false
      off += 8
    true

else:
  # --- portable no-op arm ------------------------------------------------------
  #
  # Compiles everywhere, reports unavailable everywhere. WINDOWS LANDS HERE, and the
  # gap is RECORDED rather than silently omitted: `just lint` cross-checks this arm
  # with `nim check --os:windows`, so the "reports unavailable elsewhere" promise
  # cannot bit-rot. The intended Windows design is a
  # file-backed `CreateFileMappingW` region plus per-slot named auto-reset events,
  # with the 64 KiB ALLOCATION GRANULARITY (not the page size) governing any fixed
  # base.
  type
    ShmBase = ptr UncheckedArray[byte]
    ObsRing* = object
      available*: bool
      isOwner*: bool
      path*: string
      base*: ShmBase
      size*: int
      capacity*: int
      maxRecordLen*: int
      waitOff*: int

  proc obsSegmentSize*(capacity, maxRecordLen: int): int =
    ObsRingOff + 24 + capacity * (16 + maxRecordLen)
  proc createObsRing*(path: string; capacity, maxRecordLen: int): ObsRing =
    ObsRing(available: false, isOwner: true, path: path, capacity: capacity,
      maxRecordLen: maxRecordLen, waitOff: ObsWaitOff)
  proc attachObsRing*(path: string; wantBase: pointer = nil): ObsRing =
    ObsRing(available: false, path: path, waitOff: ObsWaitOff)
  proc detach*(r: var ObsRing) = discard
  proc mappedBase*(r: ObsRing): pointer = nil
  proc acceptedCount*(r: ObsRing): uint64 = 0
  proc drainedCount*(r: ObsRing): uint64 = 0
  proc droppedCount*(r: ObsRing): uint64 = 0
  proc pendingCount*(r: ObsRing): uint64 = 0
  proc signalCount*(r: ObsRing): uint64 = 0
  proc windowCompleteness*(r: ObsRing; dropsAtWindowStart: uint64;
    drainStalled: bool = false): CaptureCompleteness = ccTruncated
  proc headSlotReady*(r: ObsRing): bool = false
  proc drainStallVerdict*(d: var DrainStallDetector; r: ObsRing;
    nowNs: int64): DrainStallVerdict = dsFlowing
  proc reserveTicketWithoutPublish*(r: ObsRing): bool = false
  proc registerConsumer*(r: ObsRing): ObsRegisterResult = orrUnavailable
  proc deregisterConsumer*(r: ObsRing) = discard
  proc consumerVerdict*(r: ObsRing): AnchorVerdict = avNoOwner
  proc consumerAttached*(r: ObsRing): bool = false
  proc consumerIdle*(r: ObsRing): bool = false
  proc publish*(r: ObsRing; rec: openArray[byte]): ObsPublishResult = oprUnavailable
  proc publishForcedSignal*(r: ObsRing;
    rec: openArray[byte]): ObsPublishResult = oprUnavailable
  proc drainOne*(r: ObsRing; outBuf: var openArray[byte];
      outLen: var int): ObsDrainResult =
    outLen = 0
    odrEmpty
  proc awaitRecord*(r: ObsRing; timeoutNs: int64 = 0;
    parks: ptr int = nil): ObsWaitResult = owrUnavailable
  proc storedPointerCheck*(r: ObsRing): bool = true
