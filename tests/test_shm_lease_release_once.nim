## **A reservation gives its capacity back once, whatever aliases its handle.**
##
## `release` clears the handle it is passed, so a second release through the
## SAME variable is refused. But `Reservation` is a plain object: a copy of a
## granted handle is a second handle to the same capacity, and releasing both
## credits the budget word twice. While another holder still has capacity out,
## the double credit stays at or below the ceiling, so `noOvercommit` cannot
## see it, and a later claim is granted capacity that is already held.
## `test_shm_lease.nim` "over-release is REFUSED rather than fabricating
## capacity" covers a duplicate release only after the budget is fully
## restored, where the ceiling does catch it.
##
## MOCKS: none. A real file-backed segment and the real claim/release path.
##
## STATUS: the copied-handle case is a strict EXPECTED FAILURE
## (`expected_failure.nim`): ordinary `check`s are the fixture, `checkFixed`
## is the property. A fix may make the handle impossible to copy (then the
## alias cannot be formed and the property holds by construction) or make the
## release state shared, so that the second release is refused; either turns
## the case red with UNEXPECTED PASS. The control (a second release through
## the same variable) holds today and must hold after the fix.

import std/[os, posix, unittest]
import shm_lease
import expected_failure

var tmpCounter = 0
proc freshPath(tag: string): string =
  inc tmpCounter
  getTempDir() / ("shmlease-ro-" & tag & "-" & $getpid() & "-" & $tmpCounter & ".seg")

proc cleanup(path: string) =
  try: removeFile(path)
  except CatchableError: discard

const Cap = vec(10, 10, 10, 10)
const Four = vec(4, 4, 4, 4)

suite "a reservation is released once":

  test "CONTROL: a second release through the same handle is refused":
    let path = freshPath("same")
    defer: cleanup(path)
    var l = createLeaseSegment(path, [Cap])
    var a, b: Reservation
    check l.claim(Four, a) == csGranted
    check l.claim(Four, b) == csGranted
    check l.release(a)
    check l.remainingVec(0) == vec(6, 6, 6, 6)
    check not l.release(a)
    check l.remainingVec(0) == vec(6, 6, 6, 6)
    check l.release(b)
    l.detach()

  expectedFailure "a copy of a released handle gives nothing back while another holder still holds":
    let path = freshPath("alias")
    defer: cleanup(path)
    var l = createLeaseSegment(path, [Cap])
    var a, b: Reservation
    check l.claim(Four, a) == csGranted
    check l.claim(Four, b) == csGranted
    # `=copy` is called by name so that a handle made non-copyable with
    # `{.error.}` is detected here at semantic check, not later.
    var alias: Reservation
    when compiles(`=copy`(alias, a)):
      `=copy`(alias, a)
      check l.release(a)
      check l.remainingVec(0) == vec(6, 6, 6, 6)
      discard l.release(alias)
      checkFixed l.remainingVec(0) == vec(6, 6, 6, 6)
      var c: Reservation
      checkFixed l.claim(Cap, c) == csRefused       # b still holds 4
    else:
      check l.release(a)
      checkFixed true                                # the alias cannot be formed
    l.detach()

reportExpectedFailures()
