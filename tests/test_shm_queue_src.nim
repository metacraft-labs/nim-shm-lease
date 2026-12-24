## `SHM_QUEUE_SRC` chooses the nim-shm-queue tree every entry point builds
## against, and a wrong value is refused instead of replaced.
##
## WHY.  The observation ring imports `shm_queue/ring` and `shm_queue/segment`.
## A consumer or a CI lane that wants this library built against a chosen
## nim-shm-queue revision sets `SHM_QUEUE_SRC`; without it the sibling checkout
## `../nim-shm-queue/src` is used.  Four places resolve that path:
## `config.nims`, the `Justfile`, `shm_lease.nimble` and
## `tests/check-fence-shape.sh`.  A set value that does not name a
## nim-shm-queue tree must stop the build: a quiet fallback to the sibling
## would report on code nobody chose.
##
## HOW "THAT TREE IS COMPILED" IS SHOWN.  The test copies a nim-shm-queue tree
## twice into a temporary directory.  One copy is left as it is (CLEAN).  The
## other gets `{.error: "<marker>".}` appended to `shm_queue/ring.nim`
## (POISONED).  The sibling checkout stays untouched, so a compile that reports
## the marker read the poisoned copy, and nothing else could have produced it.
## The CLEAN copy is the control: the same compile against it must succeed, so
## a failure with the POISONED copy comes from the marker and not from a broken
## command line.
##
## WHICH FILE REFUSED.  Each of the four places starts its refusal with its own
## name (`config.nims:`, `Justfile:`, `shm_lease.nimble:`,
## `check-fence-shape.sh:`), and every refusal check asserts that prefix, so a
## refusal by one place cannot pass for another's.
##
## WHAT IS CHECKED.
##   1. `config.nims` (a plain `nim check` of `src/shm_lease/obsring.nim` from
##      the checkout root): POISONED reports the marker; CLEAN passes; a
##      missing directory and a directory without `shm_queue/ring.nim` are both
##      refused; a relative value is read from the checkout root.
##   2. The `Justfile`: `just --evaluate src-paths` names the chosen tree and
##      not the sibling; `just test-obsring` with POISONED reports the marker
##      (it stops at the marker, so nothing runs); a wrong value stops `just`
##      before any compile.
##   3. `shm_lease.nimble`.  Its `siblingPaths` proc is copied out of the file
##      into a scratch NimScript and run with `nim e`, which needs no `nimble`:
##      it must return the POISONED tree and not the sibling, and refuse a
##      missing directory.  Every `nim c` the nimble task starts also reads
##      `config.nims`, so only this leg isolates the nimble file.  When
##      `nimble` is on PATH, `nimble test` is run as well: with POISONED it
##      reports the marker, and a wrong value is refused by the nimble file.
##      Without `nimble` that part prints SKIP; nothing in this repository
##      provides `nimble`.
##   4. `tests/check-fence-shape.sh`: a wrong value is refused before the
##      script looks for `objdump`.  The fence driver imports only
##      `shm_lease/waitword`, so no nim-shm-queue module is compiled there and
##      a POISONED tree cannot show up; only the refusal is checked.
##
## The tree that is copied is `$SHM_QUEUE_SRC` when that is set, and the
## sibling checkout otherwise.  If neither holds `shm_queue/ring.nim`, the test
## fails: it cannot check anything without a tree.
##
## Cost: about six `nim check` runs of the observation ring, two `nim e` runs
## and two `just` runs that stop at the marker, about a minute in all.  The
## `just` runs write `test-logs/test-obsring.log` in the checkout, as that
## recipe always does.
##
## NO MOCKS: the real compiler, `just`, the real config files, the real script.

import std/[os, osproc, streams, strtabs, strutils]

const
  SelfSource = currentSourcePath()
  Marker = "SHM_QUEUE_SRC_SECOND_TREE_COMPILED"

var failures = 0

proc fail(msg: string) =
  inc failures
  echo "  FAIL  ", msg

proc pass(msg: string) =
  echo "  ok    ", msg

let root = SelfSource.parentDir.parentDir
if not fileExists(root / "shm_lease.nimble"):
  echo "FAIL: could not find the checkout root from ", SelfSource
  quit 1

type Run = tuple[output: string, code: int]

proc run(cmd: seq[string], shmQueueSrc: string, cwd = root): Run =
  ## Runs `cmd` in `cwd` with SHM_QUEUE_SRC set to `shmQueueSrc`, or removed
  ## from the environment when `shmQueueSrc` is empty.
  var env = newStringTable(modeCaseSensitive)
  for k, v in envPairs():
    env[k] = v
  if shmQueueSrc.len == 0:
    if env.hasKey("SHM_QUEUE_SRC"): env.del("SHM_QUEUE_SRC")
  else:
    env["SHM_QUEUE_SRC"] = shmQueueSrc
  let exe = findExe(cmd[0])
  if exe.len == 0:
    return ("no '" & cmd[0] & "' on PATH", -1)
  let p = startProcess(exe, workingDir = cwd, args = cmd[1 .. ^1], env = env,
                       options = {poStdErrToStdOut})
  result.output = p.outputStream.readAll()
  result.code = p.waitForExit()
  p.close()

proc tail(s: string): string =
  let lines = s.strip.splitLines
  lines[max(0, lines.len - 4) .. ^1].join("\n           ")

proc refused(r: Run, by: string): bool =
  ## A refusal by `by` (the file's own prefix) that names SHM_QUEUE_SRC.
  r.code != 0 and (by & ": ") in r.output and "SHM_QUEUE_SRC=" in r.output

proc checkRefused(r: Run, by, what: string) =
  if refused(r, by):
    pass what & " is refused by " & by
  else:
    fail what & " was not refused by " & by & " (exit " & $r.code & "): " &
      tail(r.output)

proc nimbleSiblingPaths(nimbleFile: string): string =
  ## `siblingPaths` from `shm_lease.nimble`, as a NimScript that prints its
  ## result: the proc's lines, from its header to the first line that is not
  ## indented (blank lines included).
  var inProc = false
  result = "import std/os\n"
  for line in readFile(nimbleFile).splitLines:
    if line.startsWith("proc siblingPaths"):
      inProc = true
    elif inProc and line.len > 0 and line[0] != ' ':
      break
    if inProc:
      result.add line & "\n"
  if not inProc:
    return ""
  result.add "\necho \"PATHS=[\", siblingPaths(), \"]\"\n"

# --- the trees -----------------------------------------------------------------

let origin =
  if getEnv("SHM_QUEUE_SRC").len > 0:
    (let v = getEnv("SHM_QUEUE_SRC"); if v.isAbsolute: v else: root / v)
  else: root / ".." / "nim-shm-queue" / "src"
if not fileExists(origin / "shm_queue" / "ring.nim"):
  echo "FAIL: no nim-shm-queue tree to copy at ", origin
  quit 1

let work = getTempDir() / ("shm_lease_shm_queue_src_" & $getCurrentProcessId())
removeDir(work)
createDir(work)
try:
  let clean = work / "clean"
  let poisoned = work / "poisoned"
  copyDir(origin, clean)
  copyDir(origin, poisoned)
  block:
    let f = open(poisoned / "shm_queue" / "ring.nim", fmAppend)
    f.write("\n{.error: \"" & Marker & "\".}\n")
    f.close()
  let missing = work / "missing"
  let notATree = work            # exists, but has no shm_queue/ring.nim

  # --- 1. config.nims --------------------------------------------------------

  echo "config.nims"
  let obsCheck = @["nim", "check", "--hints:off", "src/shm_lease/obsring.nim"]
  block:
    let r = run(obsCheck, poisoned)
    if r.code != 0 and Marker in r.output:
      pass "POISONED SHM_QUEUE_SRC is the tree compiled"
    else:
      fail "POISONED SHM_QUEUE_SRC was not compiled (exit " & $r.code & "): " &
        tail(r.output)
  block:
    let r = run(obsCheck, clean)
    if r.code == 0: pass "CLEAN SHM_QUEUE_SRC compiles (control)"
    else: fail "CLEAN SHM_QUEUE_SRC does not compile: " & tail(r.output)
  checkRefused(run(obsCheck, missing), "config.nims",
               "SHM_QUEUE_SRC naming a missing directory")
  checkRefused(run(obsCheck, notATree), "config.nims",
               "SHM_QUEUE_SRC naming a directory without shm_queue/ring.nim")
  block:
    # A relative value is read from the checkout root, whatever the caller's
    # directory: run from `src/`, name the poisoned tree relative to the root.
    let rel = relativePath(poisoned, root)
    let r = run(@["nim", "check", "--hints:off", "shm_lease/obsring.nim"], rel,
                cwd = root / "src")
    if r.code != 0 and Marker in r.output:
      pass "a relative SHM_QUEUE_SRC is read from the checkout root"
    else:
      fail "a relative SHM_QUEUE_SRC (" & rel &
        ") was not read from the checkout root (exit " & $r.code & "): " &
        tail(r.output)

  # --- 2. the Justfile -------------------------------------------------------

  echo "Justfile"
  block:
    let r = run(@["just", "--evaluate", "src-paths"], poisoned)
    if r.code == 0 and poisoned in r.output and "nim-shm-queue/src" notin r.output:
      pass "src-paths names the SHM_QUEUE_SRC tree, not the sibling"
    else:
      fail "src-paths does not name the SHM_QUEUE_SRC tree (exit " & $r.code &
        "): " & tail(r.output)
  block:
    let r = run(@["just", "test-obsring"], poisoned)
    if r.code != 0 and Marker in r.output:
      pass "just test-obsring compiles the POISONED SHM_QUEUE_SRC"
    else:
      fail "just test-obsring did not compile the POISONED SHM_QUEUE_SRC (exit " &
        $r.code & "): " & tail(r.output)
  block:
    let r = run(@["just", "test-obsring"], missing)
    if refused(r, "Justfile") and "[OK]" notin r.output:
      pass "a wrong SHM_QUEUE_SRC stops just before anything compiles"
    else:
      fail "a wrong SHM_QUEUE_SRC did not stop just (exit " & $r.code & "): " &
        tail(r.output)

  # --- 3. shm_lease.nimble ---------------------------------------------------

  echo "shm_lease.nimble"
  block:
    let script = nimbleSiblingPaths(root / "shm_lease.nimble")
    if script.len == 0:
      fail "no siblingPaths proc in shm_lease.nimble"
    else:
      let probe = work / "sibling_paths.nims"
      writeFile(probe, script)
      let r = run(@["nim", "e", "--hints:off", probe], poisoned)
      if r.code == 0 and ("PATHS=[ --path:" & quoteShell(poisoned) & " ]") in r.output:
        pass "siblingPaths returns the SHM_QUEUE_SRC tree, not the sibling"
      else:
        fail "siblingPaths does not return the SHM_QUEUE_SRC tree (exit " &
          $r.code & "): " & tail(r.output)
      checkRefused(run(@["nim", "e", "--hints:off", probe], missing),
                   "shm_lease.nimble", "SHM_QUEUE_SRC naming a missing directory")
  if findExe("nimble").len == 0:
    echo "  SKIP  no 'nimble' on PATH: `nimble test` is NOT run in this run"
  else:
    let cmd = @["nimble", "--nimbleDir:" & work / "nimble-dir", "--offline", "test"]
    block:
      let r = run(cmd, poisoned)
      if r.code != 0 and Marker in r.output:
        pass "nimble test compiles the POISONED SHM_QUEUE_SRC"
      else:
        fail "nimble test did not compile the POISONED SHM_QUEUE_SRC (exit " &
          $r.code & "): " & tail(r.output)
    checkRefused(run(cmd, missing), "shm_lease.nimble",
                 "a wrong SHM_QUEUE_SRC under nimble test")

  # --- 4. tests/check-fence-shape.sh -----------------------------------------

  echo "tests/check-fence-shape.sh"
  checkRefused(run(@["bash", "tests/check-fence-shape.sh"], missing),
               "check-fence-shape.sh", "a wrong SHM_QUEUE_SRC")
finally:
  removeDir(work)

echo()
if failures > 0:
  echo failures, " check(s) FAILED"
  quit 1
echo "SHM_QUEUE_SRC: every check passed"
