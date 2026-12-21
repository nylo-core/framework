import 'package:flutter_test/flutter_test.dart';
import 'package:recase/recase.dart';
import 'package:nylo_framework/metro/stubs/screen_policy_stub.dart';

void main() {
  group('screenPolicyStub', () {
    final String stub = screenPolicyStub(ReCase('banking'));

    test('makes a const ScreenPolicy subclass', () {
      expect(stub, contains('class BankingScreenPolicy extends ScreenPolicy {'));
      expect(stub, contains('const BankingScreenPolicy();'));
    });

    test('overrides the privacy view and capture handler', () {
      expect(
        stub,
        contains(
          'Widget? privacyView(BuildContext context, PrivacyViewReason reason) => null;',
        ),
      );
      expect(stub, contains('void onCapture(ScreenCapture capture) {}'));
    });

    test('shows how to use it on a route', () {
      expect(
        stub,
        contains('.screenPolicy(const BankingScreenPolicy());'),
      );
    });
  });
}
