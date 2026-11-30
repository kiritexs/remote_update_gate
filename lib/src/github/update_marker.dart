/// The update policy written in a GitHub release's notes.
library;

import 'dart:convert';

import 'package:flutter/foundation.dart';

import '../version.dart';

final _marker = RegExp(r'<!--\s*update:\s*(\{[\s\S]*?\})\s*-->');

/// A release's policy, from a hidden comment in its notes:
/// `<!-- update: {"minimumVersion": "1.2.0", "message": "…"} -->`.
@immutable
class UpdateMarker {
  /// A policy with an optional [minimumVersion] and [message].
  const UpdateMarker({this.minimumVersion, this.message});

  /// Versions below it must update; null forces nobody.
  final String? minimumVersion;

  /// Shown instead of the notes, when set.
  final String? message;

  /// The policy in [notes] for a release of [version], or an empty one.
  ///
  /// Anything that can't be read forces nobody: a marker that isn't JSON, a
  /// `minimumVersion` that isn't a dotted version, or one above [version]
  /// (an update to [version] could never satisfy it). Only the first marker
  /// counts.
  static UpdateMarker read(String? notes, {required String version}) {
    final match = notes == null ? null : _marker.firstMatch(notes);
    if (match == null) return const UpdateMarker();
    final Object? json;
    try {
      json = jsonDecode(match.group(1)!);
    } on FormatException {
      return const UpdateMarker();
    }
    if (json is! Map) return const UpdateMarker();
    final rawFloor = json['minimumVersion'];
    final floor = rawFloor is String ? rawFloor.trim() : null;
    final rawMessage = json['message'];
    final message = rawMessage is String ? rawMessage.trim() : null;
    final readable =
        floor != null && isValidVersion(floor) && !versionLt(version, floor);
    return UpdateMarker(
      minimumVersion: readable ? floor : null,
      message: message == null || message.isEmpty ? null : message,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is UpdateMarker &&
      other.minimumVersion == minimumVersion &&
      other.message == message;

  @override
  int get hashCode => Object.hash(minimumVersion, message);

  /// [notes] without any update marker, trimmed.
  static String strip(String? notes) =>
      (notes ?? '').replaceAll(_marker, '').trim();
}
