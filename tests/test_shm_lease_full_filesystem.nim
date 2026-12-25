## Every segment creator on a full file system reports the segment unavailable
## instead of dying.
##
## THE PROPERTY. A creator that cannot make its segment returns a value whose
## `available` is false, and the consumer falls back to the socket
## (every segment is backed before it is mapped). A file system that is full,
## or on which the user is over quota, is one way of not being able to make it,
## and it must end the same way as every other: `available == false`, and no
## file left where a reader would look for the segment.
##
## WHAT IT USED TO DO. `createLeaseSegment`, `createWaitSegment` and
## `createObsRing` sized the new file with `ftruncate`, which only moves the
## end of file, mapped it, and stored the header through the mapping. On a full
## file system that first store is a page fault nothing can back, and the
## kernel delivers SIGBUS to the creator.
##
## THE FILE SYSTEM IS REAL. Each creator runs in a child process (this same
## binary, re-executed with `--create <kind> <dir>`) inside a mount namespace of
## the test's own (`unshare --user --map-root-user --mount --propagation slave`),
## on a 256 KiB tmpfs that a filler file has taken every block of. Nothing
## outside the test can see or fill it. A child is needed because the failure
## being guarded against is a fatal signal: in-process, it would take the test
## runner down with it.
## The control runs the same harness on the same tmpfs without the filler and
## requires every creator to succeed there, so the full case's refusal is the
## full file system's doing and not the harness's.
##
## WHAT IT DOES NOT REACH. The refusal exercised is `ENOSPC`. A per-user
## quota's `EDQUOT` reaches the same allocation call but needs a tmpfs mounted
## with quotas by real root. The zero-writing fallback (file systems without
## `posix_fallocate`, and macOS) is not reached on tmpfs, which supports it.
##
## No mocks. Every process is one this file started, and the file system is a
## kernel tmpfs. Linux only (mount namespaces and tmpfs's size limit);
## elsewhere every case is reported skipped. A host that does not allow
## unprivileged user and mount namespaces fails the prerequisite loudly rather
## than skipping, so a CI host that cannot run the test is noticed.

import std/unittest

const Kinds = ["lease", "wait", "obs"]

when not defined(linux):
  suite "segments on a full file system":
    for kind in Kinds:
      test kind & " segment creator on a full file system":
        skip()
else:
  import std/[os, osproc, posix, streams, strutils]
  import shm_lease
  import shm_lease/[waitword, obsring]

  # The child's verdicts, as exit codes. Anything else -- in particular
  # 128 + SIGBUS from the harness shell -- is a failure the parent reports.
  const
    ChildUnavailable = 10
    ChildAvailable = 11
    ChildBadArgs = 12

  proc segmentPath(dir, kind: string): string = dir / (kind & ".seg")

  proc createIn(kind, dir: string): int =
    ## CHILD side: create one segment of `kind` in `dir` and report whether the
    ## creator said it is available. The geometries are ordinary ones, each
    ## spanning several pages, so the creator's stores reach more than one block.
    let path = segmentPath(dir, kind)
    case kind
    of "lease":
      var l = createLeaseSegment(path,
        [vec(8, 64, 8, 100), vec(4, 32, 4, 50)], requestSlots = 64)
      result = if l.available: ChildAvailable else: ChildUnavailable
      l.detach()
    of "wait":
      var s = createWaitSegment(path, 1024)
      result = if s.available: ChildAvailable else: ChildUnavailable
      s.detach()
    of "obs":
      var r = createObsRing(path, 256, 256)
      result = if r.available: ChildAvailable else: ChildUnavailable
      r.detach()
    else:
      result = ChildBadArgs

  # The harness: mount a private tmpfs on `root`, optionally fill it until one
  # more byte has nowhere to go, run the child creator, and record what it left.
  const Harness = """
set -u
root=$1; out=$2; exe=$3; kind=$4; fill=$5
mount -t tmpfs -o size=256k,mode=0700 tmpfs "$root" || exit 90
if [ "$fill" = full ]; then
  # Until the file system refuses: dd's failure IS the wanted outcome.
  dd if=/dev/zero of="$root/fill" bs=4096 2>/dev/null
  # ...and it must really be full: one more byte has nowhere to go.
  dd if=/dev/zero of="$root/probe" bs=1 count=1 2>/dev/null
  if [ -s "$root/probe" ]; then exit 91; fi
  rm -f "$root/probe"
fi
"$exe" --create "$kind" "$root" > "$out/child.out" 2>&1
echo $? > "$out/child.code"
ls -A "$root" > "$out/listing"
exit 0
"""

  type Outcome = object
    harnessCode: int
    harnessOutput: string
    childCode: string
    childOutput: string
    listing: seq[string]

  proc readOr(path: string): string =
    try: readFile(path).strip()
    except IOError, OSError: "<no " & extractFilename(path) & ">"

  var scratchCounter = 0
  proc scratchDir(tag: string): string =
    inc scratchCounter
    result = getTempDir() / ("shmlease-" & tag & "-" & $getpid() & "-" &
      $scratchCounter)
    createDir(result)

  proc runOn(unshareExe, kind, fill: string): Outcome =
    ## `slave`, because unshare's default is `private`: a private copy of a mount
    ## stays when the host unmounts it, and keeps that file system in use until
    ## the child ends. In a slave namespace an unmount of a shared host mount
    ## arrives here too, and the tmpfs mounted here does not reach the host.
    let root = scratchDir("fullfs")
    let outDir = scratchDir("fullfsout")
    defer:
      removeDir(root)
      removeDir(outDir)
    let p = startProcess(unshareExe,
      args = ["--user", "--map-root-user", "--mount",
        "--propagation", "slave", "sh", "-c", Harness, "sh",
        root, outDir, getAppFilename(), kind, fill],
      options = {poStdErrToStdOut})
    result.harnessOutput = p.outputStream.readAll()
    result.harnessCode = p.waitForExit()
    p.close()
    result.childCode = readOr(outDir / "child.code")
    result.childOutput = readOr(outDir / "child.out")
    result.listing = readOr(outDir / "listing").splitLines()

  if paramCount() >= 1 and paramStr(1) == "--create":
    quit(if paramCount() == 3: createIn(paramStr(2), paramStr(3))
         else: ChildBadArgs)

  let unshareExe = findExe("unshare")

  suite "segments on a full file system":
    var namespacesOk = false
    var probeOutput = "no unshare on PATH"
    if unshareExe.len > 0:
      let p = startProcess(unshareExe,
        args = ["--user", "--map-root-user", "--mount",
          "--propagation", "slave", "true"],
        options = {poStdErrToStdOut})
      probeOutput = p.outputStream.readAll()
      namespacesOk = p.waitForExit() == 0
      p.close()

    test "unprivileged user and mount namespaces are available":
      checkpoint "probe: " & probeOutput
      check namespacesOk

    for kind in Kinds:
      test kind & " segment creator on a full file system reports unavailable":
        if not namespacesOk: fail()
        else:
          let full = runOn(unshareExe, kind, "full")
          checkpoint "harness: " & $full.harnessCode & " " & full.harnessOutput
          checkpoint "child exit: " & full.childCode
          checkpoint "child output: " & full.childOutput
          checkpoint "listing: " & full.listing.join(" ")
          # 90: the tmpfs could not be mounted. 91: the filler left room.
          check full.harnessCode == 0
          # NOT 135 (128 + SIGBUS): the creator returned, and said "no segment".
          check full.childCode != $(128 + int(SIGBUS))
          check full.childCode == $ChildUnavailable
          # Nothing half-made is left behind: no segment, no temp file.
          for entry in full.listing:
            check not entry.startsWith(kind & ".seg")

      test kind & " segment creator on the same file system with room succeeds":
        if not namespacesOk: fail()
        else:
          let roomy = runOn(unshareExe, kind, "room")
          checkpoint "harness: " & $roomy.harnessCode & " " & roomy.harnessOutput
          checkpoint "child exit: " & roomy.childCode
          checkpoint "child output: " & roomy.childOutput
          checkpoint "listing: " & roomy.listing.join(" ")
          check roomy.harnessCode == 0
          check roomy.childCode == $ChildAvailable
          check (kind & ".seg") in roomy.listing
