## **A parked consumer recovers records whose signaller died mid-signal.**
##
## The observation ring's signalling rule lets exactly one producer signal per
## empty-to-non-empty transition: the one that claims the consumer's idle token
## with a CAS from 1 to 0. A producer that claims the token and dies before it
## bumps the wait word leaves the token at 0, so every later producer reads 0
## and does not signal either. The transport spec's rule (RunQuota shared-memory
## structures, "The signalling rule") is a mandatory bounded park: the consumer
## parks with a bound and, woken or timed out, re-tests whether records are
## pending, so a dead signaller delays records by at most one bound. Today
## `awaitRecord`'s default `timeoutNs = 0` parks without a deadline, and the
## consumer sleeps for good while records wait.
##
## The dead signaller is put in place by claiming the idle token directly
## (CAS 1 -> 0 on the segment, the claim `publish` performs) and then never
## signalling; the record that follows is published through the real `publish`,
## which reads the token at 0 and does not signal. That is byte for byte the
## state a producer SIGKILLed at `slpBeforeObsSignal` leaves behind.
##
## MOCKS: none. A real file-backed segment, a real consumer process parked in
## the kernel through the real `awaitRecord`, and the real producer path.
##
## STATUS: the dead-signaller case is a strict EXPECTED FAILURE
## (`expected_failure.nim`): ordinary `check`s are the fixture, `checkFixed` is
## the property. It passes once `awaitRecord`'s default park is bounded (1 s by
## the spec) and its expiry returns the pending record, which turns the case red
## with UNEXPECTED PASS. The control (the same run with the token left for
## `publish` to claim) recovers today through the ordinary signal.

import std/[os, posix, unittest, monotimes, times]
import shm_lease
import expected_failure

const Cap = 64
const RecLen = 64
## Generous against the spec's 1 s bound: the case is about "returns at all",
## not about the bound's precision.
const WaitBudget = initDuration(seconds = 4)

var tmpCounter = 0
proc freshPath(tag: string): string =
  inc tmpCounter
  getTempDir() / ("shmlease-bp-" & tag & "-" & $getpid() & "-" & $tmpCounter & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

proc idleWord(r: ObsRing): ptr uint32 =
  cast[ptr uint32](cast[uint](r.mappedBase) + uint(ObsOffIdle))

proc spawnConsumer(path: string): Pid =
  ## A child that attaches and calls `awaitRecord` with its DEFAULT timeout.
  ## It exits 0 when it returns `owrReady`, 1 on any other result.
  let pid = fork()
  if pid == 0:
    var c = attachObsRing(path)
    if not c.available: quit(2)
    let res = c.awaitRecord()
    quit(if res == owrReady: 0 else: 1)
  pid

proc waitIdle(r: ObsRing): bool =
  ## The consumer has published its idle token, i.e. it is about to park.
  let deadline = getMonoTime() + initDuration(seconds = 5)
  while getMonoTime() < deadline:
    if r.consumerIdle(): return true
    sleep(5)
  false

proc reapWithin(pid: Pid; budget: Duration; status: var cint): bool =
  ## True when the child exited inside `budget`; otherwise kills it.
  let deadline = getMonoTime() + budget
  while getMonoTime() < deadline:
    if waitpid(pid, status, WNOHANG) == pid: return true
    sleep(10)
  discard kill(pid, SIGKILL)
  discard waitpid(pid, status, 0)
  false

suite "a parked consumer is bounded":
  test "control: a live signaller wakes the parked consumer":
    let path = freshPath("ctl")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    let pid = spawnConsumer(path)
    require pid > 0
    check r.waitIdle()
    sleep(50)                         # let it reach the park
    var rec: array[8, byte]
    check r.publish(rec) == oprPublished
    var status: cint
    check reapWithin(pid, WaitBudget, status)
    check WIFEXITED(status) and WEXITSTATUS(status) == 0

  expectedFailure "a signaller that dies after claiming the idle token delays records by one bound":
    let path = freshPath("dead")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    let pid = spawnConsumer(path)
    require pid > 0
    check r.waitIdle()
    sleep(50)                         # let it reach the park
    # The victim's claim: CAS the idle token 1 -> 0, then die without signalling.
    var expected = 1'u32
    check atomicCompareExchangeN(r.idleWord, addr expected, 0'u32, false,
      ATOMIC_SEQ_CST, ATOMIC_SEQ_CST)
    # A later producer publishes through the real path; it reads the token at 0.
    let signalsBefore = r.signalCount()
    var rec: array[8, byte]
    check r.publish(rec) == oprPublished
    check r.signalCount() == signalsBefore      # no signal followed: the fixture holds
    check r.pendingCount() == 1
    var status: cint
    let returned = reapWithin(pid, WaitBudget, status)
    checkFixed returned
    if returned:
      checkFixed WIFEXITED(status) and WEXITSTATUS(status) == 0

reportExpectedFailures()
