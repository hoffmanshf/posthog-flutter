import 'package:flutter/material.dart';
import 'package:posthog_flutter/posthog_flutter.dart';
import 'package:posthog_flutter/src/posthog_internal_events.dart';
import 'package:posthog_flutter/src/replay/mask/posthog_mask_controller.dart';

import 'replay/change_detector.dart';
import 'replay/native_communicator.dart';
import 'replay/screenshot/screenshot_capturer.dart';

class PostHogWidget extends StatefulWidget {
  final Widget child;

  const PostHogWidget({super.key, required this.child});

  @override
  PostHogWidgetState createState() => PostHogWidgetState();
}

class PostHogWidgetState extends State<PostHogWidget> {
  ChangeDetector? _changeDetector;
  ScreenshotCapturer? _screenshotCapturer;
  NativeCommunicator? _nativeCommunicator;

  bool _isCapturing = false;
  bool _disposed = false;

  /// Last answer from the native `isSessionReplayActive` probe.
  ///
  /// The change detector runs for the whole process once `config.sessionReplay`
  /// is on, and [ScreenshotCapturer.captureScreenshot] does its expensive
  /// synchronous work — `RenderRepaintBoundary.toImage()` plus a full element
  /// tree walk — *before* it awaits `isSessionReplayActive()` and throws the
  /// result away. Users whose recording is gated off natively (feature flag,
  /// sampling, a paused/stopped session) therefore paid the full capture cost
  /// on every tick. Gating the tick on the last known native answer makes that
  /// cost zero for them; activation is delayed by at most one tick, since the
  /// probe below refreshes the cache for the *next* tick.
  bool _nativeReplayActive = false;

  /// Guards a probe that is in flight across a stop, so its late answer cannot
  /// restore a stale `true` after recording has been turned off.
  int _probeEpoch = 0;

  Future<void>? _nativeProbe;

  @override
  void initState() {
    super.initState();

    final config = Posthog().config;
    if (config == null) {
      return;
    }

    if (config.sessionReplay) {
      _initComponents(config);
      _changeDetector?.start();
    }

    // start listening for session recording toggles
    PostHogInternalEvents.sessionRecordingActive.addListener(
      _onSessionRecordingChanged,
    );
  }

  void _initComponents(PostHogConfig config) {
    final throttleDelay = config.sessionReplayConfig.throttleDelay;
    _screenshotCapturer = ScreenshotCapturer(config);
    _nativeCommunicator = NativeCommunicator();
    _changeDetector = ChangeDetector(
      _onChangeDetected,
      interval: throttleDelay,
    );
  }

  void _onSessionRecordingChanged() {
    if (PostHogInternalEvents.sessionRecordingActive.value) {
      _startRecording();
    } else {
      _stopRecording();
    }
  }

  void _startRecording() {
    final config = Posthog().config;
    if (config == null) {
      return;
    }

    if (_changeDetector == null) {
      _initComponents(config);
    }

    _changeDetector?.start();
  }

  void _stopRecording() {
    _probeEpoch++;
    _nativeReplayActive = false;
    _changeDetector?.stop();
    _screenshotCapturer?.cancel();
  }

  // This works as onRootViewsChangedListeners
  void _onChangeDetected() {
    if (_isCapturing) {
      return;
    }

    // Refresh the cache for the NEXT tick. This is the same call the capturer
    // used to make, just hoisted ahead of the expensive synchronous work.
    _refreshNativeReplayActive();

    if (!_nativeReplayActive) {
      return;
    }

    _generateSnapshot();
  }

  /// Asks native whether replay is recording, at most one probe in flight.
  void _refreshNativeReplayActive() {
    if (_nativeProbe != null) {
      return;
    }

    final communicator = _nativeCommunicator;
    if (communicator == null) {
      return;
    }

    final epoch = _probeEpoch;
    _nativeProbe = communicator.isSessionReplayActive().then((active) {
      if (!_disposed && epoch == _probeEpoch) {
        _nativeReplayActive = active;
      }
    }).whenComplete(() {
      _nativeProbe = null;
    });
  }

  Future<void> _generateSnapshot() async {
    if (_disposed) {
      return;
    }

    // Ensure no asynchronous calls occur before this function,
    // as it relies on a consistent state.
    _isCapturing = true;

    try {
      final imageInfo = await _screenshotCapturer?.captureScreenshot();
      if (imageInfo == null || _disposed) {
        return;
      }

      if (imageInfo.shouldSendMetaEvent) {
        await _nativeCommunicator?.sendMetaEvent(
          width: imageInfo.width,
          height: imageInfo.height,
          screen: Posthog().currentScreen,
        );
      }

      if (_disposed) {
        return;
      }

      await _nativeCommunicator?.sendFullSnapshot(
        imageInfo.imageBytes,
        id: imageInfo.id,
        x: imageInfo.x,
        y: imageInfo.y,
      );
    } finally {
      _isCapturing = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      key: PostHogMaskController.instance.containerKey,
      child: Column(
        children: [Expanded(child: Container(child: widget.child))],
      ),
    );
  }

  @override
  void dispose() {
    _disposed = true;

    PostHogInternalEvents.sessionRecordingActive.removeListener(
      _onSessionRecordingChanged,
    );

    _changeDetector?.stop();
    _changeDetector = null;
    _screenshotCapturer?.cancel();
    _screenshotCapturer = null;
    _nativeCommunicator = null;

    super.dispose();
  }
}
