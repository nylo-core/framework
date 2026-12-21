import 'package:recase/recase.dart';

/// This stub is used to create a ScreenPolicy class in the /app/policies/ directory.
String screenPolicyStub(ReCase rc) =>
    '''
import 'package:material_ui/material_ui.dart';
import 'package:nylo_framework/nylo_framework.dart';

/* ${rc.pascalCase} Screen Policy
|--------------------------------------------------------------------------
| Blocks screenshots and recordings on the routes and pages that use it,
| and shows a privacy view in their place.
|
| router.add(MyPage.path).screenPolicy(const ${rc.pascalCase}ScreenPolicy());
|
| Learn more: https://nylo.dev/docs/7.x/screen-policy
|-------------------------------------------------------------------------- */

class ${rc.pascalCase}ScreenPolicy extends ScreenPolicy {
  const ${rc.pascalCase}ScreenPolicy();

  /// The view shown in place of the page. Null uses the app's policy's view.
  @override
  Widget? privacyView(BuildContext context, PrivacyViewReason reason) => null;

  /// Runs for each screenshot or recording while a page using this policy
  /// is visible. Needs `nylo.useScreenPolicy(detectCaptures: true)`.
  @override
  void onCapture(ScreenCapture capture) {}
}
''';
