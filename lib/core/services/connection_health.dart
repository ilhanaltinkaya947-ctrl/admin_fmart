import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';

/// 1.3.4 (77), UX review G11: «нет связи» indicator.
///
/// Before 77 every poll swallowed its errors (order page 8 s, new orders 10 s),
/// so with the store Wi-Fi down the iPad showed a frozen status as if it were
/// current, and the new-order siren was silent with no sign why.
///
/// Fed by ApiClient: every answer from the server (any status code, even an
/// error) proves the link works; a request that got NO answer (timeout, no
/// route, DNS, TLS) or a gateway 502/503/504 counts as a failure. Offline =
/// at least 2 failures in a row spread over at least [minSpan], so one blip,
/// or the burst of parallel calls a screen fires at once, never shows the bar.
class ConnectionHealthState {
  final bool offline;
  /// Critic LOW-4: the gateway answered 502/503/504, so the store's internet
  /// works and the server is the problem: do not send staff to the router.
  final bool serverDown;
  /// The last moment the server answered; null = not yet in this session.
  final DateTime? lastOkAt;
  const ConnectionHealthState({required this.offline, this.lastOkAt, this.serverDown = false});
}

class ConnectionHealth extends ValueNotifier<ConnectionHealthState> {
  ConnectionHealth({this.minSpan = const Duration(seconds: 15)})
      : super(const ConnectionHealthState(offline: false));

  final Duration minSpan;
  int _fails = 0;
  DateTime? _firstFailAt;
  DateTime? _lastOkAt;

  void ok([DateTime? now]) {
    _fails = 0;
    _firstFailAt = null;
    _lastOkAt = now ?? DateTime.now();
    // Notify only when the bar has to go away. While online nobody needs
    // the time; failed() reads _lastOkAt when the bar turns on.
    if (value.offline) {
      value = ConnectionHealthState(offline: false, lastOkAt: _lastOkAt);
    }
  }

  void failed([DateTime? now, bool serverDown = false]) {
    final t = now ?? DateTime.now();
    _fails++;
    _firstFailAt ??= t;
    final off = _fails >= 2 && t.difference(_firstFailAt!) >= minSpan;
    if (off && (!value.offline || value.serverDown != serverDown)) {
      value = ConnectionHealthState(offline: true, lastOkAt: _lastOkAt, serverDown: serverDown);
    }
  }

  /// Critic LOW-3: the app came back from the lock screen. A failure from
  /// before the lock must not pair with the request that dies on unlock and
  /// flash the bar; the time of the last good answer stays.
  void forgetFailures() {
    _fails = 0;
    _firstFailAt = null;
  }

  /// Logout: the next user starts clean.
  void reset() {
    _fails = 0;
    _firstFailAt = null;
    _lastOkAt = null;
    if (value.offline || value.lastOkAt != null) {
      value = const ConnectionHealthState(offline: false);
    }
  }
}

final ConnectionHealth connectionHealth = ConnectionHealth();

/// 1.3.4 (77): auth-service refused the refresh right after one whose answer
/// was lost. The app keeps working on the current access token and shows
/// «Сессия истекла, войдите снова» until a normal call is refused.
final ValueNotifier<bool> sessionExpiredNotice = ValueNotifier(false);

const String kSessionExpiredText = 'Сессия истекла, войдите снова.';

/// Whether a failed request means "no link to the server" (not a refusal).
bool isNoLinkError(DioException e) {
  switch (e.type) {
    case DioExceptionType.connectionTimeout:
    case DioExceptionType.sendTimeout:
    case DioExceptionType.receiveTimeout:
    case DioExceptionType.connectionError:
      return true;
    case DioExceptionType.cancel:
      return false;
    case DioExceptionType.badCertificate:
    case DioExceptionType.badResponse:
    case DioExceptionType.unknown:
      break;
  }
  final code = e.response?.statusCode;
  // No answer at all (a socket error surfaces as `unknown`): no link.
  if (code == null) return e.type == DioExceptionType.unknown;
  return code == 502 || code == 503 || code == 504;
}

/// «Нет связи с сервером. Данные на 14:32. Проверьте интернет.»
String offlineBarText(DateTime? lastOkAt, {bool serverDown = false}) {
  final head = serverDown ? 'Сервер не отвечает.' : 'Нет связи с сервером.';
  final tail = serverDown ? 'Подождите пару минут.' : 'Проверьте интернет.';
  if (lastOkAt == null) return '$head $tail';
  final t = lastOkAt.toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '$head Данные на ${two(t.hour)}:${two(t.minute)}. $tail';
}
