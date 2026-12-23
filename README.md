# is_unix_socket_user_check

Decides whether the user on the other end of a Unix-domain socket may connect, from
the kernel's peer credentials: Linux's `SO_PEERCRED`, macOS's `LOCAL_PEERCRED`.

```dart
import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';

final check = SocketUserCheck.only(UserId.parse(caller)!);

Future<void> serve(Socket socket) async {
  switch (check.decide(socket)) {
    case Allowed():
      break;
    case final refused:
      stderr.writeln('refused a peer: $refused');
      socket.destroy();
      return;
  }
  // ...
}
```

`decide` returns a sealed `SocketUserVerdict`; only `Allowed` admits the peer:

| verdict | what it carries |
|---|---|
| `Allowed(user)` | the allowed user the kernel named |
| `NotAllowed(seen, allowed)` | the user the kernel named, and the set it is not in |
| `Unread(why)` | why the kernel named no user: a `WhyUnread` |

`WhyUnread` is sealed too, so a caller can switch on each reason:

| reason | when |
|---|---|
| `UnsupportedKernel()` | neither Linux nor macOS; no read is tried |
| `ReadFailed(exception)` | `getsockopt` threw; `osError` carries the errno |
| `ShortAnswer(length:, expected:)` | fewer bytes than the struct holds |
| `OverflowUid(uid)` | Linux's configured overflow uid |
| `OverflowUidUnknown()` | Linux's configured overflow uid could not be read |
| `UnknownXucredVersion(version)` | a macOS `xucred` of a layout this reader does not know |
| `RefusedUid(uid)` | a uid `UserId.parse` refuses (below) |

Every case's `toString` is one line fit for a log.

`allows`, which returns a bool, still works but is deprecated: a bool cannot say
why a peer was refused.

## A socket handed over as a file descriptor

A process started by systemd socket activation with `Accept=yes` holds the
accepted connection as a file descriptor: fd 3 by default (`SD_LISTEN_FDS_START`),
or fd 0 when the unit sets `StandardInput=socket`. dart:io cannot turn an
inherited descriptor into a `Socket`, so `readDescriptor` and `decideDescriptor`
take the descriptor instead and answer the same readings and verdicts:

```dart
switch (check.decideDescriptor(3)) {
  case Allowed():
    break;
  case final refused:
    stderr.writeln('refused a peer: $refused');
    exit(1);
}
```

They call libc's `getsockopt` through dart:ffi with the same options and struct
decoding as the `Socket` read. A descriptor that is not open, or is not a
socket, is `Unread(ReadFailed(...))` carrying the errno (`EBADF`, `ENOTSOCK`).
On a connection accepted from a listening socket, the kernel names the user who
called `connect`, not the owner of the listening socket.

A listening socket has no peer, and is refused with `ENOTCONN`. This matters
under `Accept=no`, where the descriptor systemd hands over is the listening
socket itself: Linux answers `SO_PEERCRED` on it with the user who called
`listen`, so on Linux the reader asks `SO_ACCEPTCONN` first. macOS refuses
`LOCAL_PEERCRED` on a listening socket by itself. A descriptor outside a C
`int` is refused with `EBADF` before any read, since dart:ffi would pass on
only its low 32 bits.

## Unknown is denied

There is no nullable uid to compare. `decide` answers `Unread` whenever the user
cannot be read, and `Unread` is not `Allowed`.

`UserId` comes from `is_logbook_vocabulary`, so a logbook entry and an allow list
name a user with the same type. `UserId.parse` refuses the ids a kernel uses to
say it does not know a user, so none can be in an allow list:

| id | what it is |
|---|---|
| 65534 | Linux's overflow uid, reported for a user unmapped in the reader's user namespace; also `nobody` |
| 4294967294 | macOS's `nobody` |
| 4294967295 | `(uid_t)-1`, reported by Linux for a peer with no credentials |

On Linux the reader also refuses the overflow uid configured in
`/proc/sys/kernel/overflowuid` when it is not 65534. When that file cannot be
read as a 32-bit id, an unmapped peer cannot be told from a real user, so the
reader names no user at all (`OverflowUidUnknown`).

The option buffer starts as all ones, so a uid the kernel never wrote reads as
`(uid_t)-1` and is refused, never as root's 0.

## A user per sender

When the decision depends on who the user is, not only on whether they may connect,
read the user with `SocketUserReader.read` and key the table by `UserId`.
`read` returns `UserRead(user)` or the same `Unread(why)` a verdict carries, and
only `UserRead` has a `UserId` to look up. `userOf`, which returns `UserId?`, is
deprecated for the same reason as `allows`.

## Tests

`SocketUserReader` takes the socket read, the descriptor read and the `/proc`
read as functions, so a test can fake the kernel's answer. Three tests read the
running kernel's answer for real sockets: one through a `Socket`, one through
a descriptor from `socketpair`, and one through a listening descriptor. To run them on Linux from a Mac:

```sh
git ls-files -co --exclude-standard | grep -v pubspec.lock |
  COPYFILE_DISABLE=1 tar --no-xattrs -cf - -T - |
  docker run --rm -i -u 1000:1000 -e HOME=/tmp dart:stable sh -c \
    'mkdir /tmp/w && cd /tmp/w && tar -xf - && dart pub get && dart test'
```

```sh
dart analyze --fatal-infos
dart test
```
