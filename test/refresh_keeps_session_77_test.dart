// 1.3.4 (77): a store iPad on weak Wi-Fi never logs out on a refresh that got
// no verdict (timeout, 5xx, no network, captive portal). Only auth-service
// rejecting the refresh token (4xx) ends the session.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:admin_fmart/core/api/api_client.dart';
import 'package:admin_fmart/core/services/connection_health.dart';
import 'package:admin_fmart/core/storage/token_storage.dart';
import 'package:admin_fmart/features/auth/data/auth_repository.dart';
import 'package:admin_fmart/features/auth/models/current_user.dart';
import 'package:admin_fmart/features/auth/state/auth_cubit.dart';
import 'package:admin_fmart/core/widgets/offline_bar.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class MemTokens extends TokenStorage {
  String? access = 'old-access';
  String? refresh = 'old-refresh';
  int clears = 0;
  @override
  Future<String?> getAccessToken() async => access;
  @override
  Future<String?> getRefreshToken() async => refresh;
  @override
  Future<bool> getRememberMe() async => true;
  @override
  Future<bool> hasTokens() async =>
      (access ?? '').isNotEmpty && (refresh ?? '').isNotEmpty;
  @override
  Future<void> saveTokens({required String access, required String refresh, bool rememberMe = true}) async {
    this.access = access;
    this.refresh = refresh;
  }

  @override
  Future<void> clear() async {
    clears++;
    access = null;
    refresh = null;
  }
}

/// What /gw/auth/refresh does in a scenario.
enum RefreshMode { ok, timeout, network, s502, s500, s401, s400, s429, portal }

class FakeAdapter implements HttpClientAdapter {
  FakeAdapter(this.mode);
  RefreshMode mode;
  int refreshCalls = 0;

  ResponseBody _json(int code, Object body) => ResponseBody.fromString(
        jsonEncode(body),
        code,
        headers: {Headers.contentTypeHeader: [Headers.jsonContentType]},
      );

  @override
  Future<ResponseBody> fetch(RequestOptions o, Stream<Uint8List>? body, Future<void>? cancel) async {
    if (o.path.contains('/gw/auth/refresh')) {
      refreshCalls++;
      switch (mode) {
        case RefreshMode.ok:
          return _json(200, {'access_token': 'new-access', 'refresh_token': 'new-refresh'});
        case RefreshMode.timeout:
          throw DioException(requestOptions: o, type: DioExceptionType.receiveTimeout);
        case RefreshMode.network:
          throw DioException(requestOptions: o, type: DioExceptionType.connectionError,
              error: const SocketException('no route'));
        case RefreshMode.s502:
          return _json(502, {'detail': 'Bad gateway'});
        case RefreshMode.s500:
          return _json(500, {'detail': 'boom'});
        case RefreshMode.s401:
          return _json(401, {'detail': 'Invalid refresh token'});
        case RefreshMode.s400:
          return _json(400, {'detail': 'Malformed'});
        case RefreshMode.s429:
          return _json(429, {'detail': 'slow down'});
        case RefreshMode.portal:
          return ResponseBody.fromString('<html>Wi-Fi login</html>', 200,
              headers: {Headers.contentTypeHeader: ['text/html']});
      }
    }
    // Any other call: 401 with the old token, 200 with the new one.
    final auth = o.headers['Authorization'];
    if (auth == 'Bearer new-access') return _json(200, {'ok': true});
    return _json(401, {'detail': 'expired'});
  }

  @override
  void close({bool force = false}) {}
}

class Harness {
  Harness(RefreshMode mode)
      : tokens = MemTokens(),
        health = ConnectionHealth(minSpan: Duration.zero) {
    api = ApiClient(
      baseUrl: 'http://api.test',
      tokenStorage: tokens,
      onUnauthorized: () => logouts++,
      health: health,
      sessionExpiring: expiring,
      refreshRetryFirst: const Duration(milliseconds: 30),
      refreshRetryEvery: const Duration(milliseconds: 60),
    );
    adapter = FakeAdapter(mode);
    api.dio.httpClientAdapter = adapter;
  }
  final MemTokens tokens;
  final ConnectionHealth health;
  final ValueNotifier<bool> expiring = ValueNotifier(false);
  late final ApiClient api;
  late final FakeAdapter adapter;
  int logouts = 0;

  Future<Object?> call() async {
    try {
      final r = await api.dio.get('/gw/order/admin/new-orders');
      return r.statusCode;
    } on DioException catch (e) {
      return e;
    }
  }
}

void main() {
  final made = <Harness>[];
  Harness mk(RefreshMode m) => Harness(m)..let(made.add);
  tearDown(() {
    for (final h in made) {
      h.api.dispose();
    }
    made.clear();
  });

  group('auth-service rotates refresh tokens (60 s replay grace)', () {
    test('lost answer: retried within seconds by itself, session goes on', () async {
      final h = mk(RefreshMode.timeout);
      await h.call();
      h.adapter.mode = RefreshMode.ok; // link back
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(h.adapter.refreshCalls, 2, reason: 'first retry at refreshRetryFirst, no 401 needed');
      expect(h.tokens.access, 'new-access');
      expect(await h.call(), 200);
      expect(h.logouts, 0);
    });

    test('dead link: keeps retrying every few seconds, never logs out', () async {
      final h = mk(RefreshMode.network);
      await h.call();
      await Future<void>.delayed(const Duration(milliseconds: 250));
      expect(h.adapter.refreshCalls, greaterThanOrEqualTo(3));
      expect(h.logouts, 0);
      expect(h.tokens.clears, 0);
    });

    test('refused right after a lost answer: warn, keep going, log out on the next refused normal call', () async {
      final h = mk(RefreshMode.timeout);
      await h.call();
      h.adapter.mode = RefreshMode.s401; // grace passed on the server
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(h.expiring.value, isTrue);
      expect(h.logouts, 0);
      expect(h.tokens.clears, 0);
      // The next normal call is refused (401 with the current access token).
      final r = await h.call();
      expect((r as DioException).response?.statusCode, 401);
      expect(h.logouts, 1);
    });

    test('a refusal with no lost answer before it logs out at once', () async {
      final h = mk(RefreshMode.s401);
      await h.call();
      expect(h.expiring.value, isFalse);
      expect(h.logouts, 1);
    });

    test('two 401s at once share one refresh (one rotation)', () async {
      final h = mk(RefreshMode.ok);
      final rs = await Future.wait([h.call(), h.call(), h.call()]);
      expect(rs, [200, 200, 200]);
      expect(h.adapter.refreshCalls, 1);
    });

    test('the rotated refresh token is written first', () {
      final src = File('lib/core/storage/token_storage.dart').readAsStringSync();
      expect(src.indexOf('await _s.write(key: _kRefresh, value: refresh);'),
          lessThan(src.indexOf('await _s.write(key: _kAccess, value: access);')));
    });

    testWidgets('«Сессия истекла» bar', (t) async {
      final n = ValueNotifier(false);
      await t.pumpWidget(MaterialApp(
        builder: (c, child) => OfflineBarFrame(
            health: ConnectionHealth(), sessionExpiring: n, child: child!),
        home: const Scaffold(body: Text('screen')),
      ));
      expect(find.byKey(const ValueKey('session-expired-bar')), findsNothing);
      n.value = true;
      await t.pump();
      expect(find.text('Сессия истекла, войдите снова.'), findsOneWidget);
      expect(File('lib/app.dart').readAsStringSync(), contains('sessionExpiredNotice.value = false;'));
    });
  });

  test('refresh works: the call is retried with the new token', () async {
    final h = mk(RefreshMode.ok);
    expect(await h.call(), 200);
    expect(h.tokens.access, 'new-access');
    expect(h.logouts, 0);
  });

  for (final mode in [
    RefreshMode.timeout,
    RefreshMode.network,
    RefreshMode.s502,
    RefreshMode.s500,
    RefreshMode.s429,
    RefreshMode.portal,
  ]) {
    test('refresh with no verdict ($mode): session kept, call fails as no link, not as 401', () async {
      final h = mk(mode);
      final r = await h.call();
      expect(r, isA<DioException>());
      final e = r as DioException;
      expect(e.type, DioExceptionType.connectionError);
      expect(e.response, isNull, reason: 'a caller must never read this as a 401 and log out');
      expect(h.logouts, 0);
      expect(h.tokens.clears, 0);
      expect(h.tokens.refresh, 'old-refresh');
    });
  }

  for (final mode in [RefreshMode.s401, RefreshMode.s400]) {
    test('auth-service rejects the refresh token ($mode): log out', () async {
      final h = mk(mode);
      final r = await h.call();
      expect((r as DioException).response?.statusCode, 401);
      expect(h.logouts, 1);
      expect(h.tokens.clears, 1);
    });
  }

  test('no verdict: backoff, then the next 401 refreshes and the session goes on', () async {
    final h = mk(RefreshMode.timeout);
    await h.call();
    await h.call(); // within the backoff: no second refresh attempt
    expect(h.adapter.refreshCalls, 1);
    expect(h.logouts, 0);
  });

  test('which refresh answers are definite', () {
    for (final c in [400, 401, 403, 422]) {
      expect(refreshErrorIsDefinite(c), isTrue, reason: '$c');
    }
    for (final c in [null, 404, 407, 408, 429, 500, 502, 503, 504]) {
      expect(refreshErrorIsDefinite(c), isFalse, reason: '$c');
    }
  });

  group('cold start on weak Wi-Fi', () {
    test('a network error retries and logs in, tokens kept', () async {
      final tokens = MemTokens();
      var n = 0;
      final repo = _Repo(tokens, () {
        n++;
        if (n < 3) {
          throw DioException(
              requestOptions: RequestOptions(path: '/gw/auth/me'),
              type: DioExceptionType.connectionError);
        }
        return _user();
      });
      final waits = <Duration>[];
      final c = AuthCubit(tokenStorage: tokens, authRepository: repo, wait: (d) async => waits.add(d));
      final states = <AuthState>[];
      final sub = c.stream.listen(states.add);
      await c.bootstrap();
      await Future<void>.delayed(Duration.zero);
      expect(states.whereType<Unauthenticated>(), isEmpty, reason: 'never the login screen');
      expect(c.state, isA<Authenticated>());
      expect(waits, [const Duration(seconds: 3), const Duration(seconds: 6)]);
      expect(tokens.clears, 0);
      await sub.cancel();
      await c.close();
    });

    test('a 5xx keeps trying (capped at 30 s); a 401 logs out', () async {
      final tokens = MemTokens();
      var n = 0;
      final repo = _Repo(tokens, () {
        n++;
        final code = n < 6 ? 503 : 401;
        final ro = RequestOptions(path: '/gw/auth/me');
        throw DioException(
            requestOptions: ro,
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: ro, statusCode: code));
      });
      final waits = <Duration>[];
      final c = AuthCubit(tokenStorage: tokens, authRepository: repo, wait: (d) async => waits.add(d));
      await c.bootstrap();
      expect(c.state, isA<Unauthenticated>());
      expect(tokens.clears, 1);
      expect(waits.last, const Duration(seconds: 30));
      await c.close();
    });

    test('a 404 or an unreadable answer: login screen, tokens kept, no endless spinner', () async {
      for (final err in <Object>[
        DioException(
            requestOptions: RequestOptions(path: '/gw/auth/me'),
            type: DioExceptionType.badResponse,
            response: Response(requestOptions: RequestOptions(path: '/gw/auth/me'), statusCode: 404)),
        const FormatException('schema'),
      ]) {
        final tokens = MemTokens();
        var waits = 0;
        final c = AuthCubit(
            tokenStorage: tokens,
            authRepository: _Repo(tokens, () => throw err),
            wait: (d) async => waits++);
        await c.bootstrap();
        expect(c.state, isA<Unauthenticated>(), reason: '$err');
        expect(waits, 0);
        expect(tokens.clears, 0);
        await c.close();
      }
    });

    test('logged out meanwhile: the retry stops', () async {
      final tokens = MemTokens();
      final repo = _Repo(tokens, () {
        throw DioException(
            requestOptions: RequestOptions(path: '/gw/auth/me'),
            type: DioExceptionType.receiveTimeout);
      });
      final c = AuthCubit(
          tokenStorage: tokens,
          authRepository: repo,
          wait: (d) async {
            tokens.access = null;
          });
      await c.bootstrap();
      expect(c.state, isA<Unauthenticated>());
      await c.close();
    });
  });
}

CurrentUser _user() => CurrentUser.fromJson({'id': 1, 'role': 'admin', 'phone': '+77000000000'});

class _Repo extends AuthRepository {
  _Repo(TokenStorage t, this.onMe)
      : super(
            api: ApiClient(
                baseUrl: 'http://localhost',
                tokenStorage: t,
                onUnauthorized: () {},
                health: ConnectionHealth()),
            tokenStorage: t);
  final CurrentUser Function() onMe;
  @override
  Future<CurrentUser> me() async => onMe();
}

extension _Let<T> on T {
  void let(void Function(T) f) => f(this);
}
