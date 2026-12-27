# Changelog

## 0.6.0

- Depends on `is_logbook_vocabulary` ^0.12.0. Nothing this package uses
  changed: 0.12.0 adds `Kind.kindsEachUserMaySend` and drops `LogbookEntry`
  and `EntryHash`. It is a breaking release because callers must move to the
  same vocabulary version.

## 0.5.1

- `SocketUserReader.readDescriptor(int)` and
  `SocketUserCheck.decideDescriptor(int)` read the peer's user from a file
  descriptor, such as one handed over by systemd socket activation, through
  libc's `getsockopt`. They answer the same readings and verdicts as `read`
  and `decide`; a descriptor that is not an open socket is
  `Unread(ReadFailed(...))` with the errno. A listening socket is refused with
  `ENOTCONN` (on Linux, `SO_PEERCRED` would name the user who called
  `listen`), and a descriptor outside a C `int` with `EBADF`.
- `SocketUserReader` takes the descriptor read as `readDescriptorOption`, so a
  test can fake it.

## 0.5.0

- Depends on `is_logbook_vocabulary` ^0.11.0. Nothing this package uses
  changed: 0.11.0 renames `Kind.airlockDecisionOnAction` to
  `Kind.flightDirectorDecisionOnAction`. It is a breaking release because
  callers must move to the same vocabulary version.

## 0.4.0

- `UserId` comes from `is_logbook_vocabulary` 0.10.0, the new name of
  `is_logbook_format`. Import it from
  `package:is_logbook_vocabulary/is_logbook_vocabulary.dart`. It is the same
  code under a different package, so it is a different Dart type from the
  format's `UserId`.

## 0.3.0

- `UserId` lives in `is_logbook_format` (0.9.0 and later) and is no longer
  exported here. Import it from `package:is_logbook_format/is_logbook_format.dart`.
- On Linux, when `/proc/sys/kernel/overflowuid` cannot be read as a 32-bit id,
  `read` answers `Unread(OverflowUidUnknown())` instead of naming the peer.
  Before, a configured overflow uid other than 65534 could then pass as a real
  user. `OverflowUidUnknown` is a new `WhyUnread` case.

## 0.2.1

- `ReadFailed.toString` turns line breaks in the exception's text into
  spaces, so every verdict prints on one line, as the README says.

## 0.2.0

- `SocketUserCheck.decide` returns a sealed `SocketUserVerdict`: `Allowed`,
  `NotAllowed(seen, allowed)` or `Unread(why)`, so a caller can log why a peer
  was refused.
- `SocketUserReader.read` returns `UserRead(user)` or `Unread(why)`.
- `WhyUnread` names each way a read falls short: `UnsupportedKernel`,
  `ReadFailed` (with the `SocketException` and its `OSError`), `ShortAnswer`,
  `OverflowUid`, `UnknownXucredVersion` and `RefusedUid`.
- `SocketUserCheck.allows` and `SocketUserReader.userOf` are deprecated in
  favour of `decide` and `read`. Their answers are unchanged.

## 0.1.0

- First release: `UserId`, `SocketUserReader` and `SocketUserCheck`.
