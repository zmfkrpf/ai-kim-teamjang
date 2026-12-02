import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'paths.dart';

/// 비밀값(API 키 등) 보관. 윈도우에서는 DPAPI로 현재 윈도우 사용자에게 묶어 암호화한다.
/// 다른 윈도우 계정이나 다른 PC로 파일을 복사해도 풀리지 않는다.
/// (같은 윈도우 사용자로 실행되는 다른 프로그램까지 막지는 못한다.)
class Vault {
  final KimPaths paths;
  Vault(this.paths);

  File _file(String name) => File('${paths.secrets.path}${Platform.pathSeparator}$name.bin');

  bool has(String name) => _file(name).existsSync();

  void write(String name, String value) {
    paths.ensure();
    final plain = utf8.encode(value);
    final sealed = Platform.isWindows ? _Dpapi.protect(plain) : plain;
    final f = _file(name);
    final tmp = File('${f.path}.tmp')..writeAsBytesSync(sealed, flush: true);
    tmp.renameSync(f.path);
  }

  String? read(String name) {
    final f = _file(name);
    if (!f.existsSync()) return null;
    final bytes = f.readAsBytesSync();
    final plain = Platform.isWindows ? _Dpapi.unprotect(bytes) : bytes;
    return utf8.decode(plain);
  }

  void delete(String name) {
    final f = _file(name);
    if (f.existsSync()) f.deleteSync();
  }

}

final class _Blob extends Struct {
  @Uint32()
  external int cbData;
  external Pointer<Uint8> pbData;
}

typedef _CryptNative = Int32 Function(Pointer<_Blob>, Pointer<Void>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, Uint32, Pointer<_Blob>);
typedef _CryptDart = int Function(Pointer<_Blob>, Pointer<Void>, Pointer<_Blob>, Pointer<Void>, Pointer<Void>, int, Pointer<_Blob>);
typedef _LocalFreeNative = Pointer<Void> Function(Pointer<Void>);
typedef _LocalFreeDart = Pointer<Void> Function(Pointer<Void>);

/// 윈도우 DPAPI (CryptProtectData / CryptUnprotectData), 현재 사용자 범위
class _Dpapi {
  static const _uiForbidden = 0x1;

  static Uint8List protect(List<int> data) => _call('CryptProtectData', data);
  static Uint8List unprotect(List<int> data) => _call('CryptUnprotectData', data);

  static Uint8List _call(String fn, List<int> data) {
    final crypt = DynamicLibrary.open('crypt32.dll');
    final kernel = DynamicLibrary.open('kernel32.dll');
    final f = crypt.lookupFunction<_CryptNative, _CryptDart>(fn);
    final localFree = kernel.lookupFunction<_LocalFreeNative, _LocalFreeDart>('LocalFree');
    final input = calloc<_Blob>();
    final output = calloc<_Blob>();
    final buf = calloc<Uint8>(data.isEmpty ? 1 : data.length);
    try {
      buf.asTypedList(data.length).setAll(0, data);
      input.ref
        ..cbData = data.length
        ..pbData = buf;
      final ok = f(input, nullptr, nullptr, nullptr, nullptr, _uiForbidden, output);
      if (ok == 0) throw StateError('$fn 실패');
      final out = Uint8List.fromList(output.ref.pbData.asTypedList(output.ref.cbData));
      localFree(output.ref.pbData.cast());
      return out;
    } finally {
      // 평문이 남지 않게 지운다
      buf.asTypedList(data.length).fillRange(0, data.length, 0);
      calloc.free(buf);
      calloc.free(input);
      calloc.free(output);
    }
  }
}
