import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'core/api/api_client.dart';
import 'core/api/api_config.dart';
import 'core/services/new_order_counter.dart';
import 'core/services/morning_check_push.dart';
import 'core/services/staff_push.dart';
import 'core/services/unreachable_alerts.dart';
import 'core/services/connection_health.dart';
import 'core/services/returned_orders_sync.dart';
import 'core/widgets/offline_bar.dart';
import 'core/widgets/unreachable_bar.dart';
import 'core/services/new_order_dialog_guard.dart';
import 'core/services/onesignal_service.dart';
import 'core/services/order_watcher.dart';
import 'core/services/sound_service.dart';
import 'core/storage/prefs_storage.dart';
import 'core/storage/token_storage.dart';

import 'features/auth/data/auth_repository.dart';
import 'features/auth/presentation/login_page.dart';
import 'features/auth/state/auth_cubit.dart';
import 'features/banners/data/banners_repository.dart';
import 'features/banners/state/banners_cubit.dart';
import 'features/news/data/news_repository.dart';
import 'features/news/state/news_cubit.dart';
import 'features/promos/data/promo_repository.dart';
import 'features/promos/state/promos_cubit.dart';
import 'features/broadcast/data/broadcast_repository.dart';

import 'features/customers/data/customers_repository.dart';
import 'features/customers/state/customers_cubit.dart';
import 'features/delivery/data/delivery_repository.dart';
import 'features/delivery/state/delivery_cubit.dart';
import 'features/delivery_slots/data/delivery_slots_repository.dart';
import 'features/delivery_slots/state/slot_templates_cubit.dart';
import 'features/home/presentation/home_shell.dart';
import 'features/stores/data/stores_repository.dart';
import 'features/stores/presentation/store_picker_page.dart';
import 'features/stores/state/store_cubit.dart';

import 'features/orders/data/orders_repository.dart';
import 'features/stock/data/held_products_repository.dart';
import 'features/stock/data/morning_check_repository.dart';
import 'features/stores/data/pickup_stores_repository.dart';
import 'features/orders/presentation/order_details_page.dart';
import 'features/orders/state/orders_cubit.dart';

import 'features/users/data/users_repository.dart';
import 'features/users/state/users_cubit.dart';
import 'core/widgets/unaccepted_bar.dart';

class App extends StatefulWidget {
  final OneSignalService oneSignalService;
  const App({super.key, required this.oneSignalService});

  @override
  State<App> createState() => _AppState();
}

class _AppState extends State<App> with WidgetsBindingObserver {
  final _navKey = GlobalKey<NavigatorState>();

  late final TokenStorage _tokenStorage;
  late final PrefsStorage _prefsStorage;
  late final ApiClient _api;

  late final AuthRepository _authRepo;
  late final StoresRepository _storesRepo;
  late final OrdersRepository _ordersRepo;
  late final HeldProductsRepository _heldProductsRepo;
  late final MorningCheckRepository _morningCheckRepo;
  late final PickupStoresRepository _pickupStoresRepo;
  late final DeliveryRepository _deliveryRepo;
  late final CustomersRepository _customersRepo;
  late final UsersRepository _usersRepo;
  late final BannersRepository _bannersRepo;
  late final NewsRepository _newsRepo;
  late final PromoRepository _promoRepo;
  late final BroadcastRepository _broadcastRepo;
  late final DeliverySlotsRepository _slotsRepo;


  late final SoundService _sound;
  late final NewOrderCounter _newOrderCounter;
  // «Утренняя проверка» push → HomeShell's section (26.10).
  final MorningCheckLauncher _morningCheckLauncher = MorningCheckLauncher();
  OrderWatcher? _watcher;

  // 1.3.4 (77) MED-2: the amber bar and the list cue from server state.
  late final ReturnedOrdersSync _returnedSync;
  Timer? _returnedTimer;
  static const Duration _returnedEvery = Duration(minutes: 3);

  /// Which store [_watcher] was built for. A watcher only carries valid
  /// dedupe state for the store it was created against.
  int? _watcherStoreId;

  // A notification tap that arrived before the app was ready to navigate
  // (cold start: SDK click event fires before the navigator + auth exist).
  // Replayed once the app reaches Authenticated. Latest-tap-wins.
  int? _pendingOpenOrderId;

  @override
  void initState() {
    super.initState();
    // Observe app lifecycle so we can restart the OrderWatcher when the
    // operator brings the app back from background. iOS suspends our
    // Dart timers when the app is sent to background; without an explicit
    // restart, the watcher's _sinceUtc cursor stays frozen at the
    // suspension time and orders that arrive in between get picked up as
    // a single batch only when the next tick runs — and even then, the
    // app's OneSignal foreground listener may already have fired without
    // a sound (the dialog appearing "only after closing+reopening the
    // app" symptom reported on launch day).
    WidgetsBinding.instance.addObserver(this);

    _tokenStorage = TokenStorage();
    _prefsStorage = PrefsStorage();

    _api = ApiClient(
      baseUrl: ApiConfig.baseUrl,
      tokenStorage: _tokenStorage,
      onUnauthorized: _handleUnauthorized,
    );

    _authRepo = AuthRepository(api: _api, tokenStorage: _tokenStorage);
    _deliveryRepo = DeliveryRepository(api: _api);
    _storesRepo = StoresRepository(api: _api);
    _ordersRepo = OrdersRepository(api: _api);
    _heldProductsRepo = HeldProductsRepository(api: _api);
    _morningCheckRepo = MorningCheckRepository(api: _api);
    _pickupStoresRepo = PickupStoresRepository(api: _api);
    _customersRepo = CustomersRepository(api: _api);
    _usersRepo = UsersRepository(api: _api);
    _bannersRepo = BannersRepository(api: _api);
    _newsRepo = NewsRepository(api: _api);
    _promoRepo = PromoRepository(api: _api);
    _broadcastRepo = BroadcastRepository(api: _api);
    _slotsRepo = DeliverySlotsRepository(api: _api);

    _sound = SoundService();
    _newOrderCounter = NewOrderCounter();
    _returnedSync = ReturnedOrdersSync(repo: _ordersRepo);

    _setupOneSignalForegroundHandler();
    _setupOneSignalClickHandler();
  }

  void _handleUnauthorized() {
    // выкидываем в логин при "мертвом" refresh
    final ctx = _navKey.currentContext;
    if (ctx == null) return;

    final authCubit = ctx.read<AuthCubit?>();
    authCubit?.logout();
  }

  void _setupOneSignalForegroundHandler() {
    widget.oneSignalService.onForegroundNotification =
        (data, {title, body}) async {
      // 26.10: the morning stock question is not an order. No siren, no
      // counter, no «Новый заказ» dialog: a quiet banner instead. Must stay
      // the FIRST thing here, before anything an order push does.
      if (isMorningCheckPush(data)) {
        _showMorningCheckBanner(data);
        return;
      }
      // 07.11 (contract B): only `kind == new_order` (or no kind at all, an
      // older server) rings. «Клиент подтвердил заказ», a status change, a
      // refund: a quiet banner and a list refresh. No counter bump, and no
      // markShown either, so the poller still rings when the order really
      // turns paid.
      if (!isNewOrderPush(data)) {
        await _showQuietStaffPush(data, title: title, body: body);
        return;
      }
      // Bump the unread counter immediately — even if the dialog can't
      // open (no nav context, dialog guard busy), the operator should
      // still see the badge on the "Новые" tab next time they look.
      _newOrderCounter.bump();
      // Coordinate with OrderWatcher so push + poll don't stack
      // two new-order dialogs on top of each other.
      if (!newOrderDialogGuard.tryAcquire()) return;

      // Resolve the nav context BEFORE starting the siren: with no context
      // there is no dialog whose dismissal would ever stop it, so we must not
      // start an unstoppable loop. bump()/badge already recorded the order and
      // the OrderWatcher poll re-alerts once a context exists.
      final ctx = _navKey.currentContext;
      if (ctx == null) {
        newOrderDialogGuard.release();
        return;
      }

      // В foreground можно сразу играть звук и обновляться.
      await _sound.ring();
      // Haptic alongside the sound. On iPhone this is a strong tap;
      // on iPad it's a no-op except on Pro models with the Taptic
      // Engine — harmless either way. Picked up by the operator's
      // hand even when the iPad volume is low or muted.
      HapticFeedback.heavyImpact();

      // Попробуем найти order_id в payload (если ты его добавишь на бэке)
      final int? orderId = widget.oneSignalService.tryExtractOrderId(data);
      // Tell the poller this order has had its dialog, so it does not ring
      // again a few seconds later when the order turns paid.
      if (orderId != null) newOrderDialogGuard.markShown(orderId);

      // If the context unmounted while the siren was starting, stop it and
      // bail — otherwise the loop would have no dialog to end it.
      if (!ctx.mounted) {
        unawaited(_sound.stop());
        newOrderDialogGuard.release();
        return;
      }

      alarmShowing.value = true;
      try {
        await showDialog(
          context: ctx,
          barrierDismissible: false,
          builder: (c) => AlertDialog(
            title: const Text('Новый заказ'),
            content: Text(orderId != null ? 'Заказ №$orderId' : 'Поступил новый заказ'),
            actions: [
              TextButton(
                onPressed: () async {
                  await _sound.stop();
                  if (c.mounted) Navigator.of(c).pop();
                },
                // 1.3.0 S2: snooze, never silence (same as the watcher's dialog).
                child: const Text('Напомнить через 3 мин'),
              ),
              ElevatedButton(
                onPressed: () async {
                  await _sound.stop();
                  if (c.mounted) Navigator.of(c).pop();
                  // If the push payload included an order_id, jump straight to
                  // that order's detail. Shared with the background/killed push
                  // TAP path so both routes behave identically. The outer
                  // refresh below still fires regardless, keeping the list
                  // fresh for when the operator backs out of detail.
                  if (orderId != null) {
                    await _openOrderById(orderId);
                  }
                },
                child: const Text('Открыть'),
              ),
            ],
          ),
        );

        // After the dialog closes — regardless of whether the operator
        // tapped "Позже" or "Открыть" — always refresh the orders list.
        // Without this, "Позже" left the list stale until the next 30s
        // background poll landed, which violates the "operator sees new
        // orders within seconds" SLA on busy days. Idempotent: if
        // "Открыть" already triggered a refresh in its branch (via
        // navigating to detail), running it again here is harmless and
        // covers the case where navigation failed.
        final storeId = await _prefsStorage.getSelectedStoreId();
        if (storeId != null && ctx.mounted) {
          ctx.read<OrdersCubit>().refresh(storeId: storeId);
        }
      } finally {
        alarmShowing.value = false;
        // The watcher's 3-minute snooze starts now too, so the same order does
        // not ring again on the next 10 s poll (UX review H1).
        _watcher?.snooze();
        await _sound.stop(); // safety: catches OS-level dismissal
        newOrderDialogGuard.release();
      }
    };
  }

  /// Resolve the selected store, look up the order, and push its detail page.
  /// Shared by the foreground "Открыть" dialog button and the background/killed
  /// notification-tap handler so both routes behave identically. Silent on
  /// failure (missing store / lookup error) — the orders list stays the
  /// fallback surface.
  // A bar tap is in flight: a second tap must not open the order twice (critic M5).
  bool _openingFromBar = false;

  // 1.3.3 (76) critic MED-1: one lookup per order at a time, whichever door
  // (bar, push banner, dialog) asked: two quick taps never open it twice.
  final Set<int> _openingIds = {};

  Future<void> _openOrderById(int orderId, {bool fromBar = false}) async {
    if (fromBar) {
      if (_openingFromBar) return;
      _openingFromBar = true;
    }
    if (!_openingIds.add(orderId)) {
      if (fromBar) _openingFromBar = false;
      return;
    }
    try {
      final storeId = await _prefsStorage.getSelectedStoreId();
      if (storeId == null) return;
      final order = await _ordersRepo.getOrderById(
        storeId: storeId,
        orderId: orderId,
      );
      if (order != null) {
        _navKey.currentState?.push(
          MaterialPageRoute(
            builder: (_) => OrderDetailsPage(order: order),
          ),
        );
      } else if (fromBar) {
        // Critic LOW-1: a gone order must not keep the amber bar up forever.
        unreachableAlerts.dismiss(orderId);
        _barMessage('Заказ №$orderId не найден. Обновите список.');
      }
    } catch (_) {
      // lookup failed — operator can still find it in the list
      if (fromBar) _barMessage('Не удалось открыть заказ №$orderId. Проверьте интернет.');
    } finally {
      _openingIds.remove(orderId);
      if (fromBar) _openingFromBar = false;
    }
  }

  void _barMessage(String text) {
    final ctx = _navKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(content: Text(text)));
  }

  void _setupOneSignalClickHandler() {
    widget.oneSignalService.onNotificationClick = (data, {title, body}) async {
      // Push TAPPED while backgrounded or killed. Record it for the badge, then
      // route to the order. On a cold start the click can fire before the
      // navigator + auth exist; if so, stash the id and let the AuthCubit
      // listener replay it once Authenticated.
      //
      // 26.10: a morning check push opens that section instead, and is not an
      // order (no counter bump). The launcher holds the request until a
      // HomeShell exists, which covers the cold start.
      if (isMorningCheckPush(data)) {
        _openMorningCheck();
        return;
      }
      // 07.11 (contract B): a tapped push that is not a new order still opens
      // its order, but it is not counted as a new one and does not tell the
      // poller the order has rung: the real «Новый заказ» may still be ahead.
      final isNewOrder = isNewOrderPush(data);
      if (isNewOrder) _newOrderCounter.bump();
      final int? orderId = widget.oneSignalService.tryExtractOrderId(data);
      if (orderId == null) return;
      // 1.3.3 (76) G1, critic MED-1: iOS now shows «Клиент не отвечает» in the
      // foreground too, so its banner tap lands here while the app is open.
      // Never a second copy of an order already on screen, and never an
      // order page over a ringing new-order alarm: keep it in the amber bar.
      if (isCustomerUnreachablePush(data)) {
        if (openOrderScreens.contains(orderId)) {
          unreachableAlerts.dismiss(orderId);
          return;
        }
        if (alarmShowing.value) {
          // 1.3.4 (77) LOW-3: the push's own title and body, so the bar says
          // what the push said (a refusal reads «Курьер везёт заказ
          // обратно», not «Клиент не отвечает»).
          unreachableAlerts.add(orderId,
              quietStaffPushText(data, title: title, body: body, orderId: orderId));
          return;
        }
      }
      // The operator is opening this order: the poller must not ring for it
      // again on resume.
      if (isNewOrder) newOrderDialogGuard.markShown(orderId);

      final navCtx = _navKey.currentContext;
      final navReady = _navKey.currentState != null && navCtx != null;
      final isAuthed =
          navReady && navCtx.read<AuthCubit?>()?.state is Authenticated;
      if (!navReady || !isAuthed) {
        _pendingOpenOrderId = orderId;
        return;
      }
      await _openOrderById(orderId);
    };
  }

  /// Foreground staff push that is not a new order (contract B): a banner with
  /// the push's own text, a quiet list refresh, never a siren or a dialog.
  Future<void> _showQuietStaffPush(
    Map<String, dynamic> data, {
    String? title,
    String? body,
  }) async {
    final orderId = widget.oneSignalService.tryExtractOrderId(data);
    final storeId = await _prefsStorage.getSelectedStoreId();
    final ctx = _navKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    if (storeId != null) {
      unawaited(ctx.read<OrdersCubit>().refreshQuietly(storeId: storeId));
    }
    // G1 (76): «Клиент не отвечает» stays as a bar above every screen until
    // its order opens (iOS has shown the banner with sound already). Not
    // when that order is on screen right now: the cashier is looking at it.
    if (orderId != null && isCustomerUnreachablePush(data)) {
      final authed = ctx.read<AuthCubit?>()?.state is Authenticated;
      if (authed && !openOrderScreens.contains(orderId)) {
        unreachableAlerts.add(
          orderId,
          quietStaffPushText(data, title: title, body: body, orderId: orderId),
        );
      }
      return;
    }
    final messenger = ScaffoldMessenger.maybeOf(ctx);
    if (messenger == null) return;
    messenger.showSnackBar(SnackBar(
      content: Text(quietStaffPushText(
        data,
        title: title,
        body: body,
        orderId: orderId,
      )),
      // 4 s like the morning banner: snackbars queue on the root messenger,
      // and an order screen's own toast must not wait behind a stack of these.
      duration: const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      action: orderId == null
          ? null
          : SnackBarAction(
              label: 'Открыть',
              onPressed: () => unawaited(_openOrderById(orderId)),
            ),
    ));
  }

  /// Foreground morning check push: a banner, never blocking, never ringing.
  /// Short (4 s): snackbars queue, and an order screen's own message («Не
  /// удалось сохранить ответ», a refund result) must not wait behind it. The
  /// system notification stays in the tray for anyone who missed it.
  void _showMorningCheckBanner(Map<String, dynamic> data) {
    final ctx = _navKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(ctx);
    if (messenger == null) return;
    messenger.showSnackBar(SnackBar(
      content: Text(morningCheckBannerText(morningCheckCount(data))),
      duration: const Duration(seconds: 4),
      behavior: SnackBarBehavior.floating,
      action: SnackBarAction(label: 'Открыть', onPressed: _openMorningCheck),
    ));
  }

  /// Show the «Утренняя проверка» section: back to the shell (an order detail
  /// may be on top), then ask it to switch. Stops at a dialog: a «Новый заказ»
  /// dialog on screen is never closed by a stock question.
  void _openMorningCheck() {
    _navKey.currentState?.popUntil((r) => r.isFirst || r is PopupRoute);
    _morningCheckLauncher.request();
  }

  Future<void> _startWatcherIfPossible() async {
    final storeId = await _prefsStorage.getSelectedStoreId();
    if (storeId == null) return;

    // REUSE the watcher when the store has not changed.
    //
    // This is called on every resume, and it used to stop and RECONSTRUCT,
    // which threw away the watcher's memory of what it had already alarmed
    // for. On an iPad that is locked and unlocked dozens of times a shift,
    // an order still sitting in `paid` re-alarmed on every single unlock:
    // looping siren plus a full-screen, non-dismissible dialog, again and
    // again, until somebody moved the order out of `paid`. The server
    // legitimately keeps returning it, so nothing downstream can save us;
    // the dedupe list is the only thing that does, and it lived on the
    // instance being destroyed.
    //
    // That is worse than an annoyance. This is the one alert channel the
    // store has to trust, and an alarm that cries wolf on every unlock
    // teaches staff to mute it, which is exactly when a real order is missed.
    //
    // start() is safe on a live watcher: it cancels and restarts the timer
    // and ticks immediately, but leaves the dedupe list and the cursor alone.
    if (_watcher != null && _watcherStoreId == storeId) {
      _watcher!.start(interval: const Duration(seconds: 10));
      _startReturnedSync(storeId);
      return;
    }

    // Store actually changed (or first start). Now a fresh watcher is correct:
    // the dedupe list refers to another store's orders.
    // A real store switch (not the first start): another store's returned
    // orders must not stay on this one's bar or list (77).
    final switched = _watcherStoreId != null && _watcherStoreId != storeId;
    await _watcher?.stop();
    _watcherStoreId = storeId;
    if (switched) {
      _returnedSync.reset();
      unreachableAlerts.clear();
    }

    _watcher = OrderWatcher(
      prefsStorage: _prefsStorage,
      ordersRepository: _ordersRepo,
      sound: _sound,
      navigatorKey: _navKey,
      // A paid order the list has not shown yet: refresh it quietly, even
      // when the dialog is busy or was already shown by the push.
      onNewOrders: (storeId) {
        final ctx = _navKey.currentContext;
        if (ctx == null || !ctx.mounted) return;
        unawaited(ctx.read<OrdersCubit>().refreshQuietly(storeId: storeId));
      },
    );

    // 10s matches the customer-app polling cadence and the "operator sees
    // new orders within seconds" expectation. 30s left a real gap where a
    // walk-up customer order could sit invisible long enough for the
    // operator to assume the system was dead.
    _watcher!.start(interval: const Duration(seconds: 10));
    _startReturnedSync(storeId, force: true);
  }

  /// 1.3.4 (77) MED-2: read the store's returned orders now (unless one ran
  /// within the last minute) and again every [_returnedEvery] while the app
  /// is in front. Timers stop with the app in background; resume restarts.
  void _startReturnedSync(int storeId, {bool force = false}) {
    unawaited(_returnedSync.sync(storeId: storeId, force: force));
    _returnedTimer?.cancel();
    _returnedTimer = Timer.periodic(_returnedEvery, (_) async {
      final id = await _prefsStorage.getSelectedStoreId();
      if (id != null) unawaited(_returnedSync.sync(storeId: id));
    });
  }

  Future<void> _stopWatcher() async {
    await _watcher?.stop();
    _watcher = null;
    _watcherStoreId = null;
    _returnedTimer?.cancel();
    _returnedTimer = null;
    _returnedSync.reset();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    // Resume = operator pulled the iPad out of background or unlocked it
    // with the admin app in foreground. Cheap to call: if no auth/store
    // is selected yet, _startWatcherIfPossible early-returns.
    if (state == AppLifecycleState.resumed) {
      debugPrint('[lifecycle] resumed — restarting OrderWatcher');
      connectionHealth.forgetFailures(); // 77 critic LOW-3
      _startWatcherIfPossible();
      // Re-assert the OneSignal binding on resume. bootstrap() re-binds on a
      // COLD start only; a manager who enables notifications while the app is
      // merely backgrounded returns via a RESUME (no bootstrap) and would stay
      // unsubscribed until a full kill+relaunch — exactly the store 15/16 case
      // (2026-07-06). Idempotent + best-effort; no-op if not authenticated.
      final ctx = _navKey.currentContext;
      if (ctx != null) {
        ctx.read<AuthCubit>().reassertPushBinding();
        _reassertStoreTag(ctx);
      }
    }
  }

  /// 27.10: the 08:30 morning-check push targets the OneSignal tag
  /// `store=<id>`, and tags belong to the logged-in OneSignal USER. The cold
  /// start sets the tag from the saved store BEFORE AuthCubit's network `me()`
  /// and OneSignal.login, so the tag can land on the anonymous user and be
  /// lost (store 2's iPad showed no store tag on 27.10). Set it again once
  /// authenticated and on every resume: OneSignal.login was already called
  /// by then, and the SDK applies operations in call order.
  void _reassertStoreTag(BuildContext ctx) {
    final s = ctx.read<StoreCubit>().state;
    if (s is StoreSelected) {
      widget.oneSignalService.setStoreTag(s.storeId);
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watcher?.stop();
    _watcher = null;
    _returnedTimer?.cancel();
    _newOrderCounter.dispose();
    _morningCheckLauncher.dispose();
    _sound.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MultiRepositoryProvider(
      providers: [
        RepositoryProvider.value(value: _authRepo),
        RepositoryProvider.value(value: _storesRepo),
        RepositoryProvider.value(value: _ordersRepo),
        RepositoryProvider.value(value: _heldProductsRepo),
        RepositoryProvider.value(value: _morningCheckRepo),
        RepositoryProvider.value(value: _morningCheckLauncher),
        RepositoryProvider.value(value: _pickupStoresRepo),
        RepositoryProvider.value(value: _customersRepo),
        RepositoryProvider.value(value: _usersRepo),
        RepositoryProvider.value(value: _prefsStorage),
        RepositoryProvider.value(value: _deliveryRepo),
        RepositoryProvider.value(value: _broadcastRepo),
        RepositoryProvider.value(value: widget.oneSignalService),
        RepositoryProvider.value(value: _newOrderCounter),
      ],
      child: MultiBlocProvider(
        providers: [
          BlocProvider(
            create: (_) => AuthCubit(
              tokenStorage: _tokenStorage,
              authRepository: _authRepo,
            )..bootstrap(),
          ),
          BlocProvider(
            create: (_) => StoreCubit(
              storesRepository: _storesRepo,
              prefsStorage: _prefsStorage,
              oneSignalService: widget.oneSignalService,
            )..bootstrap(),
          ),
          BlocProvider(
            create: (_) => OrdersCubit(
              ordersRepository: _ordersRepo,
            ),
          ),
          BlocProvider(
            create: (_) => CustomersCubit(repository: _customersRepo),
          ),
          BlocProvider(
            create: (_) => UsersCubit(repository: _usersRepo),
          ),
          BlocProvider(create: (_) => DeliveryCubit(repo: _deliveryRepo)),
          BlocProvider(create: (_) => BannersCubit(repo: _bannersRepo)),
          BlocProvider(create: (_) => NewsCubit(repo: _newsRepo)),
          BlocProvider(create: (_) => PromosCubit(repo: _promoRepo)),
          BlocProvider(create: (_) => SlotTemplatesCubit(repo: _slotsRepo)),
        ],
        child: MaterialApp(
          navigatorKey: _navKey,
          debugShowCheckedModeBanner: false,
          // 1.3.0 S2: the red «Не приняты» bar above every screen.
          // 1.3.4 (77) G11: «Нет связи» on top of everything.
          builder: (context, child) => OfflineBarFrame(child: UnacceptedBarFrame(
            onOpen: (id) {
              _watcher?.snooze(); // they are acting on it: no ring for 3 min
              if (openOrderScreens.contains(id)) return; // already on screen
              unawaited(_openOrderById(id, fromBar: true));
            },
            // 1.3.3 (76) G1: «Клиент не отвечает» under the red bar.
            child: UnreachableBarFrame(
              onOpen: (id) {
                if (openOrderScreens.contains(id)) {
                  unreachableAlerts.dismiss(id); // already on screen
                  return;
                }
                unawaited(_openOrderById(id, fromBar: true));
              },
              child: child ?? const SizedBox.shrink(),
            ),
          )),
          theme: ThemeData(
            colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFEE6F00)),
            useMaterial3: true,
          ),
          localizationsDelegates: const [
            GlobalMaterialLocalizations.delegate,
            GlobalWidgetsLocalizations.delegate,
            GlobalCupertinoLocalizations.delegate,
          ],
          supportedLocales: const [
            Locale('ru'),
            Locale('en'),
            Locale('kk'),
          ],
          locale: const Locale('ru'),
          home: BlocListener<AuthCubit, AuthState>(
            listener: (ctx, state) async {
              if (state is Authenticated) {
                _startWatcherIfPossible();
                _reassertStoreTag(ctx);
                // Replay a notification tap that arrived during cold start,
                // before the navigator/auth were ready. Defer a frame so the
                // router has swapped to the authenticated tree and _navKey has
                // a live navigator to push onto.
                final pending = _pendingOpenOrderId;
                if (pending != null) {
                  _pendingOpenOrderId = null;
                  WidgetsBinding.instance.addPostFrameCallback((_) {
                    _openOrderById(pending);
                  });
                }
              }
              if (state is Unauthenticated) {
                unreachableAlerts.clear(); // G1 (76): not the next user's
                connectionHealth.reset(); // 77 G11
                sessionExpiredNotice.value = false; // 77: the next login starts clean
                await _stopWatcher();
                // Wipe user-scoped state so the next admin signing in
                // on the same device doesn't briefly see the previous
                // user's orders / customer list / selected store, etc.
                // Tokens are already cleared by AuthCubit.logout(); this
                // clears the in-memory cubits + the persisted store
                // selection.
                await ctx.read<StoreCubit>().clearStore();
                ctx.read<OrdersCubit>().reset();
                ctx.read<CustomersCubit>().reset();
                ctx.read<UsersCubit>().reset();
                ctx.read<BannersCubit>().reset();
                ctx.read<NewsCubit>().reset();
                ctx.read<PromosCubit>().reset();
                ctx.read<DeliveryCubit>().reset();
                ctx.read<SlotTemplatesCubit>().reset();
              }
            },
            // 1.3.4 (77) critic LOW-2: «Сменить магазин» used to keep store
            // A's amber bar and list cue on store B until the next resume.
            // Picking a store now restarts the watcher and the sync for it
            // (the store is saved to prefs before StoreSelected is emitted);
            // leaving a store drops its alerts at once.
            child: BlocListener<StoreCubit, StoreState>(
              listener: (ctx, st) {
                if (st is StoreSelected) {
                  final authed = ctx.read<AuthCubit>().state is Authenticated;
                  if (authed && st.storeId != _watcherStoreId) {
                    unawaited(_startWatcherIfPossible());
                  }
                } else if (st is StoreNotSelected) {
                  _returnedSync.reset();
                  unreachableAlerts.clear();
                }
              },
              child: const _RootRouter(),
            ),
          ),
        ),
      ),
    );
  }
}

class _RootRouter extends StatelessWidget {
  const _RootRouter();

  @override
  Widget build(BuildContext context) {
    final auth = context.watch<AuthCubit>().state;
    final storeState = context.watch<StoreCubit>().state;

    if (auth is AuthLoading) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }

    if (auth is Unauthenticated) {
      return const LoginPage();
    }

    // Reject non-staff identities. An authenticated token with an
    // unknown/empty/`customer` role must NOT reach the admin shell —
    // previously the router only checked Authenticated, so any valid
    // token got in. Force a logout (post-frame, so we don't mutate the
    // cubit during build) and show a clear message; the next build
    // resolves to LoginPage.
    if (auth is Authenticated && !auth.user.isStaff) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        context.read<AuthCubit>().logout();
      });
      return const Scaffold(
        body: Center(
          child: Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Этот аккаунт не имеет доступа к админ-приложению.',
              textAlign: TextAlign.center,
            ),
          ),
        ),
      );
    }

    // Авторизован: если магазин выбран — главный экран, иначе — экран выбора магазина
    if (storeState is StoreSelected) {
      context.read<OrdersCubit>().ensureLoaded(storeId: storeState.storeId);
      return HomeShell(
        storeId: storeState.storeId,
        storeName: storeState.storeName,
      );
    }

    // StoreNotSelected / StoreLoading / StoreListLoaded / StoreFailure — всё сюда
    return const StorePickerPage();
  }
}
