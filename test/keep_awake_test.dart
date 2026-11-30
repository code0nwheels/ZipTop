import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ziptop/core/platform/keep_awake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  late List<MethodCall> calls;

  /// Plays the runner side (windows/runner/flutter_window.cpp,
  /// macos/Runner/AppDelegate.swift), recording what it is asked.
  void runner() => messenger.setMockMethodCallHandler(KeepAwake.channel, (call) async {
        calls.add(call);
        return null;
      });

  setUp(() {
    calls = [];
    KeepAwake.enabled = true;
    KeepAwake.useChannel = true;
    KeepAwake.reset();
    runner();
  });
  tearDown(() => messenger.setMockMethodCallHandler(KeepAwake.channel, null));

  List<Object?> sent() => [for (final c in calls) '${c.method}:${c.arguments}'];

  test('going full screen takes the hold once, leaving releases it', () async {
    await KeepAwake.set(true);
    await KeepAwake.set(true);
    expect(sent(), ['set:true']);

    await KeepAwake.set(false);
    await KeepAwake.set(false);
    expect(sent(), ['set:true', 'set:false']);
  });

  test('a quick in-and-out ends released, in order', () async {
    final a = KeepAwake.set(true);
    final b = KeepAwake.set(false);
    final c = KeepAwake.set(true);
    final d = KeepAwake.set(false);
    await Future.wait([a, b, c, d]);
    // Only the latest wish counts once the queue gets to it: never held.
    expect(sent(), isEmpty);

    await KeepAwake.set(true);
    final e = KeepAwake.set(false);
    final f = KeepAwake.set(true);
    await Future.wait([e, f]);
    // Back in before the release went out: still held, nothing sent twice.
    expect(sent(), ['set:true']);
  });

  test('an older runner without the channel is no trouble', () async {
    messenger.setMockMethodCallHandler(KeepAwake.channel, null);
    await KeepAwake.set(true);
    // Not held, so it asks again once the runner has the channel.
    runner();
    await KeepAwake.set(true);
    expect(sent(), ['set:true']);
  });

  test('does nothing where it is off', () async {
    KeepAwake.enabled = false;
    await KeepAwake.set(true);
    expect(calls, isEmpty);
  });
}
