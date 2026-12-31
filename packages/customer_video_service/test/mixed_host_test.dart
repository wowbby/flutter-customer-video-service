import 'dart:async';
import 'dart:ui' show AppLifecycleState;
import 'package:customer_video_service/customer_video_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'call_manager_test.dart' show FakeTransport, settings;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakeTransport transport;
  late VideoServiceController controller;
  setUp(() {
    transport = FakeTransport();
  });
  tearDown(() async {
    transport.handler = null;
    await controller.shutdown();
    controller.dispose();
    await transport.stream.close();
  });

  test('deferred native waiting preserves the session without painting a call',
      () async {
    controller = VideoServiceController(
        transport: transport, lifecycleSource: CallLifecycleSource.nativeHost);
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    final id = await controller.beginWaiting(deferNativeWindow: true);
    expect(view()['sessionId'], id);
    expect(view()['admissionPending'], isTrue);
    expect(view()['admissionLoading'], isFalse);
    controller.minimize();
    expect(controller.state.windowMode, CallWindowMode.full);
    controller.presentWaiting(sessionId: id, loadingOnly: true);
    expect(view()['admissionLoading'], isTrue);
    controller.updateQueue(sessionId: id, peopleAhead: 1);
    expect(view()['admissionPending'], isTrue);
    controller.presentWaiting(sessionId: id);
    expect(view()['admissionPending'], isNot(true));
    controller.presentWaiting(sessionId: id, loadingOnly: true);
    expect(view()['admissionLoading'], isNot(true));
    controller.minimize();
    expect(view()['mode'], 'mini');
    await controller.hangup();
    final next = await controller.beginWaiting();
    expect(view()['admissionPending'], isNot(true));
    expect(() => controller.presentWaiting(sessionId: id),
        throwsA(isA<CallException>()));
    expect(view()['sessionId'], next);
  });

  test('a deferred session remains interruptible and ends without a full frame',
      () async {
    controller = VideoServiceController(
        transport: transport, lifecycleSource: CallLifecycleSource.nativeHost);
    final id = await controller.beginWaiting(deferNativeWindow: true);
    controller.presentWaiting(sessionId: id, loadingOnly: true);
    final ended = controller.ended.first;
    transport.emit('hostBackground', id);
    expect((await ended).reason, CallEndReason.background);
    final frames = transport.calls
        .where((c) => c.$1 == 'updatePresentation' && c.$2['sessionId'] == id)
        .map((c) => c.$2);
    expect(frames.every((s) => s['admissionPending'] == true), isTrue);
    expect(frames.last['phase'], 'ending');
    expect(frames.last['admissionLoading'], isFalse);
  });

  Map<String, Object?> lastPresentation() =>
      transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;

  Future<String> waiting({bool keepAudio = true}) async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        keepAudioInBackground: keepAudio);
    return controller.beginWaiting();
  }

  for (final answerFirst in [true, false]) {
    test(
        'background audio needs both business answer and RTC join '
        '(answer first: $answerFirst)', () async {
      final id = await waiting();
      void answer() => controller.updateBusinessState(
          sessionId: id, state: CallBusinessState.accepted);
      expect(lastPresentation()['backgroundAudio'], isNot(true));
      if (answerFirst) answer();
      await controller.admit(sessionId: id, credentials: settings);
      expect(lastPresentation()['backgroundAudio'], isNot(true));
      transport.emit('joined', id);
      if (!answerFirst) {
        expect(lastPresentation()['backgroundAudio'], isNot(true));
        answer();
      }
      // A camera-off seat need never send a remote frame.
      expect(lastPresentation()['backgroundAudio'], isTrue);
      await controller.setMuted(true);
      await controller.setCameraEnabled(false);
      controller.minimize();
      final accepted = controller.state.acceptedAt;
      transport.emit('hostAudioBackground', id);
      transport.emit('hostAudioBackground', id);
      transport.emit('connection', id, {'state': 'reconnecting'});
      expect(lastPresentation()['backgroundAudio'], isTrue);
      expect(controller.state.media.backgroundAudioActive, isTrue);
      expect(controller.state.media.controlsReady, isFalse);
      await expectLater(
          controller.setCameraEnabled(true), throwsA(isA<CallException>()));
      transport.emit('connection', id, {'state': 'connected'});
      transport.emit('hostAudioForeground', 'stale');
      expect(controller.state.media.backgroundAudioActive, isTrue);
      transport.emit('hostAudioForeground', id);
      expect(controller.state.media.backgroundAudioActive, isFalse);
      expect(controller.state.media.controlsReady, isTrue);
      expect(controller.state.windowMode, CallWindowMode.mini);
      expect(controller.state.media.muted, isTrue);
      expect(controller.state.media.cameraEnabled, isFalse);
      expect(controller.state.acceptedAt, accepted);
      expect(transport.calls.where((c) => c.$1 == 'leave'), isEmpty);
      expect(transport.calls.where((c) => c.$1 == 'setCameraEnabled'),
          hasLength(1));
      transport.emit('hostAudioBackground', id);
      final ended = controller.ended.first;
      transport.emit('systemCallState', id, {'state': 'active'});
      expect((await ended).reason, CallEndReason.systemCall);
      expect(lastPresentation()['backgroundAudio'], isNot(true));
      final next = await controller.beginWaiting();
      transport.emit('hostAudioBackground', id);
      expect(controller.state.media.backgroundAudioActive, isFalse);
      expect(controller.state.sessionId, next);
      expect(lastPresentation()['backgroundAudio'], isNot(true));
    });
  }

  test('native background rejection still ends an opted-in call', () async {
    final id = await waiting();
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    await controller.admit(sessionId: id, credentials: settings);
    transport.emit('joined', id);
    transport.emit('hostAudioBackground', id);
    final ended = controller.ended.first;
    transport.emit('hostBackground', id);
    expect((await ended).reason, CallEndReason.background);
    expect(transport.calls.where((c) => c.$1 == 'leave'), hasLength(1));
  });

  test('mixed hosts must opt in to keeping audio', () async {
    final id = await waiting(keepAudio: false);
    await controller.admit(sessionId: id, credentials: settings);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    transport.emit('joined', id);
    expect(lastPresentation()['backgroundAudio'], isNot(true));
    transport.emit('hostAudioBackground', id);
    expect(controller.state.media.backgroundAudioActive, isFalse);
    final ended = controller.ended.first;
    transport.emit('hostBackground', id);
    expect((await ended).reason, CallEndReason.background);
  });

  // Stock Flutter does not include the HarmonyOS target.
  for (final platform in TargetPlatform.values.where((p) => p.name == 'ohos')) {
    testWidgets('HarmonyOS coalesces short controls and protects slow ones',
        (tester) async {
      controller = VideoServiceController(
          transport: transport,
          lifecycleSource: CallLifecycleSource.nativeHost,
          credentialsProvider: (_) async => settings);
      final id = (await controller.startCall()).sessionId;
      Map<String, Object?> view() =>
          transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
      void tap() =>
          transport.emit('presentationAction', id, {'action': 'toggleMuted'});
      transport.calls.clear();
      tap();
      tap();
      await tester.pump();
      expect(
          transport.calls.map((c) => c.$1), ['setMuted', 'updatePresentation']);
      expect(view()['muted'], true);
      expect(view()['canControl'], true);

      final command = Completer<Object?>();
      transport.handler =
          (m, _) => m == 'setMuted' ? command.future : Future.value();
      tap();
      transport.emit('audioRoute', id, {'route': 'earpiece'});
      await tester.pump(const Duration(milliseconds: 100));
      expect(view()['audioRoute'], 'earpiece');
      expect(view()['canControl'], true);
      await tester.pump(const Duration(milliseconds: 30));
      expect(view()['canControl'], false);
      tap();
      expect(transport.calls.where((c) => c.$1 == 'setMuted'), hasLength(2));
      command.completeError(PlatformException(code: 'sdk_-7'));
      await tester.pump();
      expect(view()['muted'], true);
      expect(view()['canControl'], true);
      expect(view()['errorCode'], isNotNull);
      expect(view()['controlErrorLabel'], '麦克风设置失败');
      await controller.hangup();
    }, variant: TargetPlatformVariant.only(platform));
  }

  test(
      'speaker feedback is immediate and accepts another tap before acknowledgement',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    final first = Completer<void>();
    transport.handler = (method, args) async {
      if (method == 'setSpeaker' && args['enabled'] == false) {
        await first.future;
      }
      return null;
    };
    transport.emit('audioRoute', id, {'route': 'speaker'});
    void tap() =>
        transport.emit('presentationAction', id, {'action': 'toggleSpeaker'});
    tap();
    expect(lastPresentation()['speaker'], false);
    expect(lastPresentation()['audioRoute'], 'speaker');
    expect(lastPresentation()['canControl'], true);
    expect(lastPresentation().containsKey('speakerPending'), isFalse);
    expect(lastPresentation().containsKey('speakerTarget'), isFalse);
    tap();
    expect(lastPresentation()['speaker'], true);
    expect(
        transport.calls
            .where((c) => c.$1 == 'setSpeaker')
            .map((c) => c.$2['enabled']),
        [false, true]);
    await controller.setMuted(true);
    // Android cancels the old command when the user changes their mind.
    first.completeError(PlatformException(code: 'sdk_-1'));
    await Future<void>.delayed(Duration.zero);
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    expect(lastPresentation()['speaker'], true);
    expect(controller.speakerActive, isFalse);
    expect(lastPresentation()['muted'], true);
    expect(lastPresentation()['errorCode'], isNull);
    transport.emit('audioRoute', id, {'route': 'speaker'});
    expect(controller.speakerActive, isTrue);
    expect(lastPresentation()['speaker'], true);
  });

  testWidgets(
      'new speaker selection supersedes old route timeout and late results',
      (tester) async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    await controller.toggleSpeaker();
    await tester.pump(const Duration(milliseconds: 1200));
    final second = Completer<void>();
    transport.handler = (method, args) async {
      if (method == 'setSpeaker' && args['enabled'] == false) {
        await second.future;
      }
      return null;
    };
    final off = controller.toggleSpeaker();
    expect(lastPresentation()['speaker'], false);
    await controller.toggleSpeaker();
    await tester.pump(const Duration(milliseconds: 400));
    second.complete();
    await off;
    expect(lastPresentation()['speaker'], true);
    expect(controller.state.media.speaker, true);
    expect(controller.speakerActive, false);
    await tester.pump(const Duration(seconds: 2));
    expect(lastPresentation()['speaker'], false);
    expect(lastPresentation()['canControl'], true);
    await controller.hangup();
  });

  testWidgets('speaker timeout restores the port and ignores late success',
      (tester) async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'speaker'});
    final delayed = Completer<void>();
    transport.handler = (method, args) async {
      if (method == 'setSpeaker') await delayed.future;
      return null;
    };
    final failed =
        expectLater(controller.toggleSpeaker(), throwsA(isA<CallException>()));
    expect(lastPresentation()['speaker'], false);
    await tester.pump(const Duration(seconds: 2));
    await failed;
    expect(lastPresentation()['speaker'], true);
    delayed.complete();
    await tester.pump();
    expect(lastPresentation()['speaker'], true);
    expect(lastPresentation()['canControl'], true);
    await controller.hangup();
  });

  test('wired takeover cancels a pending speaker change even before its reply',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    final delayed = Completer<void>();
    transport.handler = (method, args) async {
      if (method == 'setSpeaker') await delayed.future;
      return null;
    };
    final first = controller.toggleSpeaker();
    expect(lastPresentation()['speaker'], true);
    transport.emit('audioRoute', id, {'route': 'wired'});
    expect(lastPresentation()['audioRoute'], 'wired');
    expect(lastPresentation()['speaker'], false);
    delayed.completeError(PlatformException(code: 'sdk_-1'));
    await first;
    expect(lastPresentation()['errorCode'], isNull);
    expect(controller.speakerDisplayActive, false);
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    expect(lastPresentation()['speaker'], false);
  });

  test('unknown route cannot confirm a switch away from a built-in output',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    await controller.toggleSpeaker();
    transport.emit('audioRoute', id, {'route': 'other'});
    expect(controller.speakerActive, isFalse);
    expect(lastPresentation()['speaker'], isTrue);
    transport.emit('audioRoute', id, {'route': 'speaker'});
    expect(lastPresentation()['speaker'], isTrue);
    expect(controller.speakerActive, isTrue);
  });

  test('a late command completion cannot change the next call', () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    final command = Completer<void>();
    transport.handler = (method, _) async {
      if (method == 'setSpeaker') await command.future;
      return null;
    };
    transport.emit('audioRoute', id, {'route': 'speaker'});
    final pending = controller.toggleSpeaker();
    expect(lastPresentation()['speaker'], isFalse);
    await controller.hangup();
    final next = (await controller.startCall()).sessionId;
    command.complete();
    await pending;
    expect(lastPresentation()['sessionId'], next);
    expect(lastPresentation()['speaker'], isTrue);
    expect(controller.speakerActive, isTrue);
  });

  test('speaker failure and external takeover restore actual route', () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    transport.handler = (method, _) async {
      if (method == 'setSpeaker') throw PlatformException(code: 'sdk_-7');
      return null;
    };
    await expectLater(
        controller.toggleSpeaker(), throwsA(isA<CallException>()));
    expect(view()['speaker'], false);
    transport.handler = null;
    await controller.toggleSpeaker();
    expect(view()['speaker'], true);
    transport.emit('audioRoute', id, {'route': 'bluetooth'});
    expect(view()['speaker'], false);
    expect(view()['audioRoute'], 'bluetooth');
  });

  testWidgets('late route never locks the speaker or affects the next session',
      (tester) async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    await controller.toggleSpeaker();
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    expect(view()['speaker'], true);
    await tester.pump(const Duration(seconds: 3));
    expect(view()['speaker'], false);
    expect(controller.speakerActive, false);
    await controller.toggleSpeaker();
    await controller.hangup();
    final next = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    expect(view()['sessionId'], next);
    expect(view()['speaker'], true);
    await controller.hangup();
  });

  test('native and Flutter speaker toggles follow the observed output',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    expect(controller.state.media.speaker, true);
    expect(controller.speakerActive, false);
    transport.emit('presentationAction', id, {'action': 'toggleSpeaker'});
    await Future<void>.delayed(Duration.zero);
    expect(transport.calls.lastWhere((c) => c.$1 == 'setSpeaker').$2['enabled'],
        true);
    transport.emit('audioRoute', id, {'route': 'speaker'});
    await controller.toggleSpeaker();
    expect(transport.calls.lastWhere((c) => c.$1 == 'setSpeaker').$2['enabled'],
        false);
    transport.emit('audioRoute', id, {'route': 'bluetooth'});
    expect(controller.speakerActive, false);
    await controller.setSpeaker(true);
    expect(controller.state.media.speaker, false,
        reason: 'a blocked command cannot change the preferred output');
    transport.emit('audioRoute', id, {'route': 'other'});
    expect(controller.speakerActive, false);
    transport.emit('audioRoute', id, {'route': 'speaker'});
    expect(controller.speakerActive, true);
    final snapshot =
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    expect(snapshot['speaker'], true);
    await controller.toggleSpeaker();
    expect(transport.calls.lastWhere((c) => c.$1 == 'setSpeaker').$2['enabled'],
        false);
  });

  test('headset takeover blocks only speaker commands until unplug', () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    final commands = transport.calls.where((c) => c.$1 == 'setSpeaker');
    for (final route in ['bluetooth', 'wired']) {
      transport.emit('audioRoute', id, {'route': route});
      transport.emit('presentationAction', id, {'action': 'toggleSpeaker'});
      await controller.toggleSpeaker();
      await controller.setSpeaker(false);
      await controller.setSpeaker(true);
      expect(commands, isEmpty);
      expect(lastPresentation()['audioRoute'], route);
      expect(lastPresentation()['speaker'], isFalse);
      expect(lastPresentation()['canControl'], isTrue);
      expect(lastPresentation()['errorCode'], isNull);
    }
    await controller.setMuted(true);
    expect(controller.state.media.muted, isTrue);
    transport.emit('audioRoute', id, {'route': 'speaker'});
    expect(controller.speakerDisplayActive, isTrue);
    await controller.toggleSpeaker();
    expect(commands.single.$2['enabled'], isFalse);
    transport.emit('audioRoute', id, {'route': 'earpiece'});
    expect(controller.speakerDisplayActive, isFalse);
    expect(controller.state.media.muted, isTrue);
  });

  test('native token retry handles stale taps, repeated taps and success',
      () async {
    final renewed = Completer<String>();
    var attempts = 0;
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings,
        tokenProvider: (_, __) async {
          if (++attempts == 1) throw StateError('offline');
          return renewed.future;
        });
    final id = (await controller.startCall()).sessionId;
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    transport.emit('tokenRequired', id);
    await Future<void>.delayed(Duration.zero);
    expect(view()['needsToken'], true);
    expect(view()['canRefreshToken'], true);
    transport.emit('presentationAction', 'stale', {'action': 'refreshToken'});
    expect(attempts, 1);
    transport.emit('presentationAction', id, {'action': 'refreshToken'});
    expect(view()['canRefreshToken'], false);
    transport.emit('presentationAction', id, {'action': 'refreshToken'});
    expect(attempts, 2);
    renewed.complete('renewed');
    await Future<void>.delayed(Duration.zero);
    expect(view()['needsToken'], false);
    expect(view()['canRefreshToken'], false);
    expect(view()['errorCode'], isNull);
  });

  test('capture failures and recovery update each native control independently',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    await controller.acceptCall(sessionId: id);
    controller.swapVideo();
    final role = controller.primaryVideo.name;
    void track(String name, int state) => transport.emit(
        'mediaTrackState', id, {'track': name, 'state': state, 'reason': 2});
    void check(bool microphone, bool camera) {
      final view =
          transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
      expect(view['microphoneCaptureFailed'], microphone);
      expect(view['cameraCaptureFailed'], camera);
      expect(view['cameraEnabled'], isTrue);
      expect(view['muted'], isFalse);
      expect(view['primaryVideo'], role);
      expect(view['canControl'], isTrue);
    }

    track('localVideo', 3);
    check(false, true);
    track('localAudio', 3);
    check(true, true);
    track('localVideo', 2);
    check(true, false);
    track('localAudio', 1);
    check(false, false);
    track('localVideo', 3);
    track('localAudio', 3);
    await controller.setMuted(true);
    await controller.setCameraEnabled(false);
    final closed =
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    expect(closed['microphoneCaptureFailed'], isFalse);
    expect(closed['cameraCaptureFailed'], isFalse);
    expect(closed['muted'], isTrue);
    expect(closed['cameraEnabled'], isFalse);
  });

  for (final disconnect in ['reconnecting', 'disconnected']) {
    test('peer events during $disconnect cannot dismiss the reconnect notice',
        () async {
      controller = VideoServiceController(
          transport: transport,
          lifecycleSource: CallLifecycleSource.nativeHost,
          credentialsProvider: (_) async => settings);
      final id = (await controller.startCall()).sessionId;
      await controller.acceptCall(sessionId: id);
      void phase(CallPhase expected) {
        expect(controller.state.phase, expected);
        final view =
            transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
        expect(view['phase'], expected.name);
      }

      void connection(String state) =>
          transport.emit('connection', id, {'state': state});
      void peer(String event) => transport.emit(event, id, {'uid': 83});
      peer('remoteVideo');
      connection(disconnect);
      peer('remoteLeft');
      phase(CallPhase.reconnecting);
      expect(controller.state.media.remoteUid, isNull);
      connection('connected');
      phase(CallPhase.waiting);
      peer('remoteJoined');
      peer('remoteLeft');
      connection(disconnect);
      phase(CallPhase.reconnecting);
      peer('remoteJoined');
      phase(CallPhase.reconnecting);
      peer('remoteVideo');
      phase(CallPhase.reconnecting);
      connection('connected');
      phase(CallPhase.connected);
      connection(disconnect);
      transport.emit('mediaTrackState', id, {
        'uid': 83,
        'track': 'remoteVideo',
        'state': 0,
        'reason': 5,
      });
      phase(CallPhase.reconnecting);
      connection('connected');
      phase(CallPhase.connecting);
      expect(controller.state.media.remoteUid, 83);
      expect(controller.state.media.remoteVideo, isFalse);
    });
  }

  test('native presentation follows queue, answer and window rotation',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        mediaOnlyPreview: false,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    transport.emit('remoteJoined', id, {'uid': 8});
    expect(view()['showsCallSurface'], false);
    expect(view()['awaitingAnswer'], true);
    expect(view()['answeredMiniCard'], false);
    expect(view()['previewMiniCard'], false);
    transport.emit('connection', id, {'state': 'reconnecting'});
    expect(view()['awaitingAnswer'], false);
    transport.emit('connection', id, {'state': 'connected'});
    expect(view()['awaitingAnswer'], true);
    transport.emit('videoBindingError', id, {'role': 'remote'});
    expect(view()['awaitingAnswer'], false);
    transport.emit('videoBound', id, {'role': 'remote'});
    expect(view()['awaitingAnswer'], true);
    expect(view()['connectedDurationMs'], isNull);
    expect(() => controller.updateQueue(sessionId: 'stale', peopleAhead: 9),
        throwsA(isA<CallException>()));
    controller.updateQueue(
        sessionId: id,
        peopleAhead: 1,
        estimatedWait: const Duration(minutes: 5));
    expect(view()['queueLabel'], contains('前面还有1人'));
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    expect(view()['showsCallSurface'], true);
    expect(view()['awaitingAnswer'], false);
    expect(view()['answeredMiniCard'], true);
    transport.emit('connection', id, {'state': 'reconnecting'});
    expect(view()['answeredMiniCard'], true);
    expect(view()['miniRemoteVideo'], false);
    expect(view()['miniElapsedMs'], isA<int>());
    transport.emit('connection', id, {'state': 'connected'});
    expect(view()['answeredMiniCard'], true);
    expect(view()['queueLabel'], isNull);
    expect(view()['connectedDurationMs'], isA<int>());
    transport.emit('presentationAction', id, {'action': 'toggleOrientation'});
    expect(controller.callViewRotated, true);
    controller.minimize();
    expect(view()['rotated'], false);
    transport.emit('presentationAction', id, {'action': 'toggleOrientation'});
    expect(view()['rotated'], false);
    controller.restore();
    expect(view()['rotated'], true);
    controller.minimize();
    transport.emit('presentationAction', id, {'action': 'restore'});
    expect(view()['rotated'], true);
    transport.emit('presentationAction', id, {'action': 'setQualityHd'});
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.media.quality, VideoQuality.hd);
    expect(view()['canToggleOrientation'], true);
    await controller.hangup();
    expect(view()['connectedDurationMs'], isNull);
    await controller.startCall();
    expect(view()['rotated'], false);
  });

  test(
      'an RTC-only client can still view media without starting a business clock',
      () async {
    controller = VideoServiceController(
        transport: transport,
        mediaOnlyPreview: true,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('remoteJoined', id, {'uid': 9});
    expect(controller.showsCallSurface, true);
    expect(controller.connectedDuration, isNull);
    expect(controller.miniElapsedDuration, isNotNull);
    expect(controller.awaitingAnswer, false);
    expect(controller.previewMiniCard, true);
    expect(controller.answeredMiniCard, false);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    final accepted =
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    expect(accepted['connectedDurationMs'], isA<int>());
    expect(accepted['answeredMiniCard'], true);
    expect(accepted['previewMiniCard'], false);
    transport.emit('remoteLeft', id, {'uid': 9});
    expect(controller.showsCallSurface, true);
    await controller.hangup();
    await controller.startCall();
    expect(controller.showsCallSurface, false);
  });

  test('native swap changes only the layout of the current full call',
      () async {
    controller = VideoServiceController(
        transport: transport,
        allowProbe: true,
        lifecycleSource: CallLifecycleSource.nativeHost,
        mediaOnlyPreview: false,
        credentialsProvider: (_) async => settings);
    Map<String, Object?> view() =>
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    void swap(String id) =>
        transport.emit('presentationAction', id, {'action': 'swapVideo'});
    final id = (await controller.startCall()).sessionId;
    expect(view()['canSwapVideo'], false);
    swap(id);
    expect(controller.primaryVideo, VideoRole.remote);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    expect(view()['canSwapVideo'], true);
    swap('stale');
    expect(controller.primaryVideo, VideoRole.remote);
    final before = transport.calls.length;
    swap(id);
    expect(view()['primaryVideo'], 'local');
    expect(
        transport.calls.skip(before).map((e) => e.$1), ['updatePresentation']);
    controller.minimize();
    expect(view()['canSwapVideo'], false);
    swap(id);
    controller.restore();
    expect(view()['primaryVideo'], 'local');
    swap(id);
    expect(view()['primaryVideo'], 'remote');
    swap(id);
    await controller.hangup();
    await controller.startProbe();
    expect(view()['primaryVideo'], 'remote');
    expect(view()['canSwapVideo'], false);
  });

  for (final businessAnswered in [false, true]) {
    test(
        'timed mini stays visible until leave completes (business answer: $businessAnswered)',
        () async {
      controller = VideoServiceController(
          transport: transport,
          mediaOnlyPreview: !businessAnswered,
          lifecycleSource: CallLifecycleSource.nativeHost,
          credentialsProvider: (_) async => settings);
      final id = (await controller.startCall()).sessionId;
      transport.emit('remoteJoined', id, {'uid': 9});
      if (businessAnswered) {
        controller.updateBusinessState(
            sessionId: id, state: CallBusinessState.accepted);
      }
      controller.minimize();
      final release = Completer<Object?>();
      transport.handler = (method, _) async {
        if (method == 'leave') return release.future;
        return null;
      };
      final ending = controller.hangup();
      final snapshot =
          transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
      expect(snapshot['phase'], 'ending');
      expect(snapshot['miniElapsedMs'], isA<int>());
      expect(snapshot['answeredMiniCard'], businessAnswered);
      expect(snapshot['previewMiniCard'], !businessAnswered);
      release.complete({'releaseStatus': 'released'});
      await ending;
      expect(controller.miniElapsedDuration, isNull);
    });
  }

  test(
      'controls wait for credentials and for native permission/join completion',
      () async {
    final credentials = Completer<CallCredentials>(),
        join = Completer<Object?>();
    controller = VideoServiceController(
        transport: transport, credentialsProvider: (_) => credentials.future);
    transport.handler = (m, _) => m == 'join' ? join.future : Future.value();
    final start = controller.startCall();
    Future<void> verifyBlocked() async {
      expect(controller.state.media.controlsReady, false);
      await expectLater(
          controller.setMuted(true),
          throwsA(isA<CallException>()
              .having((e) => e.code, 'code', CallErrorCode.notInitialized)));
      expect(transport.calls.where((c) => c.$1 == 'setMuted'), isEmpty);
    }

    await verifyBlocked();
    credentials.complete(settings);
    await Future<void>.delayed(Duration.zero);
    await verifyBlocked();
    join.complete();
    await start;
    await controller.setMuted(true);
    expect(controller.state.media.muted, true);
  });

  test('a late control error cannot replace the required release recovery',
      () async {
    controller = VideoServiceController(
        transport: transport, credentialsProvider: (_) async => settings);
    await controller.startCall();
    final mute = Completer<Object?>();
    transport.handler = (m, _) async {
      if (m == 'setMuted') return mute.future;
      if (m == 'leave') {
        throw PlatformException(
            code: 'cleanup_failed', details: {'recovery': 'restartRequired'});
      }
      return null;
    };
    final control =
        expectLater(controller.setMuted(true), throwsA(isA<CallException>()));
    await expectLater(controller.hangup(), throwsA(isA<CallException>()));
    mute.completeError(PlatformException(code: 'sdk_-7'));
    await control;
    expect(controller.state.error!.operation, CallOperation.leave);
    expect(controller.state.error!.recovery, CallRecovery.restartRequired);
  });

  test(
      'native pages control the original pending session; only app background ends it',
      () async {
    final credentials = Completer<CallCredentials>();
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) => credentials.future);
    final start = controller.startCall();
    final id = controller.state.sessionId!;
    expect(transport.calls.first.$2['sessionId'], id);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    transport.emit('presentationAction', 'old', {'action': 'hangup'});
    transport.emit('presentationAction', id, {'action': 'minimize'});
    expect(controller.state.windowMode, CallWindowMode.mini);
    transport.emit('presentationAction', id, {'action': 'restore'});
    expect(controller.state.windowMode, CallWindowMode.full);
    transport.emit('hostBackground', id);
    credentials.complete(settings);
    expect((await start).status, CallStartStatus.cancelled);
    expect(controller.state.lastSummary!.reason, CallEndReason.background);
    expect(transport.calls.where((c) => c.$1 == 'join'), isEmpty);
    expect(transport.calls.last.$2['sessionId'], isNull);
  });

  test(
      'trusted peer selection, weak network, observed audio route and canvas recovery',
      () async {
    controller = VideoServiceController(
        transport: transport,
        mediaOptions: const CallMediaOptions(
            cameraFacing: CameraFacing.rear, videoQuality: VideoQuality.sd),
        credentialsProvider: (_) async => CallCredentials(
            appId: settings.appId,
            channel: settings.channel,
            uid: settings.uid,
            expectedPeerUid: 91,
            token: settings.token));
    final diagnostics = <CallDiagnostic>[];
    final sub = controller.diagnostics.listen(diagnostics.add);
    final id = (await controller.startCall()).sessionId;
    expect(transport.calls.first.$2, containsPair('expectedPeerUid', 91));
    expect(transport.calls.first.$2, containsPair('cameraFacing', 'rear'));
    transport.emit('remoteVideo', id, {'uid': 12});
    expect(controller.state.media.remoteUid, isNull);
    transport.emit('remoteJoined', id, {'uid': 91});
    transport.emit(
        'networkQuality', id, {'uid': 12, 'txQuality': 5, 'rxQuality': 5});
    expect(controller.state.media.remoteWeak, false);
    transport
        .emit('networkQuality', id, {'uid': 0, 'txQuality': 4, 'rxQuality': 1});
    transport.emit(
        'networkQuality', id, {'uid': 91, 'txQuality': 1, 'rxQuality': 3});
    expect(controller.state.media.localWeak, true);
    expect(controller.state.media.remoteWeak, true);
    transport
        .emit('networkQuality', id, {'uid': 0, 'txQuality': 1, 'rxQuality': 1});
    expect(controller.state.media.localWeak, false);
    transport.emit('audioRoute', id, {'route': 'bluetooth'});
    expect(controller.state.media.audioRoute, AudioRoute.bluetooth);
    transport.emit('videoBindingError', id, {
      'role': 'remote',
      'details': {'sdkCode': -7}
    });
    transport.emit('videoBound', id, {'role': 'local'});
    expect(controller.state.media.bindingFailures, {VideoRole.remote});
    await controller.retryVideoBinding();
    transport.emit('videoBound', id, {'role': 'remote'});
    expect(controller.state.media.bindingFailures, isEmpty);
    await controller.setVideoQuality(VideoQuality.hd);
    expect(controller.state.media.quality, VideoQuality.hd);
    transport.emit('remoteLeft', id, {'uid': 91});
    transport.emit(
        'networkQuality', id, {'uid': 91, 'txQuality': 5, 'rxQuality': 5});
    expect(controller.state.media.remoteWeak, false);
    await controller.hangup();
    await Future<void>.delayed(Duration.zero);
    expect(
        diagnostics.map((d) => d.stage),
        containsAllInOrder([
          CallStage.requested,
          CallStage.joinAccepted,
          CallStage.videoBindingFailed,
          CallStage.released
        ]));
    await sub.cancel();
  });

  test('remote audio observations belong only to the current peer', () async {
    controller = VideoServiceController(
        transport: transport, credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    void audio(int? uid) => transport.emit('mediaTrackState', id,
        {'track': 'remoteAudio', 'uid': uid, 'state': 2, 'reason': 6});
    TrackObservation? observation() =>
        controller.state.media.trackStates[MediaTrack.remoteAudio];

    audio(81);
    expect(observation(), isNull);
    transport.emit('remoteJoined', id, {'uid': 81});
    audio(null);
    audio(82);
    expect(observation(), isNull);
    audio(81);
    expect(observation()?.activity, TrackActivity.active);
    expect(controller.state.phase, CallPhase.connecting);
    expect(controller.state.media.remoteVideo, isFalse);
    transport.emit('remoteLeft', id, {'uid': 81});
    expect(observation(), isNull);
    transport.emit('remoteJoined', id, {'uid': 82});
    audio(81);
    expect(observation(), isNull);
    audio(82);
    expect(observation()?.activity, TrackActivity.active);
  });

  test('remote audio reports state and reason without changing the call UI',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    await controller.acceptCall(sessionId: id);
    transport.emit('joined', id);
    transport.emit('remoteVideo', id, {'uid': 81});
    transport.emit('audioRoute', id, {'route': 'speaker'});
    final view = lastPresentation();
    expect(view['canControl'], isTrue);
    expect(view['speaker'], isTrue);
    for (final (state, activity) in [
      (1, TrackActivity.starting),
      (2, TrackActivity.active),
      (3, TrackActivity.frozen),
      (4, TrackActivity.failed),
      (0, TrackActivity.stopped),
      (2, TrackActivity.active),
    ]) {
      transport.emit('mediaTrackState', id, {
        'track': 'remoteAudio',
        'uid': 81,
        'state': state,
        'reason': 7,
      });
      final call = controller.state;
      final audio = call.media.trackStates[MediaTrack.remoteAudio];
      expect(audio?.activity, activity);
      expect(audio?.reason, 7);
      expect(call.phase, CallPhase.connected);
      expect(call.media.remoteVideo, isTrue);
      expect(lastPresentation(), same(view));
    }
  });

  test('paused video rejects stale frame and render statistics until restart',
      () async {
    controller = VideoServiceController(
        transport: transport, credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    void track(int state, int uid) => transport.emit('mediaTrackState', id,
        {'uid': uid, 'track': 'remoteVideo', 'state': state, 'reason': 5});
    void stats() => transport.emit(
        'remoteVideoStats', id, {'uid': 81, 'rendererOutputFrameRate': 15});
    transport.emit('remoteJoined', id, {'uid': 81});
    transport.emit('remoteVideo', id, {'uid': 81});
    track(0, 82);
    expect(controller.state.media.remoteVideo, true);
    track(0, 81);
    stats();
    transport.emit('remoteVideo', id, {'uid': 81});
    expect(controller.state.media.remoteVideo, false);
    track(2, 81);
    expect(controller.state.media.remoteVideo, false);
    stats();
    expect(controller.state.media.remoteVideo, true);
    transport.emit('remoteLeft', id, {'uid': 81});
    expect(controller.state.media.trackStates[MediaTrack.remoteVideo], isNull);
  });

  test('a disabled camera ignores delayed and direct flip requests', () async {
    controller = VideoServiceController(
        transport: transport,
        credentialsProvider: (_) async => settings,
        lifecycleSource: CallLifecycleSource.nativeHost);
    final id = (await controller.startCall()).sessionId;
    void flip() =>
        transport.emit('presentationAction', id, {'action': 'switchCamera'});
    final flips = transport.calls.where((call) => call.$1 == 'switchCamera');
    await controller.setCameraEnabled(false);
    flip();
    await Future<void>.delayed(Duration.zero);
    await controller.switchCamera();
    expect(flips, isEmpty);
    expect(controller.state.media.cameraEnabled, false);
    await controller.setCameraEnabled(true);
    flip();
    await Future<void>.delayed(Duration.zero);
    expect(flips, hasLength(1));
  });

  test('native media commands target only the active, ready session', () async {
    controller = VideoServiceController(
        transport: transport,
        credentialsProvider: (_) async => settings,
        lifecycleSource: CallLifecycleSource.nativeHost);
    final old = (await controller.startCall()).sessionId;
    await controller.hangup();
    final id = (await controller.startCall()).sessionId;
    transport.emit('presentationAction', old, {'action': 'toggleMuted'});
    expect(transport.calls.where((c) => c.$1 == 'setMuted'), isEmpty);
    for (final entry in {
      'toggleMuted': 'setMuted',
      'switchCamera': 'switchCamera',
      'toggleCamera': 'setCameraEnabled',
      'toggleSpeaker': 'setSpeaker',
      'toggleQuality': 'setVideoQuality',
      'rebindVideo': 'rebindVideo',
    }.entries) {
      transport.emit('presentationAction', id, {'action': entry.key});
      await Future<void>.delayed(Duration.zero);
      expect(transport.calls.where((c) => c.$1 == entry.value).single.$2,
          containsPair('sessionId', id));
    }
    final snapshot =
        transport.calls.lastWhere((c) => c.$1 == 'updatePresentation').$2;
    expect(snapshot, containsPair('cameraEnabled', false));
    expect(snapshot, containsPair('muted', true));
    expect(snapshot.containsKey('token'), false);
    expect(snapshot.containsKey('channel'), false);
  });

  test('failed explicit canvas retry propagates without ending the live call',
      () async {
    controller = VideoServiceController(
        transport: transport, credentialsProvider: (_) async => settings);
    final id = (await controller.startCall()).sessionId;
    transport.emit('videoBindingError', id, {'role': 'remote'});
    transport.handler = (method, _) async {
      if (method == 'rebindVideo') {
        throw PlatformException(code: 'sdkError', details: {'sdkCode': -17});
      }
      return null;
    };
    await expectLater(
        controller.retryVideoBinding(),
        throwsA(isA<CallException>()
            .having((e) => e.operation, 'operation', CallOperation.rebindVideo)
            .having((e) => e.vendorCode, 'vendorCode', -17)));
    expect(controller.state.sessionId, id);
    expect(controller.state.media.controlsReady, true);
    transport.emit('videoBound', id, {'role': 'remote'});
    expect(controller.state.media.bindingFailures, isEmpty);
    expect(controller.state.error, isNull);
  });

  test(
      'native background cancellation wins when join reply precedes host event',
      () async {
    controller = VideoServiceController(
        transport: transport,
        lifecycleSource: CallLifecycleSource.nativeHost,
        credentialsProvider: (_) async => settings);
    transport.handler = (method, _) async {
      if (method == 'join') throw PlatformException(code: 'host_background');
      return null;
    };
    final result = await controller.startCall();
    expect(result.status, CallStartStatus.cancelled);
    expect(controller.state.lastSummary!.context.sessionId, result.sessionId);
    expect(controller.state.lastSummary!.reason, CallEndReason.background);
    expect(controller.state.lastSummary!.error, isNull);
    transport.handler = null;
    final next = await controller.startCall();
    transport.emit('hostBackground', result.sessionId);
    expect(controller.state.sessionId, next.sessionId);
  });
}
