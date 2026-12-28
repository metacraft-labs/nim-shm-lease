## Source-library interface for engine-driven consumers such as RunQuota.
## A consumer compiles this library from source: the package exports src/
## through nimPathDirs, so importing it puts src/ on the consumer's Nim path,
## and consuming it neither builds nor runs this repository's test suite.
import repro_project_dsl

package shm_lease:
  uses:
    "nim >=2.0"
    # shm_lease/obsring builds on the shared-memory queue.
    "nim-shm-queue"
    # `just test` runs `test-fence-shape`, and tests/check-fence-shape.sh
    # disassembles the fence-shape driver with `objdump` and refuses to pass
    # without it. The catalog's `objdump` is GNU binutils' (nixpkgs#binutils).
    # Windows is left out: the catalog has no Windows realization of it, and
    # the wake path the script checks is a no-op arm there (README).
    when not defined(windows):
      "objdump"

  library shm_lease
