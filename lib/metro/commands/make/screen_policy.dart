import '/metro/ny_cli.dart';
import '/metro/stubs/screen_policy_stub.dart';

import 'package:recase/recase.dart';

/// Entry point for the make:screen_policy command.
Future<void> main(List<String> arguments) async =>
    await _MakeScreenPolicyCommand(arguments).run();

/// Make Screen Policy Command
///
/// Usage:
///   [From Terminal] metro make:screen_policy banking
class _MakeScreenPolicyCommand extends NyCustomCommand {
  _MakeScreenPolicyCommand(super.arguments);

  @override
  CommandBuilder builder(CommandBuilder command) {
    command.addFlag(
      "help",
      abbr: "h",
      help: "e.g. make:screen_policy banking",
    );
    command.addFlag(
      "force",
      abbr: "f",
      help: "Creates a new screen policy even if it already exists.",
    );

    return command;
  }

  @override
  Future<void> handle(CommandResult result) async {
    final String policyName = requireArgument(
      result,
      message: 'A screen policy name is required',
    );

    MetroProjectFile projectFile = MetroService.createMetroProjectFile(
      policyName,
      prefix: RegExp(r'(_?screen_policy)'),
    );

    String cleanName = projectFile.name.snakeCase.replaceAll(
      RegExp(r'(_?screen_policy)'),
      "",
    );

    ReCase classReCase = ReCase(cleanName);

    await MetroService.makeScreenPolicy(
      classReCase.snakeCase,
      screenPolicyStub(classReCase),
      forceCreate: result.hasForceFlag,
      creationPath: projectFile.creationPath,
    );
  }
}
