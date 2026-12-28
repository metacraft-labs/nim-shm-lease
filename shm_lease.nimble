import std/[strutils]
version       = readFile("version.txt").strip()
author        = "Metacraft Labs"
description   = "Shared-memory, lock-free, file-backed multi-dimensional RESERVATION " &
  "over a packed budget word (CPU slots, coarse memory units, process count and " &
  "IO weight in one 64-bit CAS), plus a futex-class cross-process blocking wrapper " &
  "whose uncontended path makes no syscall at all."
license       = "Apache-2.0"
srcDir        = "src"
skipDirs      = @["tests", "benchmarks"]

requires "nim >= 2.0.0"

import std/os

proc siblingPaths(): string =
  ## The observation ring builds against `nim-shm-queue`'s Layer 1 ring:
  ## `$SHM_QUEUE_SRC` when it is set, otherwise the sibling checkout when it is
  ## present (the workspace layout), the same convention `nim-shm-queue` itself
  ## uses for its vendored libraries. A set `SHM_QUEUE_SRC` with no
  ## `shm_queue/ring.nim` under it stops the task and never falls back to the
  ## sibling; a relative value is read from the checkout root, and an empty one
  ## counts as unset. `config.nims`
  ## applies the same rule to every compile and explains it.
  result = ""
  let fromEnv = getEnv("SHM_QUEUE_SRC")
  if fromEnv.len == 0:
    if dirExists("../nim-shm-queue/src"):
      result.add " --path:../nim-shm-queue/src "
    return
  let tree = if isAbsolute(fromEnv): fromEnv else: thisDir() / fromEnv
  if not fileExists(tree / "shm_queue" / "ring.nim"):
    quit("shm_lease.nimble: SHM_QUEUE_SRC='" & fromEnv & "' is not a nim-shm-queue source " &
      "tree: there is no shm_queue/ring.nim under '" & tree & "'. Unset it " &
      "to build against ../nim-shm-queue/src.", 1)
  result.add " --path:" & quoteShell(tree) & " "

const nimFlags = "--hints:off --threads:on --warning:BareExcept:off --path:src "

task test, "Build + run the nim-shm-lease test suite":
  # Packing/fit arithmetic, fixed-claim-order enforcement, anchoring (boot + pid +
  # process START TIME), over-release refusal, and the NEGATIVE controls that give
  # the overcommit detector and the stored-pointer checker teeth.
  exec "nim c -r " & nimFlags & siblingPaths() & "tests/test_shm_lease.nim"
  # Every Nim compile in this checkout keeps its nimcache inside the checkout.
  exec "nim c -r " & nimFlags & "tests/test_nimcache_is_worktree_local.nim"
  # THE PACKED-BUDGET GATE: N real processes claiming/releasing against one shared
  # packed budget, each at a DELIBERATELY DIFFERENT virtual base (MAP_FIXED).
  exec "nim c -r " & nimFlags & siblingPaths() & "tests/test_shm_lease_multiprocess.nim"
  # Cross-process waiting: the futex-class blocking wrapper. Capability record, the
  # kernel syscall counter calibrated before it is trusted, the two fast paths
  # measured at zero syscalls against a forced-syscall control, spurious-wakeup
  # tolerance, and the macOS prefault hazard exhibited.
  exec "nim c -r " & nimFlags & siblingPaths() & "tests/test_shm_lease_waitword.nim"
  # THE WAIT GATE: real processes at DELIBERATELY DIFFERENT virtual bases — a waiter
  # blocks and a second process wakes it, a blocked waiter burns no CPU while a
  # spinning control burns a core, and the fast path costs zero syscalls.
  exec "nim c -r " & nimFlags & siblingPaths() & "tests/test_shm_lease_wait_multiprocess.nim"
  # The observation ring. Segment format, publishing never blocks, never fails
  # and needs no daemon, drops counted and surfaced, the syscall counter
  # re-calibrated, and the signalling rule at zero syscalls against a control.
  exec "nim c -r " & nimFlags & siblingPaths() & "tests/test_shm_lease_obsring.nim"
  # THE OBSERVATION-RING GATE: real producers at differing bases saturating the ring
  # while a throttled consumer drains it, the perturbation measurement against a
  # no-observation control, the zero-wakeup idle window, and the exactly-one signal.
  exec "nim c -r " & nimFlags & siblingPaths() &
    "tests/test_shm_lease_obs_multiprocess.nim"
  # The same suite compiled with the deterministic schedule hooks enabled, proving
  # the seams exist at every CAS/publish/wait/wake site and are behaviour-preserving.
  exec "nim c -r " & nimFlags & siblingPaths() &
    "-d:shmLeaseScheduleHooks tests/test_shm_lease_hooks.nim"
  # Every segment creator on a full file system reports unavailable instead of
  # dying of SIGBUS (Linux; a private tmpfs in a mount namespace of its own).
  exec "nim c -r " & nimFlags & siblingPaths() &
    "tests/test_shm_lease_full_filesystem.nim"
