import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:is_logbook_vocabulary/is_logbook_vocabulary.dart' show UserId;
import 'package:is_unix_socket_user_check/is_unix_socket_user_check.dart';
import 'package:test/test.dart';

final _libc = DynamicLibrary.process();

final _socketpair = _libc
    .lookupFunction<
      Int32 Function(Int32, Int32, Int32, Pointer<Int32>),
      int Function(int, int, int, Pointer<Int32>)
    >('socketpair');

final _malloc = _libc
    .lookupFunction<
      Pointer<Int32> Function(IntPtr),
      Pointer<Int32> Function(int)
    >('malloc');

final _free = _libc
    .lookupFunction<
      Void Function(Pointer<Int32>),
      void Function(Pointer<Int32>)
    >('free');

final _close = _libc.lookupFunction<Int32 Function(Int32), int Function(int)>(
  'close',
);

final _socket = _libc
    .lookupFunction<
      Int32 Function(Int32, Int32, Int32),
      int Function(int, int, int)
    >('socket');

final _bind = _libc
    .lookupFunction<
      Int32 Function(Int32, Pointer<Uint8>, Uint32),
      int Function(int, Pointer<Uint8>, int)
    >('bind');

final _listen = _libc
    .lookupFunction<Int32 Function(Int32, Int32), int Function(int, int)>(
      'listen',
    );

/// A Unix-domain stream socket listening at [path]. macOS's `sockaddr_un`
/// starts with a length byte then a family byte; Linux's with a 16-bit family.
int listeningAt(String path) {
  final descriptor = _socket(1, 1, 0);
  if (descriptor < 0) fail('socket failed');
  const size = 110;
  final address = _malloc(size).cast<Uint8>();
  try {
    final bytes = address.asTypedList(size)..fillRange(0, size, 0);
    if (Platform.isMacOS) {
      bytes[0] = size - 4;
      bytes[1] = 1;
    } else {
      ByteData.sublistView(bytes).setUint16(0, 1, Endian.host);
    }
    bytes.setAll(2, path.codeUnits);
    if (_bind(descriptor, address, size - 4) != 0) fail('bind failed');
    if (_listen(descriptor, 1) != 0) fail('listen failed');
    return descriptor;
  } finally {
    _free(address.cast());
  }
}

/// Two connected Unix-domain stream sockets, `AF_UNIX` and `SOCK_STREAM`
/// being 1 on Linux and macOS.
(int, int) socketPair() {
  final pair = _malloc(8);
  try {
    if (_socketpair(1, 1, 0, pair) != 0) fail('socketpair failed');
    return (pair[0], pair[1]);
  } finally {
    _free(pair);
  }
}

/// A struct of [length] bytes with [first] then [uid] as host-order u32s.
Uint8List struct(int length, {required int first, required int uid}) {
  final bytes = Uint8List(length);
  ByteData.sublistView(bytes)
    ..setUint32(0, first, Endian.host)
    ..setUint32(4, uid, Endian.host);
  return bytes;
}

/// A reader for [kernel] whose descriptor read answers `SO_ACCEPTCONN` with
/// [acceptConn] and every other option with [bytes].
SocketUserReader answering(
  Kernel kernel,
  Uint8List bytes, {
  Uint8List? acceptConn,
}) => SocketUserReader(
  kernel: kernel,
  readOption: (_, _) => fail('socket read for a descriptor'),
  readDescriptorOption: (_, option) =>
      isAcceptConn(option) ? acceptConn ?? Uint8List(4) : bytes,
  overflowUid: () => 65534,
);

bool isAcceptConn(RawSocketOption option) =>
    (option.level, option.option) == (1, 30);

/// A [ReadFailed] whose errno is [errno].
Matcher isFailedWith(int errno) => isUnread(
  isA<ReadFailed>().having((w) => w.osError?.errorCode, 'errno', errno),
);

/// An [Unread] whose reason matches [why].
Matcher isUnread(Matcher why) => isA<Unread>().having((u) => u.why, 'why', why);

Future<int> runningUid() async {
  final result = await Process.run('id', ['-u']);
  return int.parse(
    (result.stdout as String).trim(),
  ); // cast-ok: Process.run decodes stdout to a String by default.
}

void main() {
  group('readDescriptor', () {
    test('asks the descriptor read, not the socket read, for the option', () {
      final asked = <(int, int, int)>[];
      final reader = SocketUserReader(
        kernel: Kernel.linux,
        readOption: (_, _) => fail('socket read for a descriptor'),
        readDescriptorOption: (descriptor, option) {
          asked.add((descriptor, option.level, option.option));
          return isAcceptConn(option)
              ? Uint8List(4)
              : struct(12, first: 42, uid: 1000);
        },
        overflowUid: () => 65534,
      );
      expect(
        reader.readDescriptor(7),
        isA<UserRead>().having((r) => r.user, 'user', UserId.parse(1000)),
      );
      expect(asked, [(7, 1, 30), (7, 1, 17)]);
    });

    test('asks macOS only for LOCAL_PEERCRED', () {
      final asked = <(int, int)>[];
      SocketUserReader(
        kernel: Kernel.macos,
        readDescriptorOption: (_, option) {
          asked.add((option.level, option.option));
          return isAcceptConn(option)
              ? Uint8List(4)
              : struct(76, first: 0, uid: 501);
        },
      ).readDescriptor(3);
      expect(asked, [(0, 1)]);
    });

    test('decodes the same Unread cases as a socket read', () {
      expect(
        answering(
          Kernel.linux,
          struct(12, first: 42, uid: 65534),
        ).readDescriptor(0),
        isUnread(isA<OverflowUid>()),
      );
    });

    test('refuses a listening Linux socket with ENOTCONN', () {
      final listening = Uint8List(4)
        ..buffer.asByteData().setUint32(0, 1, Endian.host);
      expect(
        answering(
          Kernel.linux,
          struct(12, first: 42, uid: 1000),
          acceptConn: listening,
        ).readDescriptor(3),
        isFailedWith(107),
      );
    });

    test('reads an untouched SO_ACCEPTCONN as listening', () {
      final reader = SocketUserReader(
        kernel: Kernel.linux,
        readDescriptorOption: (_, option) => isAcceptConn(option)
            ? option.value
            : struct(12, first: 42, uid: 1000),
        overflowUid: () => 65534,
      );
      expect(reader.readDescriptor(3), isFailedWith(107));
    });

    test('names a short SO_ACCEPTCONN answer', () {
      expect(
        answering(
          Kernel.linux,
          struct(12, first: 42, uid: 1000),
          acceptConn: Uint8List(2),
        ).readDescriptor(3),
        isUnread(
          isA<ShortAnswer>()
              .having((w) => w.length, 'length', 2)
              .having((w) => w.expected, 'expected', 4),
        ),
      );
    });

    test('refuses a descriptor outside a C int without reading', () {
      final reader = SocketUserReader(
        kernel: Kernel.linux,
        readDescriptorOption: (_, _) => fail('read of a wrapped descriptor'),
      );
      for (final descriptor in [-1, 0x80000000, (1 << 32) + 3]) {
        expect(reader.readDescriptor(descriptor), isFailedWith(9));
      }
    });

    test('reads an untouched buffer as an unknown version, never root', () {
      final reader = SocketUserReader(
        kernel: Kernel.macos,
        readDescriptorOption: (_, option) =>
            isAcceptConn(option) ? Uint8List(4) : option.value,
      );
      expect(reader.readDescriptor(0), isUnread(isA<UnknownXucredVersion>()));
    });

    test('carries the OSError when the read throws', () {
      final reader = SocketUserReader(
        kernel: Kernel.linux,
        readDescriptorOption: (_, _) => throw const SocketException(
          'getsockopt failed',
          osError: OSError('Socket operation on non-socket', 88),
        ),
      );
      expect(
        reader.readDescriptor(0),
        isUnread(
          isA<ReadFailed>().having((w) => w.osError?.errorCode, 'errno', 88),
        ),
      );
    });

    test('another kernel is unread without a read', () {
      final reader = SocketUserReader(
        kernel: Kernel.other,
        readDescriptorOption: (_, _) => fail('read on an unknown kernel'),
      );
      expect(reader.readDescriptor(0), isUnread(isA<UnsupportedKernel>()));
    });

    test('decideDescriptor allows, refuses and hands on Unread', () {
      final me = UserId.parse(1000)!;
      SocketUserCheck seeing(Uint8List bytes) =>
          SocketUserCheck.only(me, reader: answering(Kernel.linux, bytes));
      expect(
        seeing(struct(12, first: 1, uid: 1000)).decideDescriptor(3),
        isA<Allowed>().having((v) => v.user, 'user', me),
      );
      expect(
        seeing(struct(12, first: 1, uid: 1001)).decideDescriptor(3),
        isA<NotAllowed>().having((v) => v.seen, 'seen', UserId.parse(1001)),
      );
      expect(
        seeing(Uint8List(0)).decideDescriptor(3),
        isUnread(isA<ShortAnswer>()),
      );
    });
  });

  group('readDescriptor on the running kernel', () {
    final skip = Kernel.current == Kernel.other
        ? 'peer credentials are only read on Linux and macOS'
        : null;

    test(
      'names this process as the user on the other end of a socketpair',
      () async {
        if (Kernel.current == Kernel.linux &&
            !File('/proc/sys/kernel/overflowuid').existsSync()) {
          markTestSkipped('no overflow uid, so every peer is refused');
          return;
        }
        final (one, other) = socketPair();
        addTearDown(() {
          _close(one);
          _close(other);
        });
        final uid = await runningUid();
        expect(
          SocketUserReader().readDescriptor(one),
          isA<UserRead>().having((r) => r.user, 'user', UserId.parse(uid)),
        );
        expect(
          SocketUserCheck.only(UserId.parse(uid)!).decideDescriptor(other),
          isA<Allowed>(),
        );
      },
      skip: skip,
    );

    test('a listening socket is ReadFailed with ENOTCONN', () async {
      final directory = await Directory.systemTemp.createTemp('listening');
      addTearDown(() => directory.delete(recursive: true));
      final descriptor = listeningAt('${directory.path}/socket');
      addTearDown(() => _close(descriptor));
      expect(
        SocketUserReader().readDescriptor(descriptor),
        isFailedWith(Platform.isMacOS ? 57 : 107),
      );
    }, skip: skip);

    test('a descriptor that is not open is ReadFailed with EBADF', () {
      expect(
        SocketUserReader().readDescriptor(0x7FFFFFFF),
        isUnread(
          isA<ReadFailed>()
              .having((w) => w.osError?.errorCode, 'errno', 9)
              .having((w) => '$w', 'text', contains('Bad file descriptor')),
        ),
      );
    }, skip: skip);
  });
}
