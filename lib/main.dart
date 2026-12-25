import 'dart:async' show unawaited;
import 'dart:io' show Platform;

import 'package:firebase_core/firebase_core.dart';
import 'package:flutter/foundation.dart'
    show debugPrint, defaultTargetPlatform, kDebugMode, kIsWeb, TargetPlatform;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart'
    show ExternalLibrary;
import 'package:material_ui/material_ui.dart';

import 'auth/auth_controller.dart';
import 'chat/lifecycle.dart';
import 'config.dart';
import 'crypto/native/frb_generated.dart';
import 'l10n/strings.dart';
import 'providers.dart';
import 'storage/install_guard.dart';
import 'ui/about_screen.dart';
import 'ui/chats_screen.dart';
import 'ui/device_screens.dart';
import 'ui/theme.dart';
import 'ui/welcome_screen.dart';

/// Callback that verifies/reconciles the paired installation marker.
typedef InstallGuardRunner = Future<void> Function();

Future<void> main() async {
  resolveDevPasskey(isDebug: kDebugMode, flag: devPasskeyFlag);
  WidgetsFlutterBinding.ensureInitialized();
  // Firebase is used only on Android for FCM; iOS uses APNs directly.
  if (!kIsWeb && Platform.isAndroid) {
    try {
      await Firebase.initializeApp();
    } on Object catch (e, st) {
      if (kDebugMode) debugPrint('Firebase.initializeApp failed: $e\n$st');
    }
  }
  // CocoaPods links the static Rust library into this iOS plugin framework.
  final iosLibrary = !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS
      ? ExternalLibrary.open(
          'messenger_signal_native.framework/messenger_signal_native',
        )
      : null;
  await SignalNative.init(externalLibrary: iosLibrary);
  registerThirdPartyLicenses();
  runApp(
    await buildAppRoot(
      reconcile: kIsWeb ? null : reconcilePlatformInstall,
      resetInstall: kIsWeb ? null : resetPlatformInstall,
    ),
  );
}

/// Runs [reconcile] before building the [ProviderScope] so no provider reads
/// secure storage or opens the database before installation reconciliation
/// succeeds. If [reconcile] throws (e.g., locked keychain or transient I/O
/// error), a minimal recovery screen with a Retry button (and auto-retry on
/// resume) is shown instead of leaving the app stuck on the splash screen.
Future<Widget> buildAppRoot({
  InstallGuardRunner? reconcile,
  InstallGuardRunner? resetInstall,
  bool? allowReset,
  Widget Function()? buildApp,
}) async {
  final appBuilder =
      buildApp ?? () => const ProviderScope(child: MessengerApp());
  if (reconcile == null) return appBuilder();
  try {
    await reconcile();
    return appBuilder();
  } on Object catch (e, st) {
    if (kDebugMode) debugPrint('reconcileInstall failed: $e\n$st');
    final canReset = (allowReset ??
            (!kIsWeb && defaultTargetPlatform == TargetPlatform.android)) &&
        resetInstall != null;
    return StartupErrorApp(
      reconcile: reconcile,
      resetInstall: canReset ? resetInstall : null,
      buildApp: appBuilder,
    );
  }
}

/// Minimal fallback UI shown when startup installation reconciliation throws.
/// Retries [reconcile] on user tap and automatically when the app returns to
/// the foreground ([AppLifecycleState.resumed]), mounting [buildApp] once it
/// succeeds. On Android (when [resetInstall] is provided), after
/// [resetAfterFailedRetries] failed retries, offers a user-confirmed local data
/// reset to recover from a permanently broken Keystore.
class StartupErrorApp extends StatefulWidget {
  const StartupErrorApp({
    super.key,
    required this.reconcile,
    required this.buildApp,
    this.resetInstall,
  });

  static const resetAfterFailedRetries = 3;

  final InstallGuardRunner reconcile;
  final InstallGuardRunner? resetInstall;
  final Widget Function() buildApp;

  @override
  State<StartupErrorApp> createState() => _StartupErrorAppState();
}

class _StartupErrorAppState extends State<StartupErrorApp>
    with WidgetsBindingObserver {
  Widget? _app;
  bool _busy = false;
  bool _dialogOpen = false;
  int _failedRetries = 0;
  bool _observing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _observing = true;
  }

  @override
  void dispose() {
    _stopObserving();
    super.dispose();
  }

  void _stopObserving() {
    if (_observing) {
      WidgetsBinding.instance.removeObserver(this);
      _observing = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_dialogOpen) {
      _retry();
    }
  }

  Future<void> _retry() async {
    if (_busy || _app != null) return;
    setState(() => _busy = true);
    try {
      await widget.reconcile();
      if (!mounted) return;
      _stopObserving();
      setState(() {
        _app = widget.buildApp();
        _busy = false;
      });
    } on Object catch (e, st) {
      if (kDebugMode) debugPrint('reconcileInstall retry failed: $e\n$st');
      if (!mounted) return;
      setState(() {
        _failedRetries++;
        _busy = false;
      });
    }
  }

  Future<void> _confirmAndReset(BuildContext dialogContext) async {
    final reset = widget.resetInstall;
    if (reset == null || _busy || _app != null || _dialogOpen) return;
    _dialogOpen = true;
    final bool? confirmed;
    try {
      final s = S.of(dialogContext);
      confirmed = await showDialog<bool>(
        context: dialogContext,
        builder: (ctx) => AlertDialog(
          title: Text(s.startupResetDataTitle),
          content: Text(s.startupResetDataBody),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(s.cancel),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(
                s.startupResetDataConfirm,
                style: TextStyle(color: Theme.of(ctx).colorScheme.error),
              ),
            ),
          ],
        ),
      );
    } finally {
      _dialogOpen = false;
    }
    if (confirmed != true || !mounted || _busy || _app != null) return;
    setState(() => _busy = true);
    try {
      await reset();
      if (!mounted) return;
      _stopObserving();
      setState(() {
        _app = widget.buildApp();
        _busy = false;
      });
    } on Object catch (e, st) {
      if (kDebugMode) debugPrint('resetInstall failed: $e\n$st');
      if (!mounted) return;
      setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_app != null) return _app!;
    final showReset = widget.resetInstall != null &&
        _failedRetries >= StartupErrorApp.resetAfterFailedRetries;
    return _messengerMaterialApp(
      home: Builder(
        builder: (context) {
          final s = S.of(context);
          return Scaffold(
            body: SafeArea(
              child: Center(
                child: Padding(
                  padding: const EdgeInsets.all(32),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(Icons.lock_outline, size: 64),
                      const SizedBox(height: 24),
                      Text(
                        s.startupStorageErrorTitle,
                        style: Theme.of(context).textTheme.headlineSmall,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 12),
                      Text(
                        s.startupStorageErrorBody,
                        textAlign: TextAlign.center,
                      ),
                      const SizedBox(height: 24),
                      FilledButton(
                        onPressed: _busy ? null : _retry,
                        child: Text(s.retry),
                      ),
                      if (showReset) ...[
                        const SizedBox(height: 12),
                        TextButton(
                          onPressed:
                              _busy ? null : () => _confirmAndReset(context),
                          child: Text(
                            s.startupResetDataAction,
                            style: TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}

MaterialApp _messengerMaterialApp({required Widget home}) {
  return MaterialApp(
    onGenerateTitle: (context) => S.of(context).appName,
    localizationsDelegates: S.delegates,
    supportedLocales: S.supportedLocales,
    localeListResolutionCallback: S.resolve,
    theme: lightTheme(),
    darkTheme: darkTheme(),
    home: home,
  );
}

class MessengerApp extends StatelessWidget {
  const MessengerApp({super.key});

  @override
  Widget build(BuildContext context) =>
      _messengerMaterialApp(home: const AuthGate());
}

/// Shows the screen for the current auth stage.
class AuthGate extends ConsumerWidget {
  const AuthGate({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Screens pushed on top (signup) are closed when the stage changes,
    // e.g. right after the account is created.
    ref.listen(authProvider.select((s) => s.stage), (prev, next) {
      if (prev != next) Navigator.of(context).popUntil((r) => r.isFirst);
    });
    ref.listen(updateRequiredProvider, (prev, next) {
      if (next) Navigator.of(context).popUntil((r) => r.isFirst);
    });
    // Reconcile any pending account deletion whenever the app returns to the
    // foreground on any screen with a session (including DeviceConflictScreen),
    // once initial startup loading has finished.
    ref.listen(appLifecycleProvider, (prev, next) {
      if (next == AppLifecycleState.resumed &&
          prev != AppLifecycleState.resumed &&
          ref.read(authProvider).stage != AuthStage.starting) {
        unawaited(
          ref
              .read(authProvider.notifier)
              .reconcilePendingDeletion()
              .catchError((Object _) {}),
        );
      }
    });
    if (ref.watch(updateRequiredProvider)) return const UpdateRequiredScreen();

    return switch (ref.watch(authProvider.select((s) => s.stage))) {
      AuthStage.starting =>
        const Scaffold(body: Center(child: CircularProgressIndicator())),
      AuthStage.signedOut => const WelcomeScreen(),
      AuthStage.deviceSetup => const DeviceSetupScreen(),
      AuthStage.deviceConflict => const DeviceConflictScreen(),
      AuthStage.ready => const ChatsScreen(),
    };
  }
}

/// Shown instead of everything else once the server refused this app version.
class UpdateRequiredScreen extends StatelessWidget {
  const UpdateRequiredScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final s = S.of(context);
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(32),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(Icons.system_update, size: 64),
                const SizedBox(height: 24),
                Text(s.updateRequiredTitle,
                    style: Theme.of(context).textTheme.headlineSmall,
                    textAlign: TextAlign.center),
                const SizedBox(height: 12),
                Text(s.updateRequiredBody, textAlign: TextAlign.center),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
