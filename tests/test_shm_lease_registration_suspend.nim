## **A registrant stopped just after its slot claim keeps its slot.**
## Built with `-d:shmLeaseScheduleHooks --threads:on`.
##
## `registerSlot` CASes the slot's state word `free → idle` and only then stores
## the owner pid and start time (`arbiter.nim`). Between the two the slot is
## claimed with an anchor of zero, which `anchorVerdict` reads as `avNoOwner`,
## and the reaper's rule is "the anchor is not `avLive` and the words have been
## unchanged for the grace" (`reclaim.nim`). Elapsed time does not show that a
## registrant will never resume: one stopped in that window (SIGSTOP, cgroup
## throttling, an overloaded host) for longer than the grace has its slot freed,
## a second client registers there, and when the first resumes it finishes its
## registration over the second's. Two live clients then believe they own one
## slot. `test_shm_lease_reclaim.nim` suite "the grace is what stops a pass
## judging a two-step write" covers passes within the grace only.
##
## MOCKS: none. The registrant is a real forked process stopped by a real
## `SIGSTOP` at the seam `setSlotClaimHook` (compiled only with
## `-d:shmLeaseScheduleHooks`), which runs right after the claim CAS. The seam
## names the point "the slot is claimed", not the two-step write, so it stays
## meaningful under a fix that claims and records the owner in one step.
##
## STATUS: the stopped case is a strict EXPECTED FAILURE (`expected_failure.nim`):
## ordinary `check`s are the fixture, `checkFixed` is the property, and the case
## turns red with `UNEXPECTED PASS` once the property holds. The control (the
## registrant SIGKILLed at the same point is reclaimed after the grace and its
## slot goes to the next client) holds today and must hold after the fix.

import std/[os, posix, unittest]
import shm_lease
import expected_failure

proc cExit(code: cint) {.importc: "_exit", header: "<unistd.h>", noreturn.}

const Cap = vec(8, 64, 8, 100)

var tmpCounter = 0
proc freshPath(tag: string): string =
  inc tmpCounter
  getTempDir() / ("shmlease-rs-" & tag & "-" & $getpid() & "-" & $tmpCounter & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

var gClaimSignal: cint

proc signalSelfAtClaim(slot: int) {.gcsafe, raises: [].} =
  {.cast(gcsafe).}:
    discard kill(getpid(), gClaimSignal)

type Outcome = object
  stoppedOrKilled: bool   ## the registrant really was stopped / killed at the claim
  claimedWhileOut: bool   ## slot 1 read claimed (`rqIdle`) while it was out
  reclaimedPasses: int    ## passes that reclaimed slot 1
  secondGot: bool         ## a second client's `registerSlot(1)` succeeded
  firstFinished: bool     ## the resumed registrant's `registerSlot(1)` returned true
  ownerPid: uint64        ## the slot's owner pid at the end
  secondPid: uint64
  firstPid: uint64

proc run(claimSignal: cint): Outcome =
  let path = freshPath($claimSignal)
  defer: cleanup(path)
  var l = createLeaseSegment(path, [Cap], requestSlots = 4)
  doAssert l.available
  var p = l.arbiterClient(0)
  doAssert p.registerSlot(0)              # the reaper's own slot
  let v = p.view

  let pid = fork()
  if pid == 0:
    var l2 = attachLeaseSegment(path)
    var c = l2.arbiterClient(1)
    gClaimSignal = claimSignal
    setSlotClaimHook(signalSelfAtClaim)
    let ok = c.registerSlot(1)
    setSlotClaimHook(nil)
    cExit(if ok: 0 else: 3)
  doAssert pid > 0
  result.firstPid = uint64(pid)
  defer: discard kill(pid, SIGKILL)       # never leave a stopped child behind

  var st: cint
  doAssert waitpid(pid, st, WUNTRACED) == pid
  result.stoppedOrKilled =
    if claimSignal == SIGSTOP: WIFSTOPPED(st) and WSTOPSIG(st) == SIGSTOP
    else: WIFSIGNALED(st) and WTERMSIG(st) == SIGKILL
  result.claimedWhileOut = stateOf(v.stateAt(1)) == rqIdle

  # The shipping reclaimer at its shipping grace, over three times the grace.
  var rc = newReclaimer(v, graceNs = DefaultReclaimGraceNs)
  for _ in 0 ..< 8:
    let rep = rc.reclaimPass()
    if rep.action[1] == saReclaimed: inc result.reclaimedPasses
    sleep(20)

  var q = l.arbiterClient(1)
  result.secondGot = q.registerSlot(1)
  result.secondPid = uint64(getpid())

  if claimSignal == SIGSTOP:
    doAssert kill(pid, SIGCONT) == 0
    doAssert waitpid(pid, st, 0) == pid
    result.firstFinished = WIFEXITED(st) and WEXITSTATUS(st) == 0
  result.ownerPid = v.slotOwnerPid(1)
  echo "    signal=", claimSignal, " out=", result.stoppedOrKilled,
    " claimed=", result.claimedWhileOut, " reclaimed=", result.reclaimedPasses,
    " secondGot=", result.secondGot, " firstFinished=", result.firstFinished,
    " owner=", result.ownerPid, " second=", result.secondPid, " first=", pid
  l.detach()

when arbiterSupported and defined(shmLeaseScheduleHooks):
  suite "a registrant out of action just after its slot claim":
    test "control: a registrant killed after its claim is reclaimed after the grace":
      let o = run(SIGKILL)
      check o.stoppedOrKilled
      check o.claimedWhileOut
      check o.reclaimedPasses == 1
      check o.secondGot
      check o.ownerPid == o.secondPid

    expectedFailure "a registrant stopped after its claim for longer than the grace keeps its slot":
      let o = run(SIGSTOP)
      check o.stoppedOrKilled
      check o.claimedWhileOut
      # At most one live client believes it holds slot 1, and the slot's anchor
      # names that client. Either a reaper that leaves the stopped registrant
      # its slot, or one that frees it and fences the resumed registrant out,
      # satisfies this.
      let owners = ord(o.firstFinished) + ord(o.secondGot)
      checkFixed owners <= 1
      checkFixed (not o.secondGot or o.ownerPid == o.secondPid) and
        (not o.firstFinished or o.ownerPid == o.firstPid)

  reportExpectedFailures()
