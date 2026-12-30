import 'package:flutter_test/flutter_test.dart';
import 'package:jhentai/src/utils/ex_permission_probe.dart';

void main() {
  group('classifyExAccountPageResponse', () {
    test('valid account page with profile form and option blocks is granted', () {
      expect(
        classifyExAccountPageResponse('<form id="profile_form"></form><div class="optouter"></div>'),
        ExPermissionStatus.granted,
      );
    });

    test('empty or explicit sad-panda/login responses are denied', () {
      expect(classifyExAccountPageResponse('   '), ExPermissionStatus.denied);
      expect(classifyExAccountPageResponse('<title>Sad Panda</title>'), ExPermissionStatus.denied);
      expect(classifyExAccountPageResponse('You are not logged in'), ExPermissionStatus.denied);
    });

    test('redirects from EX login flow are denied without following loop', () {
      expect(
        classifyExAccountResponse(statusCode: 302, body: ''),
        ExPermissionStatus.denied,
      );
      expect(classifyExAccountResponse(statusCode: 403, body: ''), ExPermissionStatus.unknown);
    });

    test('Cloudflare, unknown HTML and missing body are unknown', () {
      expect(classifyExAccountPageResponse('<title>Just a moment...</title>'), ExPermissionStatus.unknown);
      expect(classifyExAccountPageResponse('<html><body>maintenance</body></html>'), ExPermissionStatus.unknown);
      expect(classifyExAccountPageResponse('<div class="optouter"></div>'), ExPermissionStatus.unknown);
      expect(classifyExAccountPageResponse(null), ExPermissionStatus.unknown);
    });
  });
}
