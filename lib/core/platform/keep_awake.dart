import 'dart:async';
import 'dart:io';

import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Keeps the screen saver and display sleep away while ZipTop is full screen.
///
/// media_kit already holds a wakelock (wakelock_plus) while an mpv video
/// plays, but that isn't enough: on Windows it is SetThreadExecutionState,
/// which doesn't stop the screen saver; macOS live TV is AVPlayer drawing to
/// a texture, which holds nothing; and media_kit lets go on every pause or
/// channel change. So this is a hold of its own, apart from wakelock_plus,
/// that the shell takes for as long as the window is full screen:
///
/// - Windows: `ziptop/keep_awake` in windows/runner/flutter_window.cpp, a
///   power request plus swallowing SC_SCREENSAVE / SC_MONITORPOWER.
/// - macOS: `ziptop/keep_awake` in macos/Runner/AppDelegate.swift, an
///   IOPMAssertion that prevents idle display sleep (and the screen saver).
/// - Linux: an idle inhibit over D-Bus, through the desktop portal or, where
///   there is none, org.freedesktop.ScreenSaver.
///
/// Calls run one at a time, in order, and asking for the state already held
/// does nothing. Failures are swallowed: a desktop without any of these keeps
/// working full screen, just without the hold.
class KeepAwake {
  static const channel = MethodChannel('ziptop/keep_awake');

  /// Whether this does anything at all; tests turn it on and off.
  @visibleForTesting
  static bool enabled = Platform.isWindows || Platform.isMacOS || Platform.isLinux;

  /// Whether the hold goes through [channel] (Windows, macOS) rather than
  /// D-Bus (Linux). Tests set it so they run the same on every host.
  @visibleForTesting
  static bool useChannel = !Platform.isLinux;

  static const _reason = 'Watching full screen';

  static bool _wanted = false;
  static bool _held = false;
  static Future<void> _queue = Future.value();

  /// Takes the hold ([on]) or lets it go.
  static Future<void> set(bool on) {
    if (!enabled) return Future.value();
    _wanted = on;
    return _queue = _queue.then((_) => _apply());
  }

  /// Forgets the hold, for tests.
  @visibleForTesting
  static void reset() {
    _wanted = false;
    _held = false;
    _queue = Future.value();
  }

  static Future<void> _apply() async {
    final on = _wanted;
    if (on == _held) return;
    try {
      if (useChannel) {
        await channel.invokeMethod<void>('set', on);
      } else {
        await _linux(on);
      }
      _held = on;
    } on MissingPluginException {
      // An older runner without the channel.
    } catch (e) {
      debugPrint('KeepAwake: could not ${on ? 'take' : 'release'} the hold: $e');
    }
  }

  // ---- Linux ----

  static DBusClient? _bus;
  static DBusObjectPath? _portalRequest;
  static int? _saverCookie;

  static Future<void> _linux(bool on) async {
    if (on) {
      final bus = _bus ??= DBusClient.session();
      try {
        // flags 8: inhibit the session going idle (screen saver, blanking).
        final reply = await DBusRemoteObject(
          bus,
          name: 'org.freedesktop.portal.Desktop',
          path: DBusObjectPath('/org/freedesktop/portal/desktop'),
        ).callMethod(
          'org.freedesktop.portal.Inhibit',
          'Inhibit',
          [
            const DBusString(''),
            const DBusUint32(8),
            DBusDict.stringVariant({'reason': const DBusString(_reason)}),
          ],
          replySignature: DBusSignature('o'),
        );
        _portalRequest = reply.returnValues.single.asObjectPath();
        return;
      } catch (_) {
        // No portal, or no backend for Inhibit: try the older interface.
      }
      try {
        final reply = await _screenSaver(bus).callMethod(
          'org.freedesktop.ScreenSaver',
          'Inhibit',
          [const DBusString('ZipTop'), const DBusString(_reason)],
          replySignature: DBusSignature('u'),
        );
        _saverCookie = reply.returnValues.single.asUint32();
      } catch (_) {
        await _closeBus();
        rethrow;
      }
    } else {
      final bus = _bus;
      if (bus == null) return;
      try {
        final request = _portalRequest;
        final cookie = _saverCookie;
        if (request != null) {
          await DBusRemoteObject(bus, name: 'org.freedesktop.portal.Desktop', path: request)
              .callMethod('org.freedesktop.portal.Request', 'Close', [],
                  replySignature: DBusSignature.empty);
        } else if (cookie != null) {
          await _screenSaver(bus).callMethod(
            'org.freedesktop.ScreenSaver',
            'UnInhibit',
            [DBusUint32(cookie)],
            replySignature: DBusSignature.empty,
          );
        }
      } finally {
        // Closing the connection drops anything still held by it, too.
        await _closeBus();
      }
    }
  }

  static DBusRemoteObject _screenSaver(DBusClient bus) => DBusRemoteObject(
        bus,
        name: 'org.freedesktop.ScreenSaver',
        path: DBusObjectPath('/org/freedesktop/ScreenSaver'),
      );

  static Future<void> _closeBus() async {
    final bus = _bus;
    _bus = null;
    _portalRequest = null;
    _saverCookie = null;
    await bus?.close();
  }
}
