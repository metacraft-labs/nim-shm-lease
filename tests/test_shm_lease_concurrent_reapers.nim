## **Two reapers never run a pass at once, so neither wipes a live registration.**
## Built with `-d:shmLeaseScheduleHooks --threads:on`.
##
## The defect (reprobuild-pm `issues/2026-11-29-two-shm-reapers-running-at-once-
## wipe-a-live-clients-fresh-registration-and-request.md`): two `Reclaimer`s both
## qualify one abandoned slot; reaper A frees it, live client C registers and
## publishes there, and reaper B — paused after it qualified the slot — resumes
## and does its plain clearing stores and its `rqFree` release-store over C. C
## then believes it owns a pending request that no longer exists. The fix the
## spec settles (reprobuild-pm `spec/RunQuota-Shared-Memory-Structures.md`
## §"What a pass does, and why dying inside one costs nothing"): a pass runs only
## under the segment's reaper lock, an exclusive `flock` the OS releases when its
## holder dies, and a reaper that cannot take it skips the pass.
##
## What each suite establishes:
##
##   * the issue's own schedule, B paused inside its pass at
##     `slpBeforeReclaimEpoch` while A runs a full pass and C tries to register:
##     A's pass is skipped and stores nothing, C cannot register until B has
##     freed the slot, and no live registration is ever wiped;
##   * the same schedule with `rmNoReaperLock` on both reapers reproduces the
##     wipe — the negative control that shows the first case can see the defect;
##   * the sequential schedule (no overlap) leaves C alone, before and after;
##   * the lock excludes a reaper in ANOTHER PROCESS that is paused mid-pass, and
##     is given back by the OS when such a reaper is SIGKILLed mid-pass;
##   * a segment path that was removed or replaced by another file makes a pass
##     skip, store nothing, and record no grace observation.
##
## MOCKS: none. Every dead owner is a real forked process killed by a real
## SIGKILL, every reaper in another process is a real forked process, and the
## lock is the real `flock` on the real segment file. Pausing inside a pass uses
## the library's own schedule-hook seam (`-d:shmLeaseScheduleHooks`), which
## pauses the code under test at a real point rather than replacing any of it.

import std/[os, posix, unittest]
import shm_lease
import shm_lease/hooks

when not defined(shmLeaseScheduleHooks):
  {.error: "build this test with -d:shmLeaseScheduleHooks: it pauses passes at the schedule hooks".}

proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

const
  Cap = vec(8, 64, 8, 100)
  W = vec(1, 4, 1, 10)

var tmpCounter = 0
proc freshPath(tag: string): string =
  inc tmpCounter
  getTempDir() / ("shmlease-cr-" & tag & "-" & $getpid() & "-" & $tmpCounter & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

proc segmentWithDeadOwner(path: string; deadPid: var uint64): ShmLease =
  ## A segment whose slot 1 is registered (idle) by a process that was then
  ## SIGKILLed: an abandoned registration that holds no grant, which a pass
  ## clears with plain stores and no CAS — the shape the issue reproduced with.
  result = createLeaseSegment(path, [Cap], requestSlots = 4)
  doAssert result.available
  let pid = fork()
  if pid == 0:
    var l2 = attachLeaseSegment(path)
    var c = l2.arbiterClient(1)
    if not c.registerSlot(1): cExit(3)
    discard kill(getpid(), SIGKILL)
    cExit(9)
  doAssert pid > 0
  var st: cint
  doAssert waitpid(pid, st, 0) == pid
  doAssert WIFSIGNALED(st) and WTERMSIG(st) == SIGKILL
  deadPid = uint64(pid)
  let v = result.arbiterView()
  doAssert stateOf(v.stateAt(1)) == rqIdle
  doAssert v.slotOwnerPid(1) == deadPid

proc snapshot(v: ArbiterView): seq[uint64] =
  ## Every word a pass could store to: the reclamation epoch, the budget cache,
  ## and every word of every slot. Equal snapshots around a pass mean that pass
  ## stored nothing (or stored back exactly what was there, which no step does).
  result.add v.reclaimEpoch()
  result.add packVec(v.budgetCache())
  for i in 0 ..< v.slotCount:
    result.add [v.stateAt(i), v.ledgerAt(i), v.wantAt(i), v.ticketAt(i),
      v.outcomeAt(i), v.slotOwnerPid(i), v.slotOwnerStart(i),
      uint64(v.valueAt(i)), uint64(v.waitersAt(i))]

type GraceTimers = tuple
  seen: array[MaxRequestSlots, bool]
  lastState: array[MaxRequestSlots, uint64]
  lastLedger: array[MaxRequestSlots, uint64]
  lastNs: array[MaxRequestSlots, int64]

proc timers(rc: Reclaimer): GraceTimers =
  (rc.seen, rc.lastState, rc.lastLedger, rc.lastNs)

# ---------------------------------------------------------------------------
# The issue's schedule: B paused at `slpBeforeReclaimEpoch`, inside its pass,
# after it has qualified slot 1 and before its clearing stores.
# ---------------------------------------------------------------------------

type Inside = object
  fired: bool
  aSkip: ReclaimSkip
  aReclaimed: int
  aStoredNothing: bool
  aTimersUntouched: bool
  stateAfterA: RequestState
  pidAfterA: uint64
  cRegistered: bool
  cPublish: PublishStatus

var gA: ptr Reclaimer
var gC: ptr ArbiterClient
var gInside: Inside

proc nestedAtEpoch(p: SchedulePoint) {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if p != slpBeforeReclaimEpoch or gInside.fired: return
    gInside.fired = true
    let v = gA[].view
    let before = snapshot(v)
    let t0 = timers(gA[])
    let r = gA[].reclaimPass()
    gInside.aSkip = r.skip
    gInside.aReclaimed = r.reclaimed
    gInside.aStoredNothing = snapshot(v) == before
    gInside.aTimersUntouched = timers(gA[]) == t0
    gInside.stateAfterA = stateOf(v.stateAt(1))
    gInside.pidAfterA = v.slotOwnerPid(1)
    gInside.cRegistered = gC[].registerSlot(1)
    if gInside.cRegistered:
      gInside.cPublish = gC[].publishRequest(W)

type Schedule = object
  inside: Inside
  bSkip: ReclaimSkip
  bReclaimed: int
  stateAfterB: RequestState
  pidAfterB: uint64
  wantAfterB: uint64
  deadPid: uint64

proc runIssueSchedule(path: string; mutations: ReclaimMutations;
    l: var ShmLease; a, b: var Reclaimer; c: var ArbiterClient): Schedule =
  l = segmentWithDeadOwner(path, result.deadPid)
  let v = l.arbiterView()
  a = newReclaimer(v, graceNs = 0, mutations = mutations)
  b = newReclaimer(v, graceNs = 0, mutations = mutations)
  # One pass each starts both grace clocks; with grace 0 the next pass acts.
  doAssert a.reclaimPass().action[1] == saGrace
  doAssert b.reclaimPass().action[1] == saGrace
  c = l.arbiterClient(1)
  gA = addr a
  gC = addr c
  gInside = Inside()
  setScheduleHook(nestedAtEpoch)
  let rb = b.reclaimPass()
  setScheduleHook(nil)
  result.inside = gInside
  result.bSkip = rb.skip
  result.bReclaimed = rb.reclaimed
  result.stateAfterB = stateOf(v.stateAt(1))
  result.pidAfterB = v.slotOwnerPid(1)
  result.wantAfterB = v.wantAt(1)
  echo "    inside B: A skip=", result.inside.aSkip, " reclaimed=",
    result.inside.aReclaimed, " state=", result.inside.stateAfterA,
    " C register=", result.inside.cRegistered,
    (if result.inside.cRegistered: " publish=" & $result.inside.cPublish else: "")
  echo "    after B: skip=", result.bSkip, " reclaimed=", result.bReclaimed,
    " state=", result.stateAfterB, " pid=", result.pidAfterB, " want=",
    result.wantAfterB, " (C is live pid ", getpid(), ")"

suite "two reapers and a live registrant (the issue's schedule)":
  test "a reaper paused inside its pass excludes the other, and no live registration is wiped":
    let path = freshPath("issue")
    defer: cleanup(path)
    var l: ShmLease
    var a, b: Reclaimer
    var c: ArbiterClient
    let s = runIssueSchedule(path, {}, l, a, b, c)
    let v = l.arbiterView()
    check s.inside.fired
    # A could not take the lock B holds, so A's pass did not run: it stored
    # nothing to the segment and recorded no grace observation.
    check s.inside.aSkip == rsLockBusy
    check s.inside.aReclaimed == 0
    check s.inside.aStoredNothing
    check s.inside.aTimersUntouched
    check s.inside.stateAfterA == rqIdle
    check s.inside.pidAfterA == s.deadPid
    # So the slot was not free while B was clearing it, and C could not take it.
    check not s.inside.cRegistered
    check a.stats.passesSkipped == 1'u64
    # B finished the slot.
    check s.bSkip == rsRan
    check s.bReclaimed == 1
    check s.stateAfterB == rqFree
    check s.pidAfterB == 0'u64

    # Now C registers and publishes, and further passes by BOTH reapers leave it
    # alone: the anchor is live.
    check c.registerSlot(1)
    check c.publishRequest(W) == psPublished
    for rc in [addr a, addr b]:
      let r = rc[].reclaimPass()
      check r.skip == rsRan
      check r.reclaimed == 0
      check r.action[1] == saLive
    check stateOf(v.stateAt(1)) == rqPending
    check v.slotOwnerPid(1) == uint64(getpid())
    check v.wantAt(1) == packVec(W)
    l.detach()

  test "negative control: without the reaper lock the paused reaper wipes the live registration":
    # `rmNoReaperLock` on both reapers is the code before the fix. The same
    # schedule must reproduce the wipe, or the case above proves nothing.
    let path = freshPath("nolock")
    defer: cleanup(path)
    var l: ShmLease
    var a, b: Reclaimer
    var c: ArbiterClient
    let s = runIssueSchedule(path, {rmNoReaperLock}, l, a, b, c)
    check s.inside.fired
    check s.inside.aSkip == rsRan
    check s.inside.aReclaimed == 1
    check s.inside.cRegistered
    check s.inside.cPublish == psPublished
    check s.bReclaimed == 1
    # THE WIPE: C is live and believes it owns slot 1 with a pending request.
    check s.stateAfterB == rqFree
    check s.pidAfterB == 0'u64
    check s.wantAfterB == 0'u64
    l.detach()

  test "control: sequential reapers leave the new registrant alone":
    let path = freshPath("seq")
    defer: cleanup(path)
    var deadPid: uint64
    var l = segmentWithDeadOwner(path, deadPid)
    let v = l.arbiterView()
    var a = newReclaimer(v, graceNs = 0)
    var b = newReclaimer(v, graceNs = 0)
    discard a.reclaimPass()
    discard b.reclaimPass()
    let ra = a.reclaimPass()
    check ra.skip == rsRan
    check ra.reclaimed == 1
    check stateOf(v.stateAt(1)) == rqFree
    var c = l.arbiterClient(1)
    check c.registerSlot(1)
    check c.publishRequest(W) == psPublished
    let rb = b.reclaimPass()
    check rb.skip == rsRan
    check rb.reclaimed == 0
    check rb.action[1] == saLive
    check stateOf(v.stateAt(1)) == rqPending
    check v.slotOwnerPid(1) == uint64(getpid())
    check v.wantAt(1) == packVec(W)
    l.detach()

# ---------------------------------------------------------------------------
# Across processes: the lock is held by a reaper paused in another process, and
# given back by the OS when that reaper dies.
# ---------------------------------------------------------------------------

var gReadyFd, gGoFd: cint
var gChildArmed: bool

proc pauseAtEpoch(p: SchedulePoint) {.gcsafe, raises: [].} =
  ## In the child reaper: announce "inside the pass, holding the lock", then
  ## block until the parent says go.
  {.cast(gcsafe).}:
    if p != slpBeforeReclaimEpoch or not gChildArmed: return
    gChildArmed = false
    var b = 'r'
    discard write(gReadyFd, addr b, 1)
    discard read(gGoFd, addr b, 1)

proc dieAtEpoch(p: SchedulePoint) {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    if p != slpBeforeReclaimEpoch or not gChildArmed: return
    discard kill(getpid(), SIGKILL)

proc forkReaper(path: string; hook: ScheduleHook; readyW, goR: cint): Pid =
  ## A reaper in a child process: attaches the segment itself, starts its grace
  ## clock with an unhooked pass, then runs one hooked pass. Exits with the
  ## number of slots that pass reclaimed, or 100 + the skip reason.
  result = fork()
  if result == 0:
    var l2 = attachLeaseSegment(path)
    if not l2.available: cExit(90)
    var rc = newReclaimer(l2.arbiterView(), graceNs = 0)
    if rc.reclaimPass().skip != rsRan: cExit(91)
    gReadyFd = readyW
    gGoFd = goR
    gChildArmed = true
    setScheduleHook(hook)
    let r = rc.reclaimPass()
    setScheduleHook(nil)
    cExit(if r.skip != rsRan: cint(100 + ord(r.skip)) else: cint(r.reclaimed))
  doAssert result > 0

suite "the reaper lock across processes":
  test "a reaper paused mid-pass in another process makes this process's pass skip":
    let path = freshPath("xproc")
    defer: cleanup(path)
    var deadPid: uint64
    var l = segmentWithDeadOwner(path, deadPid)
    let v = l.arbiterView()
    var p = newReclaimer(v, graceNs = 0)
    discard p.reclaimPass()             # this reaper's clock is running too
    var ready, go: array[2, cint]
    doAssert pipe(ready) == 0 and pipe(go) == 0
    let child = forkReaper(path, pauseAtEpoch, ready[1], go[0])
    defer: discard kill(child, SIGKILL)
    var b: char
    check read(ready[0], addr b, 1) == 1     # the child is inside its pass

    let before = snapshot(v)
    let t0 = timers(p)
    let r = p.reclaimPass()
    check r.skip == rsLockBusy
    check r.reclaimed == 0
    check snapshot(v) == before
    check timers(p) == t0
    # `reclaimUntilQuiet` stops at the first skipped pass rather than spinning.
    let q = p.reclaimUntilQuiet()
    check q.skip == rsLockBusy
    check p.stats.passesSkipped == 2'u64
    check stateOf(v.stateAt(1)) == rqIdle
    check v.slotOwnerPid(1) == deadPid

    b = 'g'
    check write(go[1], addr b, 1) == 1
    var st: cint
    check waitpid(child, st, 0) == child
    check WIFEXITED(st)
    check WEXITSTATUS(st) == 1          # the child's pass reclaimed slot 1
    check stateOf(v.stateAt(1)) == rqFree
    let after = p.reclaimPass()
    check after.skip == rsRan           # the child's close released the lock
    for fd in [ready[0], ready[1], go[0], go[1]]: discard close(fd)
    l.detach()

  test "a reaper SIGKILLed mid-pass gives the lock up, and the next pass finishes its slot":
    let path = freshPath("death")
    defer: cleanup(path)
    var deadPid: uint64
    var l = segmentWithDeadOwner(path, deadPid)
    let v = l.arbiterView()
    var p = newReclaimer(v, graceNs = 0)
    discard p.reclaimPass()
    var ready, go: array[2, cint]
    doAssert pipe(ready) == 0 and pipe(go) == 0
    let child = forkReaper(path, dieAtEpoch, ready[1], go[0])
    var st: cint
    check waitpid(child, st, 0) == child
    check WIFSIGNALED(st) and WTERMSIG(st) == SIGKILL   # died inside its pass
    # It died after qualifying slot 1 and before any store to it.
    check stateOf(v.stateAt(1)) == rqIdle
    check v.slotOwnerPid(1) == deadPid
    let r = p.reclaimPass()
    check r.skip == rsRan               # the OS released the dead reaper's lock
    check r.reclaimed == 1
    check stateOf(v.stateAt(1)) == rqFree
    var c = l.arbiterClient(1)
    check c.registerSlot(1)
    for fd in [ready[0], ready[1], go[0], go[1]]: discard close(fd)
    l.detach()

# ---------------------------------------------------------------------------
# A path that no longer names the mapped file: no lock that excludes anyone can
# be taken, so the pass skips.
# ---------------------------------------------------------------------------

suite "a pass skips when the segment file cannot be locked":
  test "removed, replaced, or absent from the view: skipped, nothing stored, no grace observation":
    let path = freshPath("moved")
    let moved = path & ".moved"
    defer:
      cleanup(path)
      cleanup(moved)
    var deadPid: uint64
    var l = segmentWithDeadOwner(path, deadPid)
    let v = l.arbiterView()
    var a = newReclaimer(v, graceNs = 0)
    discard a.reclaimPass()             # A's clock is running; its next pass acts
    var b = newReclaimer(v, graceNs = 0) # B has never looked
    let before = snapshot(v)
    let ta = timers(a)
    let tb = timers(b)

    moveFile(path, moved)
    let r1 = a.reclaimPass()
    check r1.skip == rsNoSegmentFile
    check b.reclaimPass().skip == rsNoSegmentFile
    check snapshot(v) == before

    writeFile(path, "a different file under the segment's name")
    let r2 = a.reclaimPass()
    check r2.skip == rsSegmentReplaced
    check b.reclaimPass().skip == rsSegmentReplaced
    check snapshot(v) == before
    check timers(a) == ta
    check timers(b) == tb

    # A view that names no file at all never runs a pass unlocked.
    var noPath = v
    noPath.segPath = ""
    var n = newReclaimer(noPath, graceNs = 0)
    check n.reclaimPass().skip == rsNoSegmentFile
    check n.reclaimPass().skip == rsNoSegmentFile
    check snapshot(v) == before
    # An unavailable view has no segment at all: the pass reports a skip, never
    # `rsRan` (the enum's zero value), so a caller is not told a pass ran.
    var u = newReclaimer(ArbiterView(available: false), graceNs = 0)
    let ru = u.reclaimPass()
    check ru.skip == rsNoSegmentFile
    check u.stats.passes == 0'u64
    check u.stats.passesSkipped == 1'u64
    check u.reclaimUntilQuiet().skip == rsNoSegmentFile

    removeFile(path)
    moveFile(moved, path)
    # B's skipped passes recorded nothing, so its first pass that runs is its
    # FIRST SIGHTING of slot 1 and starts the grace clock rather than acting.
    let rb = b.reclaimPass()
    check rb.skip == rsRan
    check rb.action[1] == saGrace
    check rb.reclaimed == 0
    # A's observation from before the skips still stands, so A acts.
    let ra = a.reclaimPass()
    check ra.skip == rsRan
    check ra.reclaimed == 1
    check stateOf(v.stateAt(1)) == rqFree
    check a.stats.passesSkipped == 2'u64
    check b.stats.passesSkipped == 2'u64
    l.detach()
