import 'dart:io';
import 'dart:typed_data';

import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;

import 'descriptor_option_read.dart';
import 'socket_user_verdict.dart';
import 'why_unread.dart';

/// The kernels whose peer credentials [SocketUserReader] knows how to read.
enum Kernel {
  linux,
  macos,
  other;

  /// The kernel this program runs on.
  static Kernel get current {
    if (Platform.isLinux) return linux;
    if (Platform.isMacOS) return macos;
    return other;
  }
}

/// Reads a raw socket option from [socket]: what `getsockopt` writes into
/// [option]'s value.
typedef ReadSocketOption = Uint8List Function(
  Socket socket,
  RawSocketOption option,
);

/// Reads a raw socket option from the socket open as file [descriptor]: what
/// `getsockopt` writes into [option]'s value. Throws a [SocketException] when
/// the read fails.
typedef ReadDescriptorOption = Uint8List Function(
  int descriptor,
  RawSocketOption option,
);

Uint8List _getRawOption(Socket socket, RawSocketOption option) =>
    socket.getRawOption(option);

/// Linux's configured overflow uid, or null when it cannot be read or is not
/// a decimal number. The bytes are taken one character each, so no encoding
/// can make the read throw.
int? _linuxOverflowUid() {
  try {
    final bytes = File('/proc/sys/kernel/overflowuid').readAsBytesSync();
    return int.tryParse(String.fromCharCodes(bytes).trim());
  } on FileSystemException {
    return null;
  }
}

/// Reads the user on the other end of a Unix-domain socket from the kernel:
/// Linux's `SO_PEERCRED`, macOS's `LOCAL_PEERCRED`. The socket is a dart:io
/// [Socket], or a file descriptor the process holds, such as one handed over
/// by systemd socket activation.
final class SocketUserReader {
  /// A reader for [kernel], the running one by default. [readOption],
  /// [readDescriptorOption] and [overflowUid] are the socket, descriptor and
  /// `/proc` reads, passed in so a test can fake them.
  SocketUserReader({
    Kernel? kernel,
    this._readOption = _getRawOption,
    this._readDescriptorOption = readRawOptionFromDescriptor,
    this._overflowUid = _linuxOverflowUid,
  }) : _kernel = kernel ?? Kernel.current;

  final Kernel _kernel;
  final ReadSocketOption _readOption;
  final ReadDescriptorOption _readDescriptorOption;
  final int? Function() _overflowUid;

  /// `SOL_SOCKET`, `SO_PEERCRED`, and `struct ucred { pid; uid; gid; }`.
  static const _linuxLevel = 1;
  static const _linuxOption = 17;
  static const _ucredLength = 12;

  /// `SOL_LOCAL`, `LOCAL_PEERCRED`, and `struct xucred { cr_version; cr_uid;
  /// cr_ngroups; cr_groups[16]; }`, whose `cr_version` is `XUCRED_VERSION`.
  static const _macosLevel = 0;
  static const _macosOption = 1;
  static const _xucredLength = 76;
  static const _xucredVersion = 0;

  /// The uid sits after one 32-bit field in both structs.
  static const _uidOffset = 4;

  /// Linux's `SOL_SOCKET`, `SO_ACCEPTCONN` and `ENOTCONN`. Linux answers
  /// `SO_PEERCRED` on a listening socket with the user who called `listen`,
  /// so a descriptor is checked first. macOS answers `LOCAL_PEERCRED` on one
  /// with `ENOTCONN` itself, and does not answer `SO_ACCEPTCONN`.
  static const _linuxAcceptConnLevel = 1;
  static const _linuxAcceptConn = 30;
  static const _linuxNotConnected = 107;

  /// The largest descriptor a C `int` holds; dart:ffi would keep only the low
  /// 32 bits of a larger one, naming another descriptor.
  static const _largestDescriptor = 0x7FFFFFFF;

  /// The user on the other end of [socket], or [Unread] with why the kernel
  /// did not name one.
  SocketUserReading read(Socket socket) =>
      _readWith((option) => _readOption(socket, option));

  /// The user on the other end of the socket open as file [descriptor], or
  /// [Unread] with why the kernel did not name one. A descriptor that is not
  /// open, or not a socket, is [ReadFailed] with the errno. A listening
  /// socket, which has no peer, is [ReadFailed] with `ENOTCONN` on both
  /// kernels.
  SocketUserReading readDescriptor(int descriptor) {
    if (descriptor < 0 || descriptor > _largestDescriptor) {
      return Unread(
        ReadFailed(
          SocketException(
            'descriptor $descriptor is not a C int',
            osError: const OSError('Bad file descriptor', 9),
          ),
        ),
      );
    }
    return _readWith(
      (option) => _readDescriptorOption(descriptor, option),
      mayBeListening: true,
    );
  }

  SocketUserReading _readWith(
    Uint8List Function(RawSocketOption) readOption, {
    bool mayBeListening = false,
  }) {
    try {
      return switch (_kernel) {
        Kernel.linux =>
          (mayBeListening ? _listening(readOption) : null) ??
              _linux(readOption),
        Kernel.macos => _macos(readOption),
        Kernel.other => const Unread(UnsupportedKernel()),
      };
    } on SocketException catch (exception) {
      return Unread(ReadFailed(exception));
    }
  }

  /// The user on the other end of [socket]; null whenever [read] answers
  /// [Unread].
  @Deprecated('Use read, whose Unread says why there is no user.')
  UserId? userOf(Socket socket) => switch (read(socket)) {
    UserRead(:final user) => user,
    Unread() => null,
  };

  /// [Unread] when the Linux socket is listening or its `SO_ACCEPTCONN`
  /// cannot be read; null when it is not listening. The buffer starts as all
  /// ones, so an answer the kernel never wrote reads as listening.
  static SocketUserReading? _listening(
    Uint8List Function(RawSocketOption) readOption,
  ) {
    final buffer = Uint8List(4)..fillRange(0, 4, 0xFF);
    final bytes = readOption(
      RawSocketOption(_linuxAcceptConnLevel, _linuxAcceptConn, buffer),
    );
    if (bytes.length < 4) {
      return Unread(ShortAnswer(length: bytes.length, expected: 4));
    }
    if (ByteData.sublistView(bytes).getUint32(0, Endian.host) == 0) return null;
    return Unread(
      ReadFailed(
        SocketException(
          'a listening socket has no peer',
          osError: OSError('Socket is not connected', _linuxNotConnected),
        ),
      ),
    );
  }

  SocketUserReading _linux(Uint8List Function(RawSocketOption) readOption) =>
      _read(readOption, _linuxLevel, _linuxOption, _ucredLength, (ucred) {
        final uid = ucred.getUint32(_uidOffset, Endian.host);
        final overflow = _overflowUid();
        if (overflow == null || overflow < 0 || overflow > 0xFFFFFFFF) {
          return const Unread(OverflowUidUnknown());
        }
        if (uid == overflow) return Unread(OverflowUid(uid));
        return _user(uid);
      });

  SocketUserReading _macos(Uint8List Function(RawSocketOption) readOption) =>
      _read(readOption, _macosLevel, _macosOption, _xucredLength, (xucred) {
        final version = xucred.getUint32(0, Endian.host);
        if (version != _xucredVersion) {
          return Unread(UnknownXucredVersion(version));
        }
        return _user(xucred.getUint32(_uidOffset, Endian.host));
      });

  static SocketUserReading _user(int uid) => switch (UserId.parse(uid)) {
    final UserId user => UserRead(user),
    null => Unread(RefusedUid(uid)),
  };

  /// Reads the option and hands its bytes to [decode], or answers
  /// [ShortAnswer] when fewer than [length] came back. The buffer starts as
  /// all ones, so a uid the kernel never wrote reads as `(uid_t)-1`, which
  /// [UserId.parse] refuses, never as root's 0.
  SocketUserReading _read(
    Uint8List Function(RawSocketOption) readOption,
    int level,
    int option,
    int length,
    SocketUserReading Function(ByteData struct) decode,
  ) {
    final buffer = Uint8List(length)..fillRange(0, length, 0xFF);
    final bytes = readOption(RawSocketOption(level, option, buffer));
    if (bytes.length < length) {
      return Unread(ShortAnswer(length: bytes.length, expected: length));
    }
    return decode(ByteData.sublistView(bytes));
  }
}
