import std/os

switch("path", "src")
switch("threads", "on")

# M4: the observation ring rides `nim-shm-queue`'s Layer 1 rather than growing a
# second copy of the MPSC protocol. Its source tree is `$SHM_QUEUE_SRC` when that
# is set, so a consumer or a CI lane can build against a nim-shm-queue revision of
# its choosing (a read-only store path, a second checkout), and otherwise the
# sibling checkout `../nim-shm-queue/src` when it is present (the workspace
# layout). Absent, only `shm_lease/obsring` fails to compile; the rest of the
# library is unaffected.
#
# A set `SHM_QUEUE_SRC` that does not name a nim-shm-queue source tree (no
# `shm_queue/ring.nim` in it) stops every compile here. It never falls back to
# the sibling: a build that quietly used another tree than the one asked for
# would report on code nobody chose. A relative value is read from the checkout
# root, as in the other three places that resolve it: `shm_lease.nimble`, the
# `Justfile` (which restates it because `--skipParentCfg` suppresses this file)
# and `tests/check-fence-shape.sh`. `tests/test_shm_queue_src.nim` checks all four.
block shmQueueSrc:
  # An empty value counts as unset, as `${SHM_QUEUE_SRC:-}` does in the script.
  let fromEnv = getEnv("SHM_QUEUE_SRC")
  if fromEnv.len == 0:
    if system.dirExists(thisDir() & "/../nim-shm-queue/src"):
      switch("path", "../nim-shm-queue/src")
    break shmQueueSrc
  let tree =
    if os.isAbsolute(fromEnv): fromEnv
    else: thisDir() & "/" & fromEnv
  if not system.fileExists(tree & "/shm_queue/ring.nim"):
    quit("config.nims: SHM_QUEUE_SRC='" & fromEnv & "' is not a nim-shm-queue source " &
      "tree: there is no shm_queue/ring.nim under '" & tree & "'. Unset it " &
      "to build against ../nim-shm-queue/src.", 1)
  switch("path", tree)

## Worktree-local nimcache: every Nim compile inside this checkout keeps its
## intermediate files (its nimcache) INSIDE this checkout.
##
## WHY.  Nim's default nimcache is `$XDG_CACHE_HOME/nim/<project>_d` (`_r` for
## -d:release; `%USERPROFILE%\nimcache\<project>_d` on Windows).  It is keyed by
## the project NAME only, and the generated file names inside it do not depend
## on the checkout path either.  So two worktrees or clones of this repository
## that build the same project at the same time write, compile and link each
## other's intermediate files.  Measured on 2026-09-26 in a sibling repository:
## ten concurrent builds of two worktrees that differed in a few places gave
## four correct binaries, two that exited 0 with the OTHER worktree's code
## linked in (one of them a mix of both), two compile failures on
## half-rewritten generated C and two link failures.
##
## WHAT.  `<checkout>/.nimcache/<directory of the main module, relative to the
## checkout>/<module name><suffix>`, where the suffix is Nim's own: `_check`
## for `nim check`, `_r` for -d:release or -d:danger, `_d` otherwise.  The
## directory is part of the key, so same-named modules in different directories
## no longer share a cache either.  Only the intermediates move; build outputs
## stay where they were.  An explicit `--nimcache:` on the command line still
## wins, because Nim applies the command line again after the config files.
## `nim js` and project-less invocations are left alone.
##
## HOW IT IS PICKED UP.  Nim runs the `config.nims` of every PARENT directory of
## the compiled module, outermost first, then the one in the module's own
## directory.  So this file applies to every compile under this checkout,
## `just`, `nimble`, CI and a bare `nim c` alike, whatever the working directory.
## `--skipParentCfg` switches it off for modules below the checkout root, so a
## recipe that passes that flag must name its own checkout-local `--nimcache:`.
## The Justfile's `nim-flags` pass `--skipParentCfg` for hermeticity, so every
## recipe there also passes a `--nimcache:` of its own, in this same layout.
## `tests/test_nimcache_is_worktree_local.nim` checks the layout, and fails if the
## config is bypassed; its `--skipParentCfg` negative control proves the probe
## can see a shared cache at all.
##
## WINDOWS.  Nim turns the `/` below into `\` on a Windows host.  The layout adds
## `\.nimcache\<module dir>\<module>_d\` in front of Nim's own object file names,
## so keep the checkout root short (about 80 characters) to stay inside MAX_PATH.
block worktreeLocalNimcache:
  var project = projectName()
  if project.len > 4 and project[^4 .. ^1] == ".nim":
    project = project[0 ..< ^4]
  # No project (`nim dump` with no file): nothing to place.  The JS backend
  # has its own convention (a cache next to its output).  `nim e` never
  # generates C, so it never creates the directory.
  if project.len == 0 or getCommand() == "js":
    break worktreeLocalNimcache

  # Plain "/" joins, NOT std/os `/`: NimScript's `/` follows the TARGET OS,
  # so a `--os:windows` cross-compile on a POSIX host would get backslashes.
  let root = thisDir()
  let projDir = projectDir()
  var rel = ""
  if projDir.len >= root.len and projDir[0 ..< root.len] == root:
    rel = projDir[root.len .. ^1]
  else:
    # Cannot happen for a project Nim found this file for (this file is read
    # because it sits in a parent of the project directory).  Stay inside
    # the checkout and stay unique anyway.
    rel = "_outside/"
    for c in projDir:
      rel.add(if c in {'/', '\\', ':'}: '_' else: c)
  while rel.len > 0 and rel[0] in {'/', '\\'}:
    rel = rel[1 .. ^1]

  let suffix =
    if getCommand() == "check": "_check"
    elif defined(release) or defined(danger): "_r"
    else: "_d"
  var cacheDir = root & "/.nimcache"
  if rel.len > 0:
    cacheDir.add("/" & rel)
  switch("nimcache", cacheDir & "/" & project & suffix)
