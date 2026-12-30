import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';

/// Global Flutter test bootstrap.
///
/// Stage-2 migration tests open SQLite through package:sqlite3. Windows hosts
/// normally do not ship a sqlite3.dll on PATH, while the OS-provided
/// winsqlite3.dll exports the same standard SQLite API. Prefer an explicit
/// sqlite3.dll when present, otherwise fall back to winsqlite3.dll so the same
/// offline test suite can run in the Windows-only CI workflow.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if (Platform.isWindows) {
    open.overrideFor(OperatingSystem.windows, () {
      try {
        return DynamicLibrary.open('sqlite3.dll');
      } catch (_) {
        return DynamicLibrary.open('winsqlite3.dll');
      }
    });
  }
  await testMain();
}
