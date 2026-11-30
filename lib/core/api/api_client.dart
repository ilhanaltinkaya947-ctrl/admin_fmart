import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';
import '../services/connection_health.dart';
import '../storage/token_storage.dart';

class ApiClient {
  final Dio dio;
  final TokenStorage tokenStorage;
  final void Function() onUnauthorized;


  /// 1.3.4 (77) G11: where request outcomes are reported (the app-wide one
  /// unless a test passes its own).
  final ConnectionHealth health;

  ApiClient({
    required String baseUrl,
    required this.tokenStorage,
    required this.onUnauthorized,
    ConnectionHealth? health,
  }) : health = health ?? connectionHealth,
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
        if (outcome == RefreshOutcome.unavailable) {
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

  /// After a refresh that could not reach a verdict: no new attempt before
  /// this moment (5 s, doubling, at most 60 s), so a dead link is not hammered.
  DateTime _refreshRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
  int _refreshUnavailableStreak = 0;
  Completer<RefreshOutcome>? _refreshDone;

  Future<RefreshOutcome> _refresh() async {
    // If a refresh is already in progress, wait for its result.
    if (_refreshDone != null) return _refreshDone!.future;
    if (DateTime.now().isBefore(_refreshRetryAt)) return RefreshOutcome.unavailable;
    final done = _refreshDone = Completer<RefreshOutcome>();
    RefreshOutcome out;
    try {
      out = await _refreshOnce();
    } catch (_) {
      out = RefreshOutcome.unavailable;
    }
    if (out == RefreshOutcome.unavailable) {
      _refreshUnavailableStreak++;
      final secs = min(5 * (1 << min(_refreshUnavailableStreak - 1, 4)), 60);
      _refreshRetryAt = DateTime.now().add(Duration(seconds: secs));
    } else {
      _refreshUnavailableStreak = 0;
      _refreshRetryAt = DateTime.fromMillisecondsSinceEpoch(0);
    }
    done.complete(out);
    _refreshDone = null;
    return out;
  }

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
}

/// 1.3.4 (77): only a 4xx answer from the refresh endpoint means the refresh
/// token is no good (401/403 invalid or revoked, 400/422 malformed). 408 and
/// 429 are "try later"; no status at all (timeout, no network) and 5xx mean
/// the server never judged the token.
bool refreshErrorIsDefinite(int? statusCode) =>
    statusCode != null &&
    statusCode >= 400 &&
    statusCode < 500 &&
    statusCode != 408 &&
    statusCode != 429;
