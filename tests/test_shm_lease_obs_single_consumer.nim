## The observation ring admits one consumer at a time.
##
## The drain is MPSC: two concurrent drainers would corrupt `head`. So
## registering as the consumer CLAIMS the consumer anchor (pid, boot id, start
## time) and never overwrites it: while the anchor names a live consumer a second
## registration is refused and the caller is told (`orrRefusedLive`), and only an
## anchor whose consumer is shown dead may be taken over. The claim and the
## takeover are atomic among claimants, and a claimant caught between winning the
## claim and publishing its anchor is judged by its own identity, never by the
## previous consumer's fields (`RunQuota-Shared-Memory-Structures.md` §"The
## Observation Ring", "One consumer at a time, enforced at registration").
##
## The first case was recorded as a strict expected failure while
## `registerConsumer` stored the caller's anchor unconditionally; it is now a
## must-pass test. The control in it is the takeover leg: once the first consumer
## has exited, the same registration installs the caller.
##
## MOCKS: none. A real file-backed `MAP_SHARED` segment, shared with real forked
## children that register from their own pids; liveness is the real anchor
## verdict (`kill(pid, 0)` plus the start time). The mid-claim cases forge the
## claim marker in the real segment, because the window between winning the claim
## and publishing the anchor is a few stores wide and cannot be hit on demand
## from outside the process; the marker's encoding is the exported contract
## (`ObsConsumerClaiming`), so the forgery is exactly what a claimant writes.

import std/[os, posix, unittest]
import shm_lease/[obsring, anchor]

const
  Cap = 64
  RecLen = 64

proc anchorWord(r: ObsRing): uint64 =
  cast[ptr uint64](addr r.base[ObsOffConsumerPid])[]

proc anchorPid(r: ObsRing): uint64 =
  ## The pid field of the claim word, which also carries start-time bits.
  r.anchorWord() and ObsConsumerPidMask

proc setAnchorWord(r: ObsRing; v: uint64) =
  cast[ptr uint64](addr r.base[ObsOffConsumerPid])[] = v

proc identity(pid, start: uint64): uint64 =
  ((start and ObsConsumerStartMask) shl 32) or (pid and ObsConsumerPidMask)

proc marker(pid, start: uint64): uint64 =
  ObsConsumerClaiming or identity(pid, start)

proc freshPath(tag: string): string =
  getTempDir() / ("shmlease-obs-single-" & tag & "-" & $getpid() & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

proc writeByte(fd: cint; b: char) =
  var c = b
  doAssert posix.write(fd, addr c, 1) == 1

proc readByte(fd: cint): int =
  ## The byte read, or -1 at end of file.
  var c: char
  if posix.read(fd, addr c, 1) == 1: ord(c) else: -1

type Held = object
  ## A forked child that stays alive until released, optionally after
  ## registering. `result` is its `registerConsumer` outcome, as a byte.
  pid: Pid
  release: cint
  result: int

proc spawnHeld(r: ObsRing; register: bool): Held =
  var ready, release: array[2, cint]
  doAssert pipe(ready) == 0
  doAssert pipe(release) == 0
  let child = fork()
  if child == 0:
    discard close(ready[0])
    discard close(release[1])
    let b = if register: char(ord(r.registerConsumer())) else: char(255)
    writeByte(ready[1], b)
    discard readByte(release[0])          # EOF when the parent releases
    exitnow(0)
  discard close(ready[1])
  discard close(release[0])
  result.pid = child
  result.release = release[1]
  result.result = readByte(ready[0])
  discard close(ready[0])

proc finish(h: Held) =
  discard close(h.release)
  var status: cint
  doAssert waitpid(h.pid, status, 0) == h.pid

proc deadPid(): uint64 =
  ## A pid that belonged to a process which has exited and been reaped.
  let child = fork()
  if child == 0: exitnow(0)
  var status: cint
  doAssert waitpid(child, status, 0) == child
  uint64(child)

suite "the observation ring admits one consumer at a time":

  test "a second registration leaves a live consumer's anchor in place":
    let path = freshPath("live")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    let h = spawnHeld(r, register = true)
    # Fixture: the child is the registered, live consumer.
    check h.result == ord(orrRegistered)
    check r.anchorPid() == uint64(h.pid)
    check r.consumerVerdict() == avLive

    # The property: a second live process registering is refused, is TOLD so,
    # and does not displace the first.
    check r.registerConsumer() == orrRefusedLive
    check r.anchorPid() == uint64(h.pid)
    check r.consumerVerdict() == avLive
    # Deregistration clears only the caller's own anchor.
    r.deregisterConsumer()
    check r.anchorPid() == uint64(h.pid)

    # Control: once the first consumer has exited, registration takes over.
    finish(h)
    check r.consumerVerdict() == avOwnerGone
    check r.registerConsumer() == orrRegistered
    check r.anchorPid() == uint64(getpid())
    check r.consumerVerdict() == avLive
    # The published claim word carries the start-time bits beside the pid, so a
    # process that reuses this pid publishes a DIFFERENT word and a claimant that
    # judged this one dead cannot CAS over it (ABA through pid reuse).
    let me = uint64(getpid())
    let myStart = processStartTime(int(me))
    require (myStart and ObsConsumerStartMask) != 0'u64
    check r.anchorWord() == identity(me, myStart)
    # Registering again is idempotent and says so.
    check r.registerConsumer() == orrAlreadyConsumer
    check r.anchorWord() == identity(me, myStart)
    # Deregistration matches the whole identity: an anchor naming this pid with
    # another process's start-time bits is not this process's to clear.
    let other = identity(me, myStart + 1)
    r.setAnchorWord(other)
    r.deregisterConsumer()
    check r.anchorWord() == other
    r.setAnchorWord(identity(me, myStart))
    r.deregisterConsumer()
    check r.consumerVerdict() == avNoOwner
    r.detach()

  test "a consumer whose pid was reused is taken over":
    let path = freshPath("reused")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    let h = spawnHeld(r, register = true)
    check h.result == ord(orrRegistered)
    # Same pid, alive, but a different start time: a DIFFERENT process holds the
    # pid, so the recorded consumer is dead and the anchor may be taken over.
    let sp = cast[ptr uint64](addr r.base[ObsOffConsumerStart])
    sp[] = sp[] + 1
    check r.consumerVerdict() == avPidReused
    check r.registerConsumer() == orrRegistered
    check r.anchorPid() == uint64(getpid())
    finish(h)
    r.deregisterConsumer()
    r.detach()

  test "a claimant caught mid-claim is judged by its own identity":
    let path = freshPath("midclaim")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    let h = spawnHeld(r, register = false)
    let hp = uint64(h.pid)
    let hs = processStartTime(int(h.pid))
    require hs != 0'u64

    # The previous consumer's fields name a DEAD process; the claim word names a
    # live claimant that has not yet published. Judging the half-written anchor by
    # the stale fields would call it dead and let a second claimant in.
    let gone = deadPid()
    check r.registerConsumer() == orrRegistered   # this boot's fields...
    r.setAnchorWord(gone)                         # ...naming a gone pid
    check r.consumerVerdict() == avOwnerGone   # fixture: the old fields are dead
    let m = marker(hp, hs)
    r.setAnchorWord(m)
    check r.consumerVerdict() == avLive
    check r.registerConsumer() == orrRefusedLive
    check r.anchorWord() == m

    # The claimant's pid with different start-time bits is a different process:
    # the claimant died mid-claim and its pid was reused.
    let reused = marker(hp, hs + 1)
    r.setAnchorWord(reused)
    check r.consumerVerdict() == avPidReused
    check r.registerConsumer() == orrRegistered
    check r.anchorPid() == uint64(getpid())

    # A claimant that died mid-claim leaves a marker naming a gone pid.
    r.setAnchorWord(marker(gone, 0))
    check r.consumerVerdict() == avOwnerGone
    check r.registerConsumer() == orrRegistered
    check r.anchorPid() == uint64(getpid())
    finish(h)
    r.deregisterConsumer()
    r.detach()

  test "of many claimants racing, exactly one becomes the consumer":
    const
      Claimants = 8
      Rounds = 25
    let path = freshPath("race")
    defer: cleanup(path)
    var r = createObsRing(path, Cap, RecLen)
    require r.available
    for round in 0 ..< Rounds:
      var gate, results, release: array[2, cint]
      require pipe(gate) == 0
      require pipe(results) == 0
      require pipe(release) == 0
      var kids: seq[Pid]
      for i in 0 ..< Claimants:
        let child = fork()
        if child == 0:
          discard close(gate[1])
          discard close(results[0])
          discard close(release[1])
          discard readByte(gate[0])        # every claimant wakes at the same EOF
          let res = r.registerConsumer()
          var rec: array[2, uint32] = [uint32(getpid()), uint32(ord(res))]
          doAssert posix.write(results[1], addr rec, sizeof(rec)) == sizeof(rec)
          discard readByte(release[0])
          exitnow(0)
        kids.add child
      discard close(gate[0])
      discard close(results[1])
      discard close(release[0])
      discard close(gate[1])               # open the gate
      var winners: seq[uint64]
      var refused = 0
      for i in 0 ..< Claimants:
        var rec: array[2, uint32]
        require posix.read(results[0], addr rec, sizeof(rec)) == sizeof(rec)
        case ObsRegisterResult(rec[1])
        of orrRegistered: winners.add uint64(rec[0])
        of orrRefusedLive: inc refused
        else: discard
      check winners.len == 1
      check refused == Claimants - 1
      if winners.len == 1:
        check r.anchorPid() == winners[0]
        check r.consumerVerdict() == avLive
      discard close(results[0])
      discard close(release[1])            # release every claimant
      for k in kids:
        var status: cint
        check waitpid(k, status, 0) == k
      # The winner is gone; the next round races for a dead consumer's place.
      check r.consumerVerdict() == avOwnerGone
    r.detach()
