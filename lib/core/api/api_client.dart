import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../services/connection_health.dart';
import '../storage/token_storage.dart';

class ApiClient {
  final Dio dio;
  final TokenStorage tokenStorage;
  final void Function() onUnauthorized;


  /// 1.3.4 (77) G11: where request outcomes are reported (the app-wide one
  /// unless a test passes its own).
  final ConnectionHealth health;

  /// 77: waits between automatic refresh retries after a refresh with no
  /// verdict. The first comes fast; then every [refreshRetryEvery], so a
  /// link that comes back is used within that time. auth-service rotates the
  /// refresh token and accepts a replay of the old one only for 60 s
  /// (REFRESH_REUSE_GRACE_SECONDS): a refresh whose answer was lost must be
  /// retried well inside that window.
  final Duration refreshRetryFirst;
  final Duration refreshRetryEvery;

  /// 77: a refresh refused right after one with no verdict is probably our own
  /// lost rotation, not a dead session: within this window the app warns and
  /// keeps going until a normal call is refused.
  final Duration lostRotationWindow;

  /// «Сессия истекла, войдите снова» (the bar); app-wide unless a test passes one.
  final ValueNotifier<bool> sessionExpiring;

  ApiClient({
    required String baseUrl,
    required this.tokenStorage,
    required this.onUnauthorized,
    ConnectionHealth? health,
    ValueNotifier<bool>? sessionExpiring,
    this.refreshRetryFirst = const Duration(seconds: 3),
    this.refreshRetryEvery = const Duration(seconds: 5),
    this.lostRotationWindow = const Duration(minutes: 15),
  }) : health = health ?? connectionHealth,
       sessionExpiring = sessionExpiring ?? sessionExpiredNotice,
       dio = Dio(BaseOptions(
    baseUrl: baseUrl,
    connectTimeout: const Duration(seconds: 20),
    receiveTimeout: const Duration(seconds: 20),
  )) {
    dio.interceptors.add(InterceptorsWrapper(
      onRequest: (options, handler) async {
        final access = await tokenStorage.getAccessToken();
        if (access != null && access.isNotEmpty) {
          options.headers['Authorization'] = 'Bearer $access';
        }
        handler.next(options);
      },
      // 1.3.4 (77) G11: every server answer proves the link; see ConnectionHealth.
      onResponse: (resp, handler) {
        final code = resp.statusCode ?? 200;
        if (code == 502 || code == 503 || code == 504) {
          this.health.failed(null, true);
        } else {
          this.health.ok();
        }
        handler.next(resp);
      },
      onError: (e, handler) async {
        if (isNoLinkError(e)) {
          this.health.failed(null, e.response != null);
        } else if (e.response != null) {
          this.health.ok();
        }
        final code = e.response?.statusCode;

        // Skip the refresh-on-401 dance for /gw/auth/refresh itself.
        // Without this guard, an expired refresh token caused a deadlock:
        //   /gw/auth/me 401 → _refresh() → POST /gw/auth/refresh 401 →
        //   onError fires again → calls _refresh() → sees _refreshCompleter
        //   != null → awaits the outer completer → outer completer can't
        //   resolve until the POST returns → POST is stuck in onError →
        //   permanent hang at cold-start loader. Managers reported this
        //   2026-05-28 (white spinner on launch, never resolved).
        final isRefreshRequest =
            e.requestOptions.path.contains('/gw/auth/refresh');
        if (isRefreshRequest) {
          return handler.next(e);
        }

        // Только 401 и только один повтор
        if (code != 401 || e.requestOptions.extra['retried'] == true) {
          return handler.next(e);
        }

        // 1.3.4 (77): only a DEFINITE «this session is over» from auth-service
        // logs the iPad out. A refresh that timed out, hit a 5xx, a captive
        // portal or no network keeps the session: the call fails like a
        // network error (never as the 401, which callers read as "log out"),
        // the offline bar shows, polling and the siren carry on, and the next
        // 401 tries again after a backoff.
        final outcome = await _refresh();
        if (outcome == RefreshOutcome.rejected) {
          onUnauthorized();
          return handler.next(e);
        }
        if (outcome == RefreshOutcome.unavailable ||
            outcome == RefreshOutcome.rejectedAfterLoss) {
          return handler.next(DioException(
            requestOptions: e.requestOptions,
            type: DioExceptionType.connectionError,
            error: e.error,
            message: 'token refresh unavailable, session kept',
          ));
        }

        final req = e.requestOptions;
        req.extra['retried'] = true;

        final access = await tokenStorage.getAccessToken();
        if (access != null) req.headers['Authorization'] = 'Bearer $access';

        try {
          final resp = await dio.fetch(req);
          return handler.resolve(resp);
        } catch (err) {
          return handler.next(err is DioException ? err : e);
        }
      },
    ));
  }

  Completer<RefreshOutcome>? _refreshDone;
  Timer? _refreshRetryTimer;
  /// While set, a 401 does not start another refresh: the retry timer owns it.
  bool _refreshRetryPending = false;
  /// When the last refresh ended with no verdict (its answer may be lost).
  DateTime? _lastNoVerdictAt;
  /// The refresh token auth-service refused right after a lost answer. While
  /// it is still the stored one, the next refused NORMAL call logs out.
  String? _doomedRefresh;

  Future<RefreshOutcome> _refresh() async {
    // If a refresh is already in progress, wait for its result.
    if (_refreshDone != null) return _refreshDone!.future;
    if (_refreshRetryPending) return RefreshOutcome.unavailable;
    // Claimed synchronously, before any await: two 401s arriving together
    // must share ONE refresh (a second one would rotate the token twice).
    final done = _refreshDone = Completer<RefreshOutcome>();
    RefreshOutcome out;
    try {
      final stored = await tokenStorage.getRefreshToken();
      if (_doomedRefresh != null && stored == _doomedRefresh) {
        // Warned already; a normal call was refused: now log out for real.
        done.complete(RefreshOutcome.rejected);
        _refreshDone = null;
        return RefreshOutcome.rejected;
      }
      out = await _refreshOnce();
    } catch (_) {
      out = RefreshOutcome.unavailable;
    }
    if (out == RefreshOutcome.unavailable) {
      _lastNoVerdictAt = DateTime.now();
      _scheduleRefreshRetry(first: !_refreshRetryPendingEver);
    } else {
      _cancelRefreshRetry();
      if (out == RefreshOutcome.refreshed) {
        _lastNoVerdictAt = null;
        _doomedRefresh = null;
        if (sessionExpiring.value) sessionExpiring.value = false;
      }
    }
    done.complete(out);
    _refreshDone = null;
    return out;
  }

  // The first retry after a no-verdict comes at [refreshRetryFirst].
  bool _refreshRetryPendingEver = false;

  void _scheduleRefreshRetry({required bool first}) {
    _refreshRetryTimer?.cancel();
    _refreshRetryPending = true;
    _refreshRetryPendingEver = true;
    _refreshRetryTimer = Timer(first ? refreshRetryFirst : refreshRetryEvery, () async {
      _refreshRetryPending = false;
      // Logged out meanwhile: nothing to retry, and nobody to log out again.
      final t = await tokenStorage.getRefreshToken();
      if (t == null || t.isEmpty) {
        _cancelRefreshRetry();
        return;
      }
      final out = await _refresh();
      // A retry nobody is waiting on: a definite refusal ends the session here.
      if (out == RefreshOutcome.rejected) onUnauthorized();
    });
  }

  void _cancelRefreshRetry() {
    _refreshRetryTimer?.cancel();
    _refreshRetryTimer = null;
    _refreshRetryPending = false;
    _refreshRetryPendingEver = false;
  }

  /// Tests: stop the retry timer.
  void dispose() => _cancelRefreshRetry();

  Future<RefreshOutcome> _refreshOnce() async {
    final refresh = await tokenStorage.getRefreshToken();
    if (refresh == null || refresh.isEmpty) {
      // Nothing to refresh with: the session is over for certain.
      return RefreshOutcome.rejected;
    }
    final Response resp;
    try {
      resp = await dio.post('/gw/auth/refresh', data: {
        'refresh_token': refresh,
      });
    } on DioException catch (e) {
      if (refreshErrorIsDefinite(e.response?.statusCode)) {
        final lost = _lastNoVerdictAt;
        if (lost != null && DateTime.now().difference(lost) < lostRotationWindow) {
          // Probably our own rotation whose answer never arrived (weak Wi-Fi,
          // past the 60 s replay grace). Keep the tokens, warn, and let the
          // siren and polling run on the current access token until a normal
          // call is refused (then _refresh answers `rejected`).
          _doomedRefresh = refresh;
          sessionExpiring.value = true;
          return RefreshOutcome.rejectedAfterLoss;
        }
        await tokenStorage.clear();
        return RefreshOutcome.rejected;
      }
      return RefreshOutcome.unavailable; // timeout, no network, 5xx, 408, 429
    }
    final data = resp.data;
    final access = data is Map ? data['access_token'] : null;
    final newRefresh = data is Map ? data['refresh_token'] : null;
    if (access is! String || access.isEmpty || newRefresh is! String || newRefresh.isEmpty) {
      // A 200 without tokens is not auth-service speaking (a captive portal
      // page on store Wi-Fi, a proxy): no verdict, keep the session.
      return RefreshOutcome.unavailable;
    }
    await tokenStorage.saveTokens(access: access, refresh: newRefresh);
    return RefreshOutcome.refreshed;
  }
}

/// What a token refresh concluded.
enum RefreshOutcome {
  refreshed,
  /// auth-service said the refresh token is no good: log out.
  rejected,
  /// No verdict (timeout, network, 5xx, captive portal): keep the session.
  unavailable,
  /// Refused right after a no-verdict refresh: warn, keep going until a
  /// normal call is refused.
  rejectedAfterLoss,
}

/// 1.3.4 (77): only auth-service's own refusal means the refresh token is no
/// good: 401/403 (invalid, revoked), 400/422 (malformed). Anything else
/// (408, 429, 407 from a proxy, a portal's 404, no status at all, 5xx) means
/// the token was never judged.
bool refreshErrorIsDefinite(int? statusCode) =>
    statusCode == 400 || statusCode == 401 || statusCode == 403 || statusCode == 422;
