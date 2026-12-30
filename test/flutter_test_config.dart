import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:sqlite3/open.dart';

/// Global Flutter test bootstrap.
///
/// Stage-2 migration tests open SQLite through package:sqlite3. On Windows the
/// CI workflow downloads the official sqlite3.dll and exposes its absolute path
/// through SQLITE3_DLL; local Windows runs fall back to a sqlite3.dll on PATH.
/// Do not substitute winsqlite3.dll here: it is not ABI-complete for Drift and
/// can crash the test isolate during migrations.
Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  if (Platform.isWindows) {
    open.overrideFor(OperatingSystem.windows, () {
      final String? explicitPath = Platform.environment['SQLITE3_DLL'];
      if (explicitPath != null && explicitPath.isNotEmpty) {
        return DynamicLibrary.open(explicitPath);
      }
      return DynamicLibrary.open('sqlite3.dll');
    });
  }
  await testMain();
}
