## Allocating a segment file's blocks before it is mapped.
##
## Every segment in this library is a file created under a temporary name,
## sized, mapped `MAP_SHARED`, and initialised through the mapping. Sizing it
## with `ftruncate` alone only moves the end of file: the file is sparse, and a
## block is allocated when its page is first written. Through a mapping that
## write is a page fault, and a fault the file system cannot back -- it is
## full, or the user is over quota on it -- has no errno to return. The kernel
## delivers `SIGBUS` to the creator instead
## (https://man7.org/linux/man-pages/man2/mmap.2.html, "SIGBUS").
##
## So every creator calls `allocateBacking` between `ftruncate` and the
## mapping, and treats a non-zero result as "no segment", the same as any other
## creation failure (reprobuild-pm `spec/RunQuota-Shared-Memory-Structures.md`,
## "Conventions Every Segment Obeys", "Backing before mapping"). Segments are
## sized once and never grown, so the check is needed exactly once, here.
##
## WHAT THIS DOES NOT COVER. On a file system that writes a new block for
## every overwrite (btrfs, ZFS, a snapshotted or compressed file), an allocated
## block is no promise about the next write to it, and a later store can still
## fault when the file system fills. Nothing done at creation closes that. It
## holds on tmpfs, where segments normally live, and on file systems that
## overwrite in place.

when defined(posix):
  import std/posix

  proc allocateBacking*(fd: cint; size: int): cint =
    ## Make the file system commit every block of `fd`'s first `size` bytes.
    ## Returns 0, or the errno that refused the allocation (`ENOSPC`, `EDQUOT`,
    ## ...). Never raises.
    ##
    ## Linux asks with `posix_fallocate`
    ## (https://man7.org/linux/man-pages/man3/posix_fallocate.3.html), which
    ## returns the error rather than setting `errno`. Where the file system
    ## does not support it (`EOPNOTSUPP`, or `EINVAL` from some), and on other
    ## POSIX platforms (macOS has no `posix_fallocate`), every block is written
    ## with zeros, which fails with the same errno a full file system gives any
    ## write. The file is freshly created and sized by `ftruncate`, so it is
    ## all zeros already: writing zeros changes no content.
    if size < 0: return EINVAL
    when defined(linux):
      while true:
        let code = posix_fallocate(fd, Off(0), Off(size))
        if code == 0: return 0
        if code == EINTR: continue
        if code != EOPNOTSUPP and code != EINVAL: return code
        break
    var zeros: array[4096, byte]
    var done = 0
    while done < size:
      let want = min(zeros.len, size - done)
      let wrote = pwrite(fd, addr zeros[0], want, Off(done))
      if wrote < 0:
        if errno == EINTR: continue
        return errno
      # A write that moves nothing and reports no error would loop forever;
      # it can only mean there is no room.
      if wrote == 0: return ENOSPC
      done += wrote
    0
