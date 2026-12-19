/// Claude가 회의에 참여한 순간 김팀장 앱 화면을 앞으로 가져온다 (윈도우 전용, build-37).
///
/// 윈도우는 아무 앱이나 화면을 가져가지 못하게 막는다. 이 코드는 Claude 데스크톱이 띄운
/// 김팀장 커넥터 안에서 돈다. 그래서 사용자가 방금 쓰던 Claude 쪽에서 윈도우의 공식 방법으로
/// 김팀장 앱에 화면을 넘긴다:
///   1) AllowSetForegroundWindow(앱 프로세스)
///   2) 앱의 창을 찾아 최소화돼 있으면 되살리고 SetForegroundWindow
///   3) 그래도 안 되면 작업 표시줄 아이콘만 깜빡인다 (키 입력 흉내 같은 우회는 쓰지 않음)
/// 실패해도 회의에는 아무 영향이 없다 (예외를 밖으로 내지 않음).
library;

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// 결과: 앞으로 가져옴 / 깜빡임만 / 창을 못 찾음 / 윈도우가 아님
enum ReturnResult { front, flashed, noWindow, unsupported }

typedef _EnumProcNative = Int32 Function(IntPtr hwnd, IntPtr lParam);

int _wantPid = 0;
int _found = 0;
late int Function(int, Pointer<Uint32>) _getPid;
late int Function(int) _isVisible;
late int Function(int, int) _getWindow;

int _enumProc(int hwnd, int lParam) {
  final p = calloc<Uint32>();
  try {
    _getPid(hwnd, p);
    // 이 프로세스의 보이는 최상위 창 (주인 창이 없는 것)
    if (p.value == _wantPid && _isVisible(hwnd) != 0 && _getWindow(hwnd, 4 /* GW_OWNER */) == 0) {
      _found = hwnd;
      return 0; // 찾았으니 그만
    }
  } finally {
    calloc.free(p);
  }
  return 1;
}

final class _FlashInfo extends Struct {
  @Uint32()
  external int cbSize;
  @IntPtr()
  external int hwnd;
  @Uint32()
  external int dwFlags;
  @Uint32()
  external int uCount;
  @Uint32()
  external int dwTimeout;
}

/// [pid] 프로세스의 창을 앞으로 가져온다
ReturnResult bringAppToFront(int pid) {
  if (!Platform.isWindows) return ReturnResult.unsupported;
  try {
    final u = DynamicLibrary.open('user32.dll');
    final allow = u.lookupFunction<Int32 Function(Uint32), int Function(int)>('AllowSetForegroundWindow');
    final enumWindows = u.lookupFunction<Int32 Function(Pointer<NativeFunction<_EnumProcNative>>, IntPtr),
        int Function(Pointer<NativeFunction<_EnumProcNative>>, int)>('EnumWindows');
    _getPid = u.lookupFunction<Uint32 Function(IntPtr, Pointer<Uint32>), int Function(int, Pointer<Uint32>)>('GetWindowThreadProcessId');
    _isVisible = u.lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsWindowVisible');
    _getWindow = u.lookupFunction<IntPtr Function(IntPtr, Uint32), int Function(int, int)>('GetWindow');
    final isIconic = u.lookupFunction<Int32 Function(IntPtr), int Function(int)>('IsIconic');
    final showWindow = u.lookupFunction<Int32 Function(IntPtr, Int32), int Function(int, int)>('ShowWindow');
    final setFg = u.lookupFunction<Int32 Function(IntPtr), int Function(int)>('SetForegroundWindow');
    final flash = u.lookupFunction<Int32 Function(Pointer<_FlashInfo>), int Function(Pointer<_FlashInfo>)>('FlashWindowEx');

    allow(pid);
    _wantPid = pid;
    _found = 0;
    enumWindows(Pointer.fromFunction<_EnumProcNative>(_enumProc, 0), 0);
    final hwnd = _found;
    if (hwnd == 0) return ReturnResult.noWindow;
    if (isIconic(hwnd) != 0) showWindow(hwnd, 9 /* SW_RESTORE */);
    if (setFg(hwnd) != 0) return ReturnResult.front;
    final f = calloc<_FlashInfo>();
    try {
      f.ref
        ..cbSize = sizeOf<_FlashInfo>()
        ..hwnd = hwnd
        ..dwFlags = 3 | 12 // FLASHW_ALL | FLASHW_TIMERNOFG: 앱을 볼 때까지 깜빡임
        ..uCount = 0
        ..dwTimeout = 0;
      flash(f);
    } finally {
      calloc.free(f);
    }
    return ReturnResult.flashed;
  } catch (_) {
    return ReturnResult.noWindow;
  }
}
