import 'dart:async' show Completer;
import 'package:customer_rtc/customer_rtc.dart';
import 'package:customer_video_service/customer_video_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'call_manager_test.dart' show FakeTransport, settings;

class PhoneTransport extends FakeTransport implements SystemCallMonitor {
  var phone = SystemCallState.idle;
  final observed = <String>[];
  final stopped = <String>[];
  Future<void> Function()? onStop;
  @override
  Future<SystemCallState> getSystemCallState({String? sessionId}) async {
    if (sessionId != null) observed.add(sessionId);
    return phone;
  }

  @override
  Future<void> endSystemCallObservation(String sessionId) async {
    stopped.add(sessionId);
    await onStop?.call();
  }

  void change(String id, SystemCallState state) {
    phone = state;
    emit('systemCallState', id, {'state': state.name});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late PhoneTransport native;
  late VideoServiceController controller;
  Completer<CallCredentials>? pendingCredentials;
  var credentialsRequested = 0;
  setUp(() {
    native = PhoneTransport();
    credentialsRequested = 0;
    pendingCredentials = null;
    controller = VideoServiceController(
        transport: native,
        credentialsProvider: (_) async {
          credentialsRequested++;
          if (pendingCredentials != null) return pendingCredentials!.future;
          return settings;
        });
  });
  tearDown(() async {
    await controller.shutdown();
    controller.dispose();
    await native.stream.close();
  });
  final busy = throwsA(isA<CallException>()
      .having((error) => error.code, 'code', CallErrorCode.systemCallBusy));

  Future<String> mixedWaiting({bool enabled = true}) async {
    controller.dispose();
    controller = VideoServiceController(
        lifecycleSource: CallLifecycleSource.nativeHost,
        keepAudioInBackground: enabled,
        transport: native);
    return controller.beginWaiting(deferNativeWindow: true);
  }

  Map<String, Object?> presentation() =>
      native.calls.lastWhere((e) => e.$1 == 'updatePresentation').$2;

  test('waiting grant is explicit, visible, session-scoped and pre-join',
      () async {
    final id = await mixedWaiting();
    bool prepare() => controller.prepareWaitingAudio(sessionId: id);
    expect(prepare(), isFalse);
    controller.presentWaiting(sessionId: id, loadingOnly: true);
    expect(prepare(), isFalse);
    controller.presentWaiting(sessionId: id);
    native.emit('hostAudioBackground', id);
    expect(controller.state.media.backgroundAudioActive, isFalse);
    native.change(id, SystemCallState.ringing);
    expect(prepare(), isFalse);
    native.change(id, SystemCallState.idle);
    expect(prepare(), isTrue);
    final sent = native.calls.length;
    expect(prepare(), isTrue);
    expect(native.calls, hasLength(sent));
    expect(presentation()['waitingAudio'], isTrue);
    expect(presentation()['backgroundAudio'], isNull);
    await expectLater(controller.admit(sessionId: id, credentials: settings),
        throwsA(isA<CallException>()));
    native.emit('hostAudioBackground', id);
    expect(controller.state.media.backgroundAudioActive, isTrue);
    expect(controller.state.acceptedAt, isNull);
    expect(native.calls.any((e) => e.$1 == 'join'), isFalse);
    await controller.hangup();
    expect(native.stopped, [id]);
    expect(presentation()['waitingAudio'], isNull);
    final next = await controller.beginWaiting();
    expect(prepare, throwsA(isA<CallException>()));
    native.emit('hostAudioBackground', id);
    expect(controller.state.sessionId, next);
    expect(controller.state.media.backgroundAudioActive, isFalse);
  });

  test('ordinary mixed hosts cannot authorize local pre-capture', () async {
    final id = await mixedWaiting(enabled: false);
    controller.presentWaiting(sessionId: id);
    expect(controller.prepareWaitingAudio(sessionId: id), isFalse);
    expect(presentation()['waitingAudio'], isNull);
  });

  test('joining in background retains grant across out of order SDK results',
      () async {
    final id = await mixedWaiting();
    controller.presentWaiting(sessionId: id);
    expect(controller.prepareWaitingAudio(sessionId: id), isTrue);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.ringing);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    final result = Completer<void>();
    native.handler = (method, args) async {
      if (method == 'join') {
        expect(args['waitingAudio'], isTrue);
        native.emit('hostAudioBackground', id);
        native.emit('joined', id);
        await result.future;
      }
      return null;
    };
    final admission = controller.admit(sessionId: id, credentials: settings);
    await Future<void>.delayed(Duration.zero);
    expect(presentation()['waitingAudio'], isTrue);
    expect(controller.state.media.backgroundAudioActive, isTrue);
    result.complete();
    await admission;
    expect(presentation()['backgroundAudio'], isTrue);
    expect(presentation()['waitingAudio'], isNull);
    expect(controller.state.media.backgroundAudioActive, isTrue);
    native.emit('hostAudioForeground', id);
    expect(controller.state.media.backgroundAudioActive, isFalse);
    await controller.hangup();
    expect(native.calls.where((e) => e.$1 == 'leave'), hasLength(1));
  });

  test('pre-join capture requires explicit release before redial', () async {
    final id = await mixedWaiting();
    controller.presentWaiting(sessionId: id);
    controller.prepareWaitingAudio(sessionId: id);
    native.onStop = () async => throw PlatformException(code: 'stop_failed');
    await expectLater(controller.hangup(), throwsA(isA<CallException>()));
    expect(native.stopped, [id, id]);
    expect(controller.state.phase, CallPhase.ending);
    expect(presentation()['waitingAudio'], isNull);
    native.onStop = null;
    await controller.hangup();
    expect(controller.state.hasWindow, isFalse);
  });

  for (final delay in [1900, 2100, null]) {
    testWidgets('pre-join cleanup is bounded with stop delay $delay ms',
        (tester) async {
      controller.dispose();
      controller = VideoServiceController(
          lifecycleSource: CallLifecycleSource.nativeHost, transport: native);
      final ended = <CallSummary>[];
      controller.ended.listen(ended.add);
      final id = await controller.beginWaiting(deferNativeWindow: true);
      final first = Completer<void>(), retry = Completer<void>();
      native.onStop =
          () => native.stopped.length == 1 ? first.future : retry.future;
      final ending =
          controller.endCall(sessionId: id, reason: CallEndReason.rejected);
      if (delay == null || delay > 2000) {
        await tester.pump(const Duration(seconds: 2));
        expect(native.stopped, [id, id]);
        await tester.pump(Duration(milliseconds: (delay ?? 4000) - 2000));
      } else {
        await tester.pump(Duration(milliseconds: delay));
        expect(native.stopped, [id]);
      }
      if (delay != null) first.complete();
      await tester.pump();
      expect(controller.state.hasWindow, isFalse);
      await ending;
      expect(
          ended.single.releaseStatus,
          delay == null
              ? ReleaseStatus.releasedWithWarnings
              : ReleaseStatus.released);
      expect(native.calls.last.$2['sessionId'], isNull);
      expect(native.calls.map((call) => call.$1), isNot(contains('leave')));
      native.onStop = null;
      final next = await controller.beginWaiting(deferNativeWindow: true);
      if (!first.isCompleted) first.complete();
      retry.complete();
      native.change(id, SystemCallState.active);
      await tester.pump();
      expect(controller.state.sessionId, next);
      expect(ended, hasLength(1));
      await controller.hangup();
    });
  }

  for (final retrySucceeds in [true, false]) {
    test('stop failure retries same session, retry succeeds: $retrySucceeds',
        () async {
      final id = await controller.beginWaiting();
      native.onStop = () async {
        if (!retrySucceeds || native.stopped.length == 1) {
          throw PlatformException(code: 'stop_failed');
        }
      };
      await controller.hangup();
      expect(native.stopped, [id, id]);
      expect(
          controller.state.lastSummary?.releaseStatus,
          retrySucceeds
              ? ReleaseStatus.released
              : ReleaseStatus.releasedWithWarnings);
      expect(controller.state.hasWindow, isFalse);
    });
  }

  testWidgets('a real join keeps ownership when native leave times out',
      (tester) async {
    final id = (await controller.startCall()).sessionId;
    final leave = Completer<void>();
    native.handler = (method, _) async {
      if (method == 'leave') await leave.future;
      return null;
    };
    final failed = expectLater(
        controller.hangup(),
        throwsA(isA<CallException>()
            .having((e) => e.code, 'code', CallErrorCode.cleanupFailed)));
    await tester.pump(const Duration(seconds: 15));
    await failed;
    expect(controller.state.sessionId, id);
    expect(native.stopped, isEmpty);
    await expectLater(
        controller.beginWaiting(),
        throwsA(isA<CallException>()
            .having((e) => e.code, 'code', CallErrorCode.busy)));
    leave.complete();
    await controller.hangup();
    expect(controller.state.hasWindow, isFalse);
  });

  for (final phone in [SystemCallState.active, SystemCallState.ringing]) {
    test('busy at entry: ${phone.name}', () async {
      native.phone = phone;
      await expectLater(controller.startCall(), busy);
      expect(credentialsRequested, 0);
      expect(native.calls, isEmpty);
      expect(native.stopped, native.observed);
      expect(controller.state.lastSummary!.reason, CallEndReason.systemCall);
      expect(controller.state.hasWindow, isFalse);
    });
  }
  test('join detects a call that began after preflight', () async {
    native.handler = (method, args) async {
      if (method == 'join') throw PlatformException(code: 'system_call_busy');
      return null;
    };
    await expectLater(controller.startCall(), busy);
    expect(controller.state.lastSummary!.error!.code,
        CallErrorCode.systemCallBusy);
  });
  test(
      'answer while credentials are pending releases observation and blocks late join',
      () async {
    pendingCredentials = Completer<CallCredentials>();
    final starting = controller.startCall();
    await Future<void>.delayed(Duration.zero);
    expect(credentialsRequested, 1);
    native.change(native.observed.single, SystemCallState.active);
    pendingCredentials!.complete(settings);
    await expectLater(starting, busy);
    expect(native.stopped, native.observed);
    expect(native.calls, isEmpty);
    expect(controller.state.lastSummary!.reason, CallEndReason.systemCall);
  });
  test('fresh check blocks acceptance even before a phone event arrives',
      () async {
    final call = await controller.startCall();
    native.phone = SystemCallState.active;
    await expectLater(controller.acceptCall(sessionId: call.sessionId), busy);
    expect(controller.state.lastSummary!.acceptedAt, isNull);
    expect(controller.state.endReason, CallEndReason.systemCall);
  });
  test(
      'pending acceptance cannot override ringing, duplicate acceptance is safe',
      () async {
    final call = await controller.startCall();
    native.change(call.sessionId, SystemCallState.ringing);
    expect(
        () => controller.updateBusinessState(
            sessionId: call.sessionId, state: CallBusinessState.accepted),
        busy);
    await Future<void>.delayed(Duration.zero);
    expect(controller.state.lastSummary!.acceptedAt, isNull);
  });
  test('missed call retains media preferences and session; answered ends once',
      () async {
    native.phone = SystemCallState.unknown;
    final id = (await controller.startCall()).sessionId;
    await controller.acceptCall(sessionId: id);
    await controller.setMuted(true);
    await controller.setSpeaker(false);
    native.change(id, SystemCallState.ringing);
    controller.updateBusinessState(
        sessionId: id, state: CallBusinessState.accepted);
    expect(controller.state.systemCallRinging, isTrue);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    native.change(id, SystemCallState.idle);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(controller.state.sessionId, id);
    expect(controller.state.media.muted, isTrue);
    expect(controller.state.media.speaker, isFalse);
    expect(controller.state.systemCallRinging, isFalse);
    native.change('old', SystemCallState.active);
    expect(controller.state.sessionId, id);
    native.change(id, SystemCallState.active);
    native.change(id, SystemCallState.active);
    native.change(id, SystemCallState.idle);
    await Future<void>.delayed(Duration.zero);
    expect(native.calls.where((c) => c.$1 == 'join'), hasLength(1));
    expect(native.calls.where((c) => c.$1 == 'leave'), hasLength(1));
    expect(controller.state.lastSummary!.reason, CallEndReason.systemCall);
    expect(controller.state.lastSummary!.error, isNull);
  });
  testWidgets(
      'phone UI may precede ringing; next ordinary background still ends',
      (tester) async {
    final id = (await controller.startCall()).sessionId;
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 50));
    native.change(id, SystemCallState.ringing);
    native.change(id, SystemCallState.idle);
    await tester.pump(const Duration(seconds: 3));
    expect(controller.state.sessionId, id);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 3));
    expect(controller.state.sessionId, id);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    controller.didChangeAppLifecycleState(AppLifecycleState.paused);
    controller.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 3));
    expect(controller.state.endReason, CallEndReason.background);
  });
  testWidgets('busy message appears without opening the call UI',
      (tester) async {
    native.phone = SystemCallState.active;
    await tester.pumpWidget(MaterialApp(
        home:
            VideoServiceHost(controller: controller, child: const SizedBox())));
    await expectLater(controller.startCall(), busy);
    await tester.pump();
    expect(find.text('当前正在通话，请结束后再试'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.text('当前正在通话，请结束后再试'), findsNothing);
  });
}
