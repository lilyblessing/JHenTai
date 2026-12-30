import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/ex_permission_probe.dart';

void main() {
  group('classifyExHomepageResponse', () {
    test('valid homepage with EX gallery links is granted', () {
      expect(
        classifyExHomepageResponse('<a href="https://exhentai.org/g/123456/abcdef1234/">Title</a>'),
        ExPermissionStatus.granted,
      );
    });

    test('empty or explicit sad-panda/login responses are denied', () {
      expect(classifyExHomepageResponse('   '), ExPermissionStatus.denied);
      expect(classifyExHomepageResponse('<title>Sad Panda</title>'), ExPermissionStatus.denied);
      expect(classifyExHomepageResponse('You are not logged in'), ExPermissionStatus.denied);
    });

    test('Cloudflare, unknown HTML and missing body are unknown', () {
      expect(classifyExHomepageResponse('<title>Just a moment...</title>'), ExPermissionStatus.unknown);
      expect(classifyExHomepageResponse('<html><body>maintenance</body></html>'), ExPermissionStatus.unknown);
      expect(classifyExHomepageResponse(null), ExPermissionStatus.unknown);
    });
  });
}
