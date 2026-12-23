import 'dart:ffi';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

typedef _GetsockoptNative = Int32 Function(
  Int32,
  Int32,
  Int32,
  Pointer<Uint8>,
  Pointer<Uint32>,
);
typedef _Getsockopt = int Function(
  int,
  int,
  int,
  Pointer<Uint8>,
  Pointer<Uint32>,
);

final _libc = DynamicLibrary.process();

final _malloc = _libc
    .lookupFunction<
      Pointer<Uint8> Function(IntPtr),
      Pointer<Uint8> Function(int)
    >('malloc', isLeaf: true);

final _free = _libc
    .lookupFunction<
      Void Function(Pointer<Uint8>),
      void Function(Pointer<Uint8>)
    >('free', isLeaf: true);

final _getsockopt = _libc.lookupFunction<_GetsockoptNative, _Getsockopt>(
  'getsockopt',
  isLeaf: true,
);

/// Called once here, so its first call, which may compile it, is not the
/// one made just after a failed `getsockopt`.
final _errnoLocation = () {
  final errnoLocation = _libc
      .lookupFunction<Pointer<Int32> Function(), Pointer<Int32> Function()>(
        Platform.isMacOS ? '__error' : '__errno_location',
        isLeaf: true,
      );
  errnoLocation();
  return errnoLocation;
}();

final _strerror = _libc
    .lookupFunction<
      Pointer<Uint8> Function(Int32),
      Pointer<Uint8> Function(int)
    >('strerror', isLeaf: true);

/// [_strerror]'s text for [errno], one byte per character, so no encoding can
/// make the read throw.
String _describe(int errno) {
  final text = _strerror(errno);
  if (text == nullptr) return '';
  final codes = <int>[];
  for (var i = 0; text[i] != 0; i++) {
    codes.add(text[i]);
  }
  return String.fromCharCodes(codes);
}

/// Reads [option] from the socket open as [descriptor] with libc's
/// `getsockopt`, starting from [option]'s value as the buffer, and answers the
/// bytes the kernel says it wrote. Throws a [SocketException] carrying errno
/// when `getsockopt` fails. The calls are leaf calls, so the runtime rarely
/// runs between `getsockopt` and the errno read; errno only names the failure,
/// which is refused whatever it says.
Uint8List readRawOptionFromDescriptor(int descriptor, RawSocketOption option) {
  final length = option.value.length;
  // The value, then a 4-byte aligned socklen_t.
  final sizeOffset = (length + 3) & ~3;
  final memory = _malloc(sizeOffset + 4);
  if (memory == nullptr) {
    throw const SocketException('getsockopt: no memory for the buffer');
  }
  try {
    memory.asTypedList(length).setAll(0, option.value);
    final size = (memory + sizeOffset).cast<Uint32>()..value = length;
    // Looked up before the call, so no lookup runs between it and errno.
    final errnoLocation = _errnoLocation;
    final result = _getsockopt(
      descriptor,
      option.level,
      option.option,
      memory,
      size,
    );
    if (result != 0) {
      final errno = errnoLocation().value;
      throw SocketException(
        'getsockopt failed',
        osError: OSError(_describe(errno), errno),
      );
    }
    return Uint8List.fromList(memory.asTypedList(min(size.value, length)));
  } finally {
    _free(memory);
  }
}
