## THE EPOCH HORIZON — the arbiter's fence, its commit record and its answers
## must keep working past the point where a 32-bit epoch would wrap.
##
## Property protected. Every role acquisition mints `epoch + 1`, and three
## things rest on that number only ever increasing:
##
##   * the COMBINE SEQUENCE: a ledger entry is effective iff its stamp is
##     `<= cseq`, so a stamp a round wrote but never committed must compare
##     ABOVE `cseq`;
##   * the FENCE: the raise pass restamps every entry whose stamp is below the
##     new epoch, which is what invalidates the previous owner's CASes;
##   * the ANSWER: the waiter's value word moves to the answering epoch, and
##     the waiter only notices a value that differs from the one it parked on.
##
## The epoch used to be 32 bits with no rule for what happens at 2^32. At the
## measured 78–111k grants/s that is hours to days of uptime, not a
## theoretical limit. Past it, the next epoch is 0: `repairSequence` refuses to
## record epoch 0, so `cseq` froze at 2^32 - 1, every later stamp compared
## `<=` it and counted as effective before any commit, and the raise pass
## stopped fencing anything. `RunQuota-Shared-Memory-Structures.md`
## §"The epoch never wraps" now states the rule these tests hold the code to.
##
## Recorded as reprobuild-pm
## `issues/2026-11-12-32-bit-epochs-with-no-wraparound-rule-unadopted-arbiter.md`.
##
## FAST-FORWARDING, AND WHY IT IS NOT A MOCK. Reaching 2^32 by running rounds
## takes about eleven hours at the measured rate, so each test starts from
## the state that many committed rounds leave behind and runs the real
## arbiter from there. The words written are exactly the ones `tryCombine`
## writes at the end of a committed round that answered nobody: the role
## word unowned and committed at epoch E, `cseq = E`, and every ledger entry
## raised to `[E, none]` by the raise pass. They are written through the
## library's own encoders (`roleWord`, `ledgerWord`) at the library's own
## offsets, so the starting state is a reachable one and not a hand-built
## approximation of one. Nothing else is stubbed: real file-backed
## `mmap(MAP_SHARED)` segments, the shipping `tryCombine`, `publishRequest`,
## `collectAnswer` and `releaseGrant`. Two clients in one process are two
## clients, for the reason `test_shm_lease_arbiter.nim` gives.
##
## The fenced-round test needs the deterministic schedule hooks (it pauses a
## combiner at its commit CAS), so this file is built with
## `-d:shmLeaseScheduleHooks`, like `test_shm_lease_kill_injection.nim`.

import std/[os, posix, unittest]
import shm_lease

static: doAssert scheduleHooksEnabled, "expected -d:shmLeaseScheduleHooks"

const
  Cap = vec(4, 16, 4, 40)
  Slots = 4
  Wrap32 = 0x1_0000_0000'u64     ## the first epoch a 32-bit field cannot hold

var tmpCounter = 0
proc freshPath(tag: string): string =
  inc tmpCounter
  getTempDir() / ("shmlease-horizon-" & tag & "-" & $getpid() & "-" &
    $tmpCounter & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

proc newSeg(tag: string): (string, ShmLease) =
  let path = freshPath(tag)
  var l = createLeaseSegment(path, [Cap], requestSlots = Slots)
  doAssert l.available
  (path, l)

proc mkClient(l: ShmLease; slot: int): ArbiterClient =
  result = l.arbiterClient(slot)
  doAssert result.registerSlot(slot)

type EpochT = typeof(roleEpoch(0'u64))
  ## The library's epoch type, so the fast-forward goes through its encoders
  ## whatever width they take.

proc u64At(v: ArbiterView; off: int): ptr uint64 =
  cast[ptr uint64](addr v.base[off])

proc fastForward(v: ArbiterView; e: uint64) =
  ## Leave the segment as `e` committed rounds that answered nobody leave it.
  ## See the header: these are the words `tryCombine`'s own steps 3, 5, 6 and
  ## 9 write, through the library's encoders.
  for i in 0 ..< v.slotCount:
    atomicStoreN(u64At(v, v.slotOffset(i) + RqOffLedger), ledgerWord(EpochT(e), ldNone),
      ATOMIC_RELEASE)
  atomicStoreN(u64At(v, v.seqOff), e, ATOMIC_RELEASE)
  var cur = v.roleSnapshot()
  doAssert v.casRoleWord(cur, roleWord(RoleNoOwner, EpochT(e), true))

proc grantCycle(c: var ArbiterClient; want: ResourceVec): CombineRound =
  ## One real request -> round -> collect -> release cycle.
  doAssert c.publishRequest(want) == psPublished
  check c.tryCombine(result) == cbCommitted
  check c.collectAnswer() == ansGranted
  check c.releaseGrant()

suite "the epoch horizon: past 2^32 - 1 the arbiter still fences and commits":
  test "the epoch and the combine sequence keep increasing across 2^32":
    let (path, l) = newSeg("monotone")
    defer: cleanup(path)
    var a = mkClient(l, 0)
    let v = a.view
    fastForward(v, Wrap32 - 2)
    var last = Wrap32 - 2
    for i in 0 ..< 4:
      let r = a.grantCycle(vec(1, 1, 1, 1))
      # Each acquisition mints exactly one more than the last, with no wrap,
      # and the commit moves `cseq` to it.
      check uint64(r.epoch) == last + 1
      check uint64(v.combineSeq()) == last + 1
      check uint64(roleEpoch(v.roleSnapshot())) == last + 1
      last = last + 1
    check last == Wrap32 + 2
    check v.heldSum() == vec(0, 0, 0, 0)
    var lv = l
    lv.detach()

  test "a grant stamped by an uncommitted round is NOT effective, and the fence discards it":
    # The issue's over-admission path. A combines at an epoch past 2^32 and is
    # paused at its commit CAS with its grant stamped. Until that CAS lands the
    # grant must not count as held. B then steals the role; its raise pass must
    # discard A's proposal and its own round must decide the board afresh, so
    # A's commit fails and the only grant left is one a COMMITTED round made.
    let (path, l) = newSeg("fence")
    defer: cleanup(path)
    var a = mkClient(l, 0)
    var b = mkClient(l, 1)
    let v = a.view
    # Two real cycles, at 2^32 - 1 and 2^32, so the board has crossed the
    # boundary through the arbiter itself. (Starting one epoch later would ask
    # slot 0, never answered and so parked on 0, to be answered at 2^32 — whose
    # low 32 bits are 0: the collision the last test in this suite covers.)
    fastForward(v, Wrap32 - 2)
    discard a.grantCycle(vec(1, 1, 1, 1))
    discard a.grantCycle(vec(1, 1, 1, 1))  # crosses: this round's epoch is 2^32
    let crossed = uint64(v.combineSeq())
    check crossed == Wrap32

    var heldAtCommit = vec(9, 9, 9, 9)
    var bStatus = cbUnavailable
    var bRound: CombineRound
    var paused = false
    var hook = proc (p: SchedulePoint) {.gcsafe, raises: [].} =
      {.cast(gcsafe).}:
        if p != slpBeforeCommitCas or paused: return
        paused = true                # B's own commit CAS must not re-enter
        heldAtCommit = v.heldSum()
        b.stealAfterNs = 0
        discard b.tryCombine(bRound) # first sighting arms the detector
        bStatus = b.tryCombine(bRound)
    check a.publishRequest(Cap) == psPublished
    check b.publishRequest(Cap) == psPublished
    var aRound: CombineRound
    setScheduleHook(hook)
    let aStatus = a.tryCombine(aRound)
    setScheduleHook(nil)

    check paused
    check uint64(aRound.epoch) == crossed + 1
    # THE CORE OF THE ISSUE: A's grant is stamped and uncommitted, so it holds
    # nothing. With a frozen `cseq` it compared `<=` and counted as held.
    check heldAtCommit == vec(0, 0, 0, 0)
    # The steal fenced A out and committed a round of its own at the next epoch.
    check bStatus == cbCommitted
    check bRound.stolen
    check uint64(bRound.epoch) == crossed + 2
    check aStatus == cbFenced
    check uint64(v.combineSeq()) == crossed + 2
    # B's round decided in arrival order, so A (older) was granted — by B's
    # COMMITTED round, at B's epoch, not by A's discarded one.
    check uint64(ledgerEpoch(v.ledgerAt(0))) == crossed + 2
    check ledgerDec(v.ledgerAt(0)) == ldGrant
    check ledgerDec(v.ledgerAt(1)) == ldNone
    check a.collectAnswer() == ansGranted
    check b.collectAnswer() == ansNone
    check v.heldSum() == Cap
    var lv = l
    lv.detach()

  test "a request whose wait value would not move is still answered":
    # The waiter's value word is 32 bits however wide the epoch is, so an epoch
    # past 2^32 can share its low 32 bits with the value a waiter parked on:
    # here slot 0 was last answered at epoch 6, then sat idle for 2^32 rounds.
    # Answering at epoch 2^32 + 6 would write 6 over 6, the waiter's word would
    # not move, and the publisher would read the unchanged word as "already
    # published". The answer must still arrive, within one extra round.
    let (path, l) = newSeg("valuecollide")
    defer: cleanup(path)
    let v0 = l.arbiterView()
    atomicStoreN(cast[ptr uint32](addr v0.base[v0.slotOffset(0) + RqOffValue]),
      6'u32, ATOMIC_RELEASE)
    fastForward(v0, Wrap32 + 5)       # the next acquisition mints 2^32 + 6
    var a = mkClient(l, 0)
    check a.baseVal == 6'u32
    check a.publishRequest(vec(1, 1, 1, 1)) == psPublished
    var r: CombineRound
    # The round at 2^32 + 6 must decide nothing for this slot (its answer would
    # not move the word), so it stamps nothing and hands the role back
    # uncommitted: `cseq` does not move and no grant is held.
    check a.tryCombine(r) == cbNoWork
    check r.epoch == Wrap32 + 6
    check not a.view.answerArrived(0)
    check ledgerDec(a.view.ledgerAt(0)) == ldNone
    check a.view.combineSeq() == Wrap32 + 5
    check a.view.heldSum() == vec(0, 0, 0, 0)
    # The next round mints 2^32 + 7, whose low 32 bits differ, and answers.
    check a.tryCombine(r) == cbCommitted
    check r.epoch == Wrap32 + 7
    check a.view.answerArrived(0)
    check a.view.valueAt(0) == 7'u32
    check a.collectAnswer() == ansGranted
    check a.view.heldSum() == vec(1, 1, 1, 1)
    check a.releaseGrant()
    var lv = l
    lv.detach()

suite "the epoch horizon: at EpochMax the arbiter stops rather than wrap":
  test "no round is minted past EpochMax; held grants can still be released":
    # The rule the widening comes with. The fence and the commit record are
    # only sound while the epoch increases, so at the last representable epoch
    # the arbiter refuses to acquire (fail-closed) instead of minting 0. What
    # must keep working is giving capacity back.
    let (path, l) = newSeg("exhausted")
    defer: cleanup(path)
    var a = mkClient(l, 0)
    var b = mkClient(l, 1)
    let v = a.view
    fastForward(v, EpochMax - 1)
    check a.publishRequest(vec(1, 1, 1, 1)) == psPublished
    var r: CombineRound
    check a.tryCombine(r) == cbCommitted   # the last round there will be
    check r.epoch == EpochMax
    check v.combineSeq() == EpochMax
    check a.collectAnswer() == ansGranted

    check b.publishRequest(vec(1, 1, 1, 1)) == psPublished
    let before = v.roleSnapshot()
    var rb: CombineRound
    check b.tryCombine(rb) == cbEpochExhausted
    check rb.status == cbEpochExhausted
    check v.roleSnapshot() == before       # nothing was acquired or minted
    check roleEpoch(v.roleSnapshot()) == EpochMax
    check b.collectAnswer() == ansNone     # and nothing was admitted
    check v.heldSum() == vec(1, 1, 1, 1)

    check a.releaseGrant()
    check v.heldSum() == vec(0, 0, 0, 0)
    check v.budgetCache() == Cap
    check b.tryCombine(rb) == cbEpochExhausted   # still refused, still no wrap
    check v.combineSeq() == EpochMax
    var lv = l
    lv.detach()
