import 'dart:io';

import 'package:jhentai/src/service/path_service.dart';

/// Point pathService at a temp dir so production log calls in offline tests
/// never hit uninitialized state (log file under <dir>/logs).
void initPathServiceForTests() {
  final Directory tmp = Directory.systemTemp.createTempSync('jhentai_test_');
  Directory('${tmp.path}/logs').createSync(recursive: true);
  pathService.tempDir = tmp;
  pathService.appDocDir = tmp;
  pathService.appSupportDir = tmp;
  pathService.systemDownloadDir = tmp;
}
