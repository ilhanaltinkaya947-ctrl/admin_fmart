import 'dart:async';

import 'package:dio/dio.dart';
import '../services/connection_health.dart';
import '../storage/token_storage.dart';

class ApiClient {
  final Dio dio;
  final TokenStorage tokenStorage;
  final void Function() onUnauthorized;

  /// Lock to prevent concurrent token refresh attempts.
  Completer<bool>? _refreshCompleter;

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

        final ok = await _refresh();
        if (!ok) {
          onUnauthorized();
          return handler.next(e);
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

  Future<bool> _refresh() async {
    // If a refresh is already in progress, wait for its result.
    if (_refreshCompleter != null) {
      return _refreshCompleter!.future;
    }

    _refreshCompleter = Completer<bool>();

    try {
      final refresh = await tokenStorage.getRefreshToken();
      if (refresh == null || refresh.isEmpty) {
        _refreshCompleter!.complete(false);
        return false;
      }

      final resp = await dio.post('/gw/auth/refresh', data: {
        'refresh_token': refresh,
      });

      final access = resp.data['access_token'] as String?;
      final newRefresh = resp.data['refresh_token'] as String?;
      if (access == null || newRefresh == null) {
        _refreshCompleter!.complete(false);
        return false;
      }

      await tokenStorage.saveTokens(access: access, refresh: newRefresh);
      _refreshCompleter!.complete(true);
      return true;
    } catch (_) {
      await tokenStorage.clear();
      _refreshCompleter!.complete(false);
      return false;
    } finally {
      _refreshCompleter = null;
    }
  }
}
