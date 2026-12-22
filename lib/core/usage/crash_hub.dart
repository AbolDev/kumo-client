import 'dart:async' show TimeoutException;
import 'dart:io';

import 'package:flutter/services.dart' show MissingPluginException, PlatformException;
import 'package:flutter/widgets.dart';

import '../core_failure.dart' show isUserSideCoreFailure;
import 'crash_report.dart';

/// True for an error of the network itself: a connection that was reset, timed out, could not be made or
/// failed its handshake. That is the weather, not a fault of the app (the VPN going up or down resets every
/// open socket), so it is not a crash report however it got to the handlers.
bool isNetworkError(Object error) =>
    error is SocketException ||
    error is TlsException ||
    error is HttpException ||
    error is WebSocketException ||
    error is TimeoutException;

/// True for the image picker saying it is open already ("already_active"): a second pick that started before the first came
/// back. Nothing to fix in the app and nothing the user needs to be told, so it is not a crash report.
bool isPickerBusy(Object error) => error is PlatformException && error.code == 'already_active';

/// True for the file picker saying that the chosen file has no path it can read ("unknown_path": a file of a cloud app that is not
/// on the phone, or one that is gone). The user is told where the file was asked for; it is not a crash report.
bool isPickedFileUnreadable(Object error) => error is PlatformException && error.code == 'unknown_path';

/// True when Android says its own system is going down (DeadSystemException, thrown by a call to a system service such as the
/// clipboard while the phone restarts or the system process dies). The app can do nothing about it, so it is not a crash report.
bool isSystemDying(Object error) => error is PlatformException && '${error.message}${error.details}'.contains('DeadSystemException');

/// True when the text of a failure (a core that did not start, what the system said) names the network
/// and not the app: a server name that has no address (a bad or offline host), no route, an unreachable
/// network. Such a start failure is the user's server or network, so it is not a crash report either.
bool isNetworkFailureText(String text) {
  final t = text.toLowerCase();
  const marks = [
    'unable to resolve host',
    'no address associated with hostname',
    'no such host',
    'network is unreachable',
    'no route to host',
    'name or service not known',
    'nodename nor servname',
    'temporary failure in name resolution',
  ];
  return marks.any(t.contains);
}

/// True when an error that arrived only as text (one from another isolate, or a message a handler printed) is
/// one of the network's: it names a socket, timeout, handshake or HTTP error, or what [isNetworkFailureText]
/// reads. The object is not there to ask [isNetworkError], so the beginning of its text is.
bool isNetworkErrorText(String text) {
  final t = text.trimLeft();
  const names = [
    'SocketException',
    'TimeoutException',
    'HandshakeException',
    'TlsException',
    'HttpException',
    'WebSocketException',
  ];
  return names.any(t.startsWith) || isNetworkFailureText(text);
}

/// True when a connection ended in a way the user is told about in plain words and can act on, which is no
/// fault of the app: the OpenVPN server refused the user name and password, the secure handshake never finished
/// (a network that blocks OpenVPN), or it did not connect in time, or the system's VPN permission was refused.
/// (`ovpn:kind` or `ovpn:kind|detail`, as the phone's service says it.)
bool isExpectedCoreFailure(String reason) {
  final r = reason.trim();
  const kinds = ['ovpn:auth', 'ovpn:handshake', 'ovpn:timeout', 'ovpn:permission'];
  return kinds.any((k) => r == k || r.startsWith('$k|')) || r.contains(coreNotRunnableMark) || isUserSideCoreFailure(r);
}

/// The words with which the desktop app says that the system refused to run the VPN core for this user
/// (Linux: not in the group "kumo" that the package gives the core to). Told to the user, not a crash.
const coreNotRunnableMark = 'The VPN core cannot be run by this user';

/// The name of what was thrown. A release build renames the classes ("yq"), so the ones worth telling
/// apart are named here by what they are; the rest keep the name the build gave them.
String errorKind(Object error) {
  if (error is SocketException) return 'SocketException';
  if (error is HandshakeException) return 'HandshakeException';
  if (error is TlsException) return 'TlsException';
  if (error is HttpException) return 'HttpException';
  if (error is WebSocketException) return 'WebSocketException';
  if (error is TimeoutException) return 'TimeoutException';
  if (error is FileSystemException) return 'FileSystemException';
  if (error is ProcessException) return 'ProcessException';
  if (error is PlatformException) return 'PlatformException';
  if (error is MissingPluginException) return 'MissingPluginException';
  if (error is FormatException) return 'FormatException';
  if (error is FlutterError) return 'FlutterError';
  if (error is StackOverflowError) return 'StackOverflowError';
  if (error is OutOfMemoryError) return 'OutOfMemoryError';
  if (error is ConcurrentModificationError) return 'ConcurrentModificationError';
  if (error is NoSuchMethodError) return 'NoSuchMethodError';
  if (error is TypeError) return 'TypeError';
  if (error is RangeError) return 'RangeError';
  if (error is ArgumentError) return 'ArgumentError';
  if (error is UnsupportedError) return 'UnsupportedError';
  if (error is StateError) return 'StateError';
  if (error is AssertionError) return 'AssertionError';
  return error.runtimeType.toString();
}

/// Where the app's error handlers hand an error: the one [CrashReporter] of the app (set when the app
/// is up). Before that, and with the switch off, an error is simply not reported.
class CrashHub {
  static CrashReporter? sink;

  /// Reports [error] (never throws, never waits).
  static void report(Object error, StackTrace? stack, {String? kind, bool fatal = false, String? message}) {
    final s = sink;
    if (s == null || isNetworkError(error) || isPickerBusy(error) || isPickedFileUnreadable(error) || isSystemDying(error)) return;
    String text;
    try {
      text = message ?? error.toString();
    } catch (_) {
      text = 'unprintable error';
    }
    // An error that came as text (from another isolate) can still be the network's.
    if (isNetworkErrorText(text)) return;
    s.record(kind: kind ?? errorKind(error), message: text, stack: stack, fatal: fatal);
  }
}

/// Keeps the name of the page the user is on: the route names set where a page is opened, and
/// "dialog" for windows and sheets (written as "page#dialog"). Never an id or a query value.
class RouteTracker extends NavigatorObserver {
  final _stack = <String>[];

  String _name(Route<dynamic> route) {
    final n = route.settings.name;
    if (n != null && n.isNotEmpty) return n;
    return route is PageRoute ? 'page' : 'dialog';
  }

  /// The page on top, e.g. "/LogsPage" or "/#dialog"; null before any.
  String? get current {
    if (_stack.isEmpty) return null;
    var i = _stack.length - 1;
    var dialog = false;
    while (i > 0 && _stack[i] == 'dialog') {
      dialog = true;
      i--;
    }
    final page = _stack[i] == 'dialog' ? '/' : _stack[i];
    return dialog ? '$page#dialog' : page;
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => _stack.add(_name(route));

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_stack.isNotEmpty) _stack.removeLast();
  }

  @override
  void didRemove(Route<dynamic> route, Route<dynamic>? previousRoute) {
    if (_stack.isNotEmpty) _stack.removeLast();
  }

  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) {
    if (_stack.isNotEmpty) _stack.removeLast();
    if (newRoute != null) _stack.add(_name(newRoute));
  }
}
