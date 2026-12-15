"""`openat2(2)`: open a folder beneath a descriptor with no link followed at
any component (two-user-split, slice P3).

Python has no call for it, so this is a `ctypes` system call, the only one
in fleetd: `worker_file.py` (the one caller, in a two-user deployment only)
and every other module stay free of `ctypes`, which
`tests/test_spawn_bypass.py` checks. One function, one system call number.

Where the kernel (before 5.6) or a container's seccomp filter has no
`openat2`, `available()` is False and the caller walks component by
component with `O_NOFOLLOW`.

Stdlib only.
"""

import ctypes
import errno
import os
import sys

# The number on x86-64, arm64 and every other architecture that shares the
# numbers of new calls. Alpha and MIPS add an offset to them; there this
# number is no call (ENOSYS), and the caller walks component by component.
SYS_OPENAT2 = 437
RESOLVE_NO_SYMLINKS = 0x04
RESOLVE_BENEATH = 0x08

_works = None


def open_beneath(dirfd, path, flags):
    """The descriptor of `path` beneath `dirfd`. A link at any component is
    ELOOP, a way out of the tree EXDEV. Raises OSError."""
    # struct open_how: flags, mode, resolve, each 64 bits.
    how = (ctypes.c_uint64 * 3)(flags, 0,
                                RESOLVE_BENEATH | RESOLVE_NO_SYMLINKS)
    call = ctypes.CDLL(None, use_errno=True).syscall
    call.restype = ctypes.c_long
    while True:
        fd = call(ctypes.c_long(SYS_OPENAT2), ctypes.c_int(dirfd),
                  ctypes.c_char_p(os.fsencode(path)), ctypes.byref(how),
                  ctypes.c_size_t(ctypes.sizeof(how)))
        if fd >= 0:
            return int(fd)
        code = ctypes.get_errno()
        if code != errno.EINTR:
            raise OSError(code, os.strerror(code), path)


def available():
    """Whether the call works here. Asked once per process."""
    global _works
    if _works is None:
        _works = False
        if sys.platform.startswith('linux'):
            flags = os.O_RDONLY | os.O_DIRECTORY | os.O_CLOEXEC
            try:
                root = os.open('/', flags)
                try:
                    os.close(open_beneath(root, '.', flags))
                    _works = True
                finally:
                    os.close(root)
            except (OSError, AttributeError, ValueError):
                pass
    return _works
