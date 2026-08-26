import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_internal_events.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';
import 'package:posthog_flutter/src/replay/screenshot/screenshot_capturer.dart';

/// The change detector ticks once per `throttleDelay`, and every tick used to
/// run `RenderRepaintBoundary.toImage()` plus a full element tree walk BEFORE
/// awaiting the native `isSessionReplayActive()` answer that decides whether
/// any of it is used. These tests pin that:
///
///   * a tick costs nothing while native says recording is off,
///   * activation still happens (one tick later),
///   * a probe in flight across a stop cannot restore a stale `true`,
///   * only the walk the active masking mode consumes is computed.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('posthog_flutter');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> log;
  late bool nativeActive;
  Completer<bool>? pendingProbe;

  int probeCalls() =>
      log.where((c) => c.method == 'isSessionReplayActive').length;

  Future<void> setUpPosthog({
    required bool maskAll,
  }) async {
    final config = PostHogConfig('test-key');
    config.sessionReplay = true;
    final replayConfig = PostHogSessionReplayConfig();
    replayConfig.maskAllTexts = maskAll;
    replayConfig.maskAllImages = maskAll;
    replayConfig.throttleDelay = const Duration(seconds: 1);
    config.sessionReplayConfig = replayConfig;
    await Posthog().setup(config);
  }

  setUp(() {
    log = <MethodCall>[];
    nativeActive = false;
    pendingProbe = null;
    ScreenshotCapturer.debugSyncCaptureCount = 0;
    PostHogMaskController.debugWrapperWalkCount = 0;

    messenger.setMockMethodCallHandler(channel, (MethodCall call) async {
      log.add(call);
      switch (call.method) {
        case 'isSessionReplayActive':
          final completer = pendingProbe;
          if (completer != null) {
            return completer.future;
          }
          return nativeActive;
        default:
          return null;
      }
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    PostHogInternalEvents.sessionRecordingActive.value = false;
  });

  Future<void> pumpWidget(WidgetTester tester) async {
    await tester.pumpWidget(
      const PostHogWidget(
        child: MaterialApp(home: Scaffold(body: Text('x'))),
      ),
    );
    await tester.pump();
  }

  /// Unmounts the tree and drains the capture pipeline's timers, so the
  /// framework's end-of-test "a Timer is still pending" invariant holds.
  Future<void> disposeTree(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox.shrink());
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  /// Advances one change-detector interval and drains the post-frame callback
  /// plus any microtasks the probe scheduled.
  ///
  /// The detector's periodic timer only *registers* a post-frame callback, and
  /// `addPostFrameCallback` does not schedule a frame — in a real app the next
  /// frame comes from the running UI. The test has to supply that frame.
  Future<void> tick(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 1));
    tester.binding.scheduleFrame();
    await tester.pump();
    await tester.pump();
  }

  testWidgets('inactive: ticks cost nothing while native says off',
      (tester) async {
    await setUpPosthog(maskAll: true);
    await pumpWidget(tester);

    for (var i = 0; i < 3; i++) {
      await tick(tester);
    }

    expect(ScreenshotCapturer.debugSyncCaptureCount, 0,
        reason: 'no tick may reach toImage while native replay is off');
    expect(probeCalls(), greaterThanOrEqualTo(3),
        reason: 'each tick must still refresh the native answer');

    await disposeTree(tester);
  });

  testWidgets('activation: capture starts one tick after native flips on',
      (tester) async {
    await setUpPosthog(maskAll: true);
    await pumpWidget(tester);

    nativeActive = true;
    await tick(tester); // refreshes the cache; does not capture yet
    expect(ScreenshotCapturer.debugSyncCaptureCount, 0);

    await tick(tester);
    expect(ScreenshotCapturer.debugSyncCaptureCount, greaterThanOrEqualTo(1),
        reason: 'the cached answer must let the NEXT tick capture');

    await disposeTree(tester);
  });

  testWidgets('stop/restart race: a late probe cannot restore a stale true',
      (tester) async {
    await setUpPosthog(maskAll: true);
    await pumpWidget(tester);
    PostHogInternalEvents.sessionRecordingActive.value = true;
    await tester.pump();

    // A tick issues a probe that has not answered yet.
    final inFlight = Completer<bool>();
    pendingProbe = inFlight;
    await tick(tester);
    expect(ScreenshotCapturer.debugSyncCaptureCount, 0);

    // Recording stops while that probe is in flight.
    PostHogInternalEvents.sessionRecordingActive.value = false;
    await tester.pump();

    // The stale probe now answers `true`.
    pendingProbe = null;
    inFlight.complete(true);
    await tester.pump();

    // Native is off, recording restarts, one tick runs.
    nativeActive = false;
    PostHogInternalEvents.sessionRecordingActive.value = true;
    await tester.pump();
    await tick(tester);

    expect(ScreenshotCapturer.debugSyncCaptureCount, 0,
        reason: 'the epoch guard must discard the pre-stop answer');

    await disposeTree(tester);
  });

  testWidgets('dead walk: maskAll skips the wrapper walk entirely',
      (tester) async {
    await setUpPosthog(maskAll: true);
    await pumpWidget(tester);

    nativeActive = true;
    await tick(tester);
    await tick(tester);

    expect(ScreenshotCapturer.debugSyncCaptureCount, greaterThanOrEqualTo(1),
        reason: 'guard: the capture path must actually have run');
    expect(PostHogMaskController.debugWrapperWalkCount, 0,
        reason: 'the wrapper list is never consumed under maskAll');

    await disposeTree(tester);
  });

  testWidgets('no-mask path: the wrapper walk still runs', (tester) async {
    await setUpPosthog(maskAll: false);
    await pumpWidget(tester);

    nativeActive = true;
    await tick(tester);
    await tick(tester);

    expect(ScreenshotCapturer.debugSyncCaptureCount, greaterThanOrEqualTo(1));
    expect(PostHogMaskController.debugWrapperWalkCount, greaterThanOrEqualTo(1),
        reason: 'without maskAll the wrapper list IS what gets drawn');

    await disposeTree(tester);
  });
}
