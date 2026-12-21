import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' show max;

import 'package:recase/recase.dart';

import '/metro/live/live_app.dart';
import '/metro/live/live_discovery.dart';
import '/metro/live/live_manifest.dart';
import '/metro/live/live_options.dart';
import '/metro/live/live_platform_links.dart';
import '/metro/live/live_output.dart';
import '/metro/live/live_recorder.dart';
import '/metro/live/live_registry.dart';
import '/metro/live/live_runner.dart';
import '/metro/live/live_screenshots.dart';
import '/metro/live/live_shell.dart';
import '/metro/live/live_snapshot.dart';
import '/metro/live/live_state_fields.dart';
import '/metro/ny_cli.dart';
import '/metro/stubs/snapshot_seeder_stub.dart';

/// The top-level `metro live:*` commands, keyed by command name.
///
/// Everything that acts on the app runs through `metro live:run <name>`.
final Map<String, Future<void> Function(List<String>)> liveBuiltInCommands = {
  'live': _runLiveShell,
  'live:devices': (args) => _LiveDevicesCommand(args).run(),
  'live:status': (args) => _LiveStatusCommand(args).run(),
  'live:run': _runLiveRunCommand,
};

/// A built-in action run with `metro live:run <name>`.
class LiveRunAction {
  /// Creates a [LiveRunAction] described by [description].
  const LiveRunAction(this.description, this.create);

  /// The one-line description shown by `metro live:run`.
  final String description;

  /// Creates the command with its arguments.
  final NyCustomCommand Function(List<String> arguments) create;

  /// Runs the action with its arguments, including any shared live flags.
  Future<void> run(List<String> arguments) => create(arguments).run();
}

/// The built-in actions of `metro live:run`, in the order they're listed.
///
/// A built-in action wins over an app command with the same name.
final Map<String, LiveRunAction> liveRunActions = {
  'data': LiveRunAction(
    'Show the data and fields of the page on screen',
    _LiveDataCommand.new,
  ),
  'routes': LiveRunAction('List the registered routes', _LiveRoutesCommand.new),
  'route': LiveRunAction(
    'Open a page, with optional --data',
    _LiveRouteCommand.new,
  ),
  'back': LiveRunAction(
    'Go back a page, or back to a route',
    _LiveBackCommand.new,
  ),
  'deeplink': LiveRunAction(
    'Open a deep link, or show how they are set up',
    _LiveDeepLinkCommand.new,
  ),
  'storage': LiveRunAction(
    'List local storage, or show, save or delete one value',
    _LiveStorageCommand.new,
  ),
  'storage:clear': LiveRunAction(
    'Clear local storage, with optional --keep',
    _LiveStorageClearCommand.new,
  ),
  'backpack': LiveRunAction(
    'List Backpack values, or show, save or delete one',
    _LiveBackpackCommand.new,
  ),
  'auth': LiveRunAction(
    'Show who is signed in, or sign in and out',
    _LiveAuthCommand.new,
  ),
  'locale': LiveRunAction('Switch the app\'s language', _LiveLocaleCommand.new),
  'theme': LiveRunAction('Switch the app\'s theme', _LiveThemeCommand.new),
  'state': LiveRunAction(
    'Send data to a state with updateState',
    _LiveStateCommand.new,
  ),
  'event': LiveRunAction('Fire one of your events', _LiveEventCommand.new),
  'toast': LiveRunAction('Show a toast notification', _LiveToastCommand.new),
  'screenshot': LiveRunAction(
    'Save a screenshot of the app, or of one --area',
    _LiveScreenshotCommand.new,
  ),
  'playbook': LiveRunAction(
    'Play playbooks, or list them',
    _LivePlaybookCommand.new,
  ),
};

/// Live commands another one took over, and what to type instead.
///
/// They were commands of their own until their argument told them apart, so a
/// developer's muscle memory - and any live script written before - still
/// reaches for them.
const Map<String, String> liveCommandsMoved = {
  'storage:get': 'storage <key>',
  'storage:set': 'storage <key> <value>',
  'storage:delete': 'storage <key> --delete',
  'backpack:get': 'backpack <key>',
  'backpack:set': 'backpack <key> <value>',
  'backpack:delete': 'backpack <key> --delete',
  'login': 'auth login --data <json>',
  'logout': 'auth logout',
  'import': 'seed <file>',
};

/// The message for [name] when it moved, or null when it didn't.
///
/// [runner] says where the replacement is typed from: `storage` and friends
/// run through `live:run`, while `seed` only runs inside `metro live`.
String? liveCommandMoved(String name, {LiveRunner? runner}) {
  final String? now = liveCommandsMoved[name];
  if (now == null) return null;
  final String head = now.split(' ').first;
  final String where;
  if (liveRunActions.containsKey(head)) {
    where = runner?.runActionName(now) ?? 'metro live:run $now';
  } else if (_isShellOnly(head)) {
    where = runner == null ? '$now inside metro live' : now;
  } else {
    where = runner?.commandName(now) ?? 'metro live:$now';
  }
  return '"$name" is now $where';
}

/// Whether [name] is a `metro live` command with no `live:<name>` of its own.
bool _isShellOnly(String name) =>
    _liveShellBuiltIns.containsKey(name) &&
    !liveBuiltInCommands.containsKey('live:$name');

/// Splits `metro live:run` arguments into the command [name] and everything/// Splits `metro live:run` arguments into the command [name] and everything
/// else, keeping the shared live flags (wherever they appear) in [arguments].
///
/// [name] is null when no command name comes before the first argument that
/// isn't a shared live flag; that argument (e.g. `--help`, or a command's own
/// option) is returned as [stoppedAt].
({String? name, List<String> arguments, String? stoppedAt})
splitLiveRunArguments(List<String> arguments) {
  const Set<String> flagsWithValues = {'-d', '--device', '--uri', '--timeout'};
  for (int i = 0; i < arguments.length; i++) {
    final String arg = arguments[i];
    if (flagsWithValues.contains(arg)) {
      i++;
      continue;
    }
    if (arg == '--all' ||
        arg == '--json' ||
        arg.startsWith('--device=') ||
        arg.startsWith('--uri=') ||
        arg.startsWith('--timeout=')) {
      continue;
    }
    if (arg.startsWith('-')) {
      return (name: null, arguments: arguments, stoppedAt: arg);
    }
    return (
      name: arg,
      arguments: [...arguments.sublist(0, i), ...arguments.sublist(i + 1)],
      stoppedAt: null,
    );
  }
  return (name: null, arguments: arguments, stoppedAt: null);
}

/// The `metro live:run` help: the built-in actions, then the project's live
/// commands from `commands.json`.
String liveRunUsage(List<LiveManifestEntry> projectCommands) {
  final List<LiveManifestEntry> sorted = List<LiveManifestEntry>.of(
    projectCommands,
  )..sort((a, b) => a.fullName.compareTo(b.fullName));
  final int width = [
    ...liveRunActions.keys,
    ...sorted.map((entry) => entry.fullName),
  ].map((name) => name.length).reduce((a, b) => a > b ? a : b);

  final StringBuffer buffer = StringBuffer()
    ..writeln('Usage: metro live:run <command> [arguments]')
    ..writeln()
    ..writeln('Built-in commands:');
  for (final MapEntry<String, LiveRunAction> action in liveRunActions.entries) {
    buffer.writeln(
      '  ${action.key.padRight(width + 2)}${action.value.description}',
    );
  }

  buffer
    ..writeln()
    ..writeln('Your commands (lib/app/commands):');
  if (sorted.isEmpty) {
    buffer.writeln(
      '  None yet. Create one with: metro make:command seed_cart --live',
    );
  }
  for (final LiveManifestEntry entry in sorted) {
    buffer.writeln(
      '  ${entry.fullName.padRight(width + 2)}${entry.description ?? ''}'
          .trimRight(),
    );
  }

  buffer
    ..writeln()
    ..writeln('Run metro live:run <command> --help for its options.')
    ..writeln()
    ..writeln('Options for every command:')
    ..write(LiveOptions.usage.split('\n').map((line) => '  $line').join('\n'));
  return buffer.toString();
}

/// Shared plumbing for the built-in live commands: the `-d/--device`,
/// `--all`, `--json`, `--uri` and `--timeout` flags, argument errors, and
/// exit codes.
abstract class _LiveBuiltInCommand extends NyCustomCommand {
  _LiveBuiltInCommand(super.arguments);

  /// An example invocation shown in `--help`, without the `metro` prefix.
  String get example;

  /// The `--help` line: [example] as it's typed.
  String get exampleHelp => 'e.g. metro $example';

  /// Adds the command's own options and flags.
  void options(CommandBuilder command) {}

  /// Rewrites the arguments before they're parsed, e.g. to read a value
  /// given to a flag.
  List<String> prepare(List<String> arguments) => arguments;

  /// Runs the command with the parsed [result] and shared [options].
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  );

  @override
  CommandBuilder builder(CommandBuilder command) {
    command.addFlag('help', abbr: 'h', help: exampleHelp);
    options(command);
    command.addOption(
      'device',
      abbr: 'd',
      help:
          'Target an app by its number in `metro live:devices` or its device '
          'name.',
    );
    command.addFlag('all', help: 'Run on every running app of this project.');
    command.addFlag('json', help: 'Print machine-readable JSON.');
    command.addOption(
      'uri',
      help: 'Use this VM service address instead of discovering apps.',
    );
    command.addOption(
      'timeout',
      help: 'Seconds to wait for each app while discovering.',
      defaultValue: '3',
    );
    return command;
  }

  @override
  Future<void> run() async {
    try {
      arguments = prepare(expandLiveFileArguments(arguments));
      await super.run();
    } on FormatException catch (e) {
      error(e.message);
      stdout.writeln('\nUsage:\n${builder(CommandBuilder()).usage}');
      exit(64);
    } on _LiveUsageError catch (e) {
      error(e.message);
      exit(e.exitCode);
    }
  }

  /// Runs the command on [runner]'s apps and returns its exit code.
  ///
  /// Unlike [run], mistakes in the arguments are printed rather than ending
  /// Metro, so `metro live` can carry on.
  Future<int> runWith(LiveRunner runner) async {
    final CommandBuilder command = builder(CommandBuilder());
    try {
      final List<String> expanded = prepare(expandLiveFileArguments(arguments));
      if (expanded.contains('--help') || expanded.contains('-h')) {
        runner.output.line('Usage:\n${command.usage}');
        return 0;
      }
      final CommandResult result = command.parse(expanded);
      return await execute(result, _options(result), runner);
    } on FormatException catch (e) {
      runner.output.error(e.message);
      runner.output.line('\nUsage:\n${command.usage}');
      return 64;
    } on _LiveUsageError catch (e) {
      runner.output.error(e.message);
      return e.exitCode;
    }
  }

  /// Ends the command with [message]; [run] exits with [exitCode] and
  /// [runWith] returns it.
  @override
  Never abort([String? message, int exitCode = 1]) => throw _LiveUsageError(
    message ?? 'The arguments aren\'t valid.',
    exitCode,
  );

  @override
  Future<void> handle(CommandResult result) async {
    final int code = await execute(result, _options(result), LiveRunner());
    if (code != 0) exit(code);
  }

  LiveOptions _options(CommandResult result) => LiveOptions(
    device: result.getString('device'),
    all: result.getBool('all') ?? false,
    json: result.getBool('json') ?? false,
    uri: result.getString('uri'),
    timeout: LiveOptions.parseTimeout(result.getString('timeout')),
  );

  /// The positional argument at [index], or null.
  String? positional(CommandResult result, int index) =>
      result.rest.length > index ? result.rest[index] : null;

  /// The positional argument at [index], or exits with [message].
  String requirePositional(CommandResult result, int index, String message) {
    final String? value = positional(result, index)?.trim();
    if (value == null || value.isEmpty) {
      abort('$message\n\nUsage:\n${builder(CommandBuilder()).usage}', 64);
    }
    return value;
  }
}

/// A live command that only runs inside `metro live`, with no `metro live:*`
/// of its own, so its [example] is typed as it is.
abstract class _LiveShellOnlyCommand extends _LiveBuiltInCommand {
  _LiveShellOnlyCommand(super.arguments);

  @override
  String get exampleHelp => 'e.g. $example';
}

/// A mistake in a live command's arguments.
class _LiveUsageError implements Exception {
  _LiveUsageError(this.message, this.exitCode);

  final String message;
  final int exitCode;
}

/// Decodes [text] as JSON, exiting with a clear message when it isn't.
Object? _decodeJsonArgument(String flag, String text) {
  try {
    return jsonDecode(text);
  } on FormatException catch (e) {
    throw FormatException('$flag must be valid JSON (${e.message}).');
  }
}

/// JSON when [text] is valid JSON, otherwise the text itself.
Object? _jsonOrString(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return text;
  }
}

Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : <String, Object?>{};

String _stack(Object? stack) =>
    stack is List && stack.isNotEmpty ? stack.join(' → ') : '(empty)';

// ---------------------------------------------------------------------------
// Inspect
// ---------------------------------------------------------------------------

class _LiveDevicesCommand extends _LiveBuiltInCommand {
  _LiveDevicesCommand(super.arguments);

  @override
  String get example => 'live:devices';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) async {
    final LiveDiscoveryResult discovered;
    try {
      discovered = await runner.discover(options);
    } on LiveDiscoveryException catch (e) {
      runner.output.error(e.message);
      return 1;
    } on LiveCommandException catch (e) {
      runner.output.error(e.message);
      return 1;
    }

    final List<LiveApp> apps = discovered.apps;
    if (options.json) {
      runner.output.json([
        for (int i = 0; i < apps.length; i++)
          {
            'index': i + 1,
            'device': apps[i].device,
            'package': apps[i].package,
            'uri': apps[i].uri.toString(),
            'status': apps[i].status,
          },
      ]);
    } else if (apps.isEmpty) {
      runner.output.note(
        'No running ${runner.project.packageName} app found. Start it with '
        '`flutter run` (a debug build) and try again.',
      );
      runner.printSkipped(discovered.skipped);
    } else {
      final LiveBlock block = LiveBlock()
        ..heading('Running apps for ${runner.project.packageName}:')
        ..table(
          ['#', 'DEVICE', 'PLATFORM', 'MODE', 'ROUTE', 'APP'],
          [
            for (int i = 0; i < apps.length; i++)
              [
                '${i + 1}',
                apps[i].device,
                '${apps[i].status['platform'] ?? '-'}',
                '${apps[i].status['mode'] ?? '-'}',
                '${apps[i].status['route'] ?? '-'}',
                '${apps[i].status['app'] ?? '-'}',
              ],
          ],
        );
      runner.output.block(block);
      runner.printSkipped(discovered.skipped);
    }

    await Future.wait(apps.map((app) => app.close()));
    return 0;
  }
}

class _LiveStatusCommand extends _LiveBuiltInCommand {
  _LiveStatusCommand(super.arguments);

  @override
  String get example => 'live:status';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    return runner.run(options, (app, block) async {
      final Map<String, Object?> status = _map(await app.call('status'));
      app.status = status;
      renderStatus(block, app.device, status);
      return status;
    });
  }
}

/// Adds the `live:status` view of [status] for [device] to [block].
void renderStatus(LiveBlock block, String device, Map<String, Object?> status) {
  final Object? authenticated = status['authenticated'];
  final Object? commands = status['commands'];
  final String platform = [
    status['platform'],
    status['osVersion'],
  ].where((part) => part != null && '$part'.isNotEmpty).join(' · ');

  final List<List<String>> rows = [
    [
      'App',
      '${status['app'] ?? '-'}${status['env'] != null ? ' (${status['env']})' : ''}',
    ],
    ['Device', platform.isEmpty ? device : '$device · $platform'],
    ['Mode', '${status['mode'] ?? '-'}'],
    ['Route', '${status['route'] ?? '-'}'],
    ['Stack', _stack(status['stack'])],
    ['Locale', '${status['locale'] ?? '-'}'],
    ['Theme', '${status['theme'] ?? '-'}'],
    [
      'Authenticated',
      authenticated == null
          ? 'not configured'
          : (authenticated == true ? 'yes' : 'no'),
    ],
    [
      'Live commands',
      commands is List && commands.isNotEmpty ? commands.join(', ') : 'none',
    ],
    if (status['seeders'] case final Object? seeders?)
      [
        'Seeders',
        seeders is List && seeders.isNotEmpty ? seeders.join(', ') : 'none',
      ],
  ];
  final int width = rows
      .map((row) => row.first.length)
      .reduce((a, b) => a > b ? a : b);
  for (final List<String> row in rows) {
    block.plain('${row.first.padRight(width + 2)}${row.last}');
  }
}

class _LiveDataCommand extends _LiveBuiltInCommand {
  _LiveDataCommand(super.arguments);

  @override
  String get example => 'live:run data';

  @override
  void options(CommandBuilder command) {
    command.addFlag(
      'fields',
      help:
          'Read the fields the state class declares (use --no-fields to skip '
          'them).',
      defaultValue: true,
    );
    command.addFlag(
      'full',
      help: 'Print values in full instead of shortening them.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? target = positional(result, 0);
    final bool wantsFields = result.getBool('fields') ?? true;
    final bool full = result.getBool('full') ?? false;

    return runner.run(options, (app, block) async {
      _requireProtocol(app, 3, 'reading a page\'s data');
      final Map<String, Object?> payload = _map(
        await app.call('state.data', {'target': ?target}),
      );

      List<LiveStateField>? fields;
      String? unavailable;
      if (wantsFields) {
        try {
          fields = await LiveStateFields.read(
            app,
            _map(payload['inspect']),
            timeout: LiveRunner.commandTimeout,
          );
        } on LiveStateFieldsUnavailable catch (e) {
          unavailable = e.message;
        }
      }

      renderStateData(
        block,
        payload,
        fields: fields,
        unavailable: unavailable,
        full: full,
        target: runner.runActionName('data'),
      );
      return {
        // `inspect` only tells Metro where to read the fields from.
        ...payload..remove('inspect'),
        if (fields != null)
          'fields': [for (final LiveStateField field in fields) field.toJson()],
      };
    });
  }
}

/// Adds the `data` view of a `state.data` [payload] to [block]: what the page
/// is, the data it was opened with, and the [fields] its state declares.
///
/// [unavailable] explains why [fields] is null when the app couldn't be read.
/// Values are shortened to one line unless [full]. [target] is how to run the
/// command again for another state.
void renderStateData(
  LiveBlock block,
  Map<String, Object?> payload, {
  List<LiveStateField>? fields,
  String? unavailable,
  bool full = false,
  String target = 'metro live:run data',
}) {
  final Map<String, Object?> state = _map(payload['state']);
  block.heading('${state['widget'] ?? 'The page'} · ${state['kind'] ?? '-'}');

  final Object? actions = state['actions'];
  final List<List<String>> rows = [
    if (state['name'] != null) ['state', '${state['name']}'],
    if (payload['route'] != null) ['route', '${payload['route']}'],
    if (state['controller'] != null) ['controller', '${state['controller']}'],
    if (actions is List && actions.isNotEmpty) ['actions', actions.join(', ')],
  ];
  final int width = rows
      .map((List<String> row) => row.first.length)
      .fold(0, (int a, int b) => a > b ? a : b);
  for (final List<String> row in rows) {
    block.plain('  ${row.first.padRight(width + 2)}${row.last}');
  }

  block
    ..plain('')
    ..heading('data');
  if (state['data'] != null) {
    block.json(state['data']);
  } else if (state['controller'] == null) {
    // data() reads the route arguments off a NyStatefulWidget's controller.
    block.note(
      'Nothing: only a NyStatefulWidget is given the data a route carries',
    );
  } else {
    block.note('No data was passed to this page');
  }

  if (state['queryParameters'] != null) {
    block
      ..plain('')
      ..heading('queryParameters')
      ..json(state['queryParameters']);
  }

  if (unavailable != null) {
    block
      ..plain('')
      ..heading('fields')
      ..note(unavailable);
  } else if (fields != null) {
    block.plain('');
    renderStateFields(block, fields, full: full);
  }

  renderOtherStates(block, payload, target: target);
}

/// Adds a `fields` section for the [fields] of a state to [block].
void renderStateFields(
  LiveBlock block,
  List<LiveStateField> fields, {
  bool full = false,
}) {
  block.heading('fields');
  if (fields.isEmpty) {
    block.note('This state declares no fields of its own');
    return;
  }

  if (full) {
    for (final LiveStateField field in fields) {
      block
        ..plain('')
        ..plain('  ${field.name}  ${_fieldSuffix(field)}'.trimRight());
      if (field.unread != null) {
        block.note(field.unread!);
      } else {
        block.json(field.value);
      }
    }
    return;
  }

  final int width = fields
      .map((LiveStateField field) => field.name.length)
      .fold(0, (int a, int b) => a > b ? a : b);
  for (final LiveStateField field in fields) {
    final String suffix = _fieldSuffix(field);
    block.plain(
      '  ${field.name.padRight(width + 2)}${_fieldValue(field)}'
              '${suffix.isEmpty ? '' : '  $suffix'}'
          .trimRight(),
    );
  }
}

/// Adds the other Nylo states on screen, and how to look at one, to [block].
void renderOtherStates(
  LiveBlock block,
  Map<String, Object?> payload, {
  String target = 'metro live:run data',
}) {
  final Object? listed = payload['states'];
  if (listed is! List) return;
  final Object? shown = _map(payload['state'])['state'];
  final List<Map<String, Object?>> others = [
    for (final Object? state in listed)
      if (state is Map && state['state'] != shown) _map(state),
  ];
  if (others.isEmpty) return;

  block
    ..plain('')
    ..heading('Also on screen')
    ..table(
      ['WIDGET', 'STATE', 'KIND'],
      [
        for (final Map<String, Object?> state in others)
          ['${state['widget']}', '${state['name'] ?? '-'}', '${state['kind']}'],
      ],
    )
    ..note('Look at one with $target ${others.first['widget']}');
}

/// The one-line rendering of a field's value.
String _fieldValue(LiveStateField field) {
  if (field.unread != null) return '(${field.unread})';
  // `Instance of 'ScrollController'` says no more than the type does.
  if (field.isOpaque) return field.type;
  return LiveFormat.value(field.value, max: 80);
}

/// The `· 12 items` note after a collection field's value.
String _fieldSuffix(LiveStateField field) {
  final int? count = field.count;
  if (count == null) return '';
  final String items = '$count ${count == 1 ? 'item' : 'items'}';
  return field.truncated ? '· $items, first shown' : '· $items';
}

class _LiveRoutesCommand extends _LiveBuiltInCommand {
  _LiveRoutesCommand(super.arguments);

  @override
  String get example => 'live:run routes';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(await app.call('routes'));
      final Object? routes = payload['routes'];
      if (routes is! List || routes.isEmpty) {
        block.note('No routes are registered');
        return payload;
      }
      final List<String> paths = routes.map((route) => '$route').toList();
      final int width = paths
          .map((path) => path.length)
          .reduce((a, b) => a > b ? a : b);
      for (final String path in paths) {
        final List<String> markers = [
          if (payload['initial'] == path) 'initial',
          if (payload['auth'] == path) 'auth',
          if (payload['unknown'] == path) 'unknown',
        ];
        block.plain(
          markers.isEmpty
              ? path
              : '${path.padRight(width + 2)}${markers.join(', ')}',
        );
      }
      return payload;
    });
  }
}

class _LiveDeepLinkCommand extends _LiveBuiltInCommand {
  _LiveDeepLinkCommand(super.arguments);

  @override
  String get example => 'live:run deeplink myapp://product/42';

  @override
  void options(CommandBuilder command) {
    command.addFlag(
      'dry',
      help: 'Say where the link would go without going there.',
    );
    command.addFlag(
      'callback',
      help: 'Run onIncomingLink (use --no-callback to route straight past it).',
      defaultValue: true,
    );
    command.addFlag(
      'cold',
      help: 'Hot restart first, so the link arrives at a freshly started app.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? link = positional(result, 0);
    final bool dry = result.getBool('dry') ?? false;
    final bool callback = result.getBool('callback') ?? true;
    final bool cold = result.getBool('cold') ?? false;

    if (link == null) {
      if (dry || cold || !callback) {
        abort('A link is required, e.g. metro $example', 64);
      }
      final PlatformLinks platform = PlatformLinks.read(runner.root);
      return runner.run(options, (app, block) async {
        _requireProtocol(app, 8, 'deep links');
        final Map<String, Object?> payload = _map(
          await app.call('deeplink.show'),
        );
        renderDeepLinkSetup(block, payload, platform);
        return {...payload, 'platform': platform.toJson()};
      });
    }

    // A path alone would skip the parsing that most often goes wrong, and
    // `route` already does that job.
    final Uri? uri = Uri.tryParse(link);
    if (uri == null || !uri.hasScheme) {
      abort(
        '"$link" isn\'t a link. It needs a scheme, e.g. myapp://product/42.\n'
        'To go straight to a path, use ${runner.runActionName('route $link')}.',
        64,
      );
    }
    if (cold && dry) {
      abort('--cold restarts the app, so it can\'t be used with --dry.', 64);
    }

    final PlatformLinks platform = PlatformLinks.read(runner.root);
    return runner.run(options, (app, block) async {
      _requireProtocol(app, 8, 'deep links');
      if (cold) {
        final Duration took = await app.restart();
        block.note('Restarted in ${took.inMilliseconds}ms');
      }
      final Map<String, Object?> payload = _map(
        await app.call('deeplink.open', {
          'uri': link,
          if (dry) 'dry': true,
          if (!callback) 'callback': false,
        }, LiveRunner.commandTimeout),
      );
      renderDeepLink(block, payload, platform);
      return {...payload, 'platform': platform.toJson()};
    });
  }
}

/// Adds the outcome of a `deeplink.open` [payload] to [block], stage by
/// stage, so a link that goes nowhere says which step dropped it.
void renderDeepLink(
  LiveBlock block,
  Map<String, Object?> payload,
  PlatformLinks platform,
) {
  block.note('${payload['uri']} → ${payload['path']}');

  if (payload['registered'] != true) {
    block.warning(
      payload['usedFallback'] == true
          ? '${payload['path']} isn\'t registered — falling back to '
                '${payload['target']}'
          : '${payload['path']} isn\'t registered, and no fallbackRoute is '
                'set — the unknown route handles it',
    );
  }

  switch (payload['callback']) {
    case 'continued':
      block.note('onIncomingLink continued');
    case 'stopped':
      block.warning('onIncomingLink returned false, so nothing was routed');
    case 'skipped':
      block.note('onIncomingLink skipped');
  }

  final Object? query = payload['queryParameters'];
  final String parameters = query is Map && query.isNotEmpty
      ? '  ${query.entries.map((e) => '${e.key}=${e.value}').join(' ')}'
      : '';

  if (payload['dry'] == true) {
    block
      ..success('Would open ${payload['target']}$parameters')
      ..note('Nothing was sent to the app');
  } else if (payload['routed'] == true) {
    block.success(
      '${payload['from'] ?? '-'} → ${payload['current'] ?? payload['target']}'
      '$parameters',
    );
  } else {
    block.note('Stayed on ${payload['current'] ?? '-'}');
  }

  renderPlatformReach(block, payload['uri'], platform);
}

/// Warns when the platform wouldn't deliver a link the app just routed.
///
/// The app never sees the scheme, so this is the one half `deeplink` can
/// only answer from the project's own iOS and Android config.
void renderPlatformReach(
  LiveBlock block,
  Object? link,
  PlatformLinks platform,
) {
  final String? scheme = Uri.tryParse('$link')?.scheme;
  if (scheme == null || scheme.isEmpty || platform.isEmpty) return;
  if (platform.accepts(scheme)) return;
  block.warning(
    'Routed in the app, but "$scheme" isn\'t declared in this project. '
    'A real link with that scheme wouldn\'t reach it'
    '${platform.schemes.isEmpty ? '' : ' (declared: ${platform.schemes.join(', ')})'}.',
  );
}

/// Adds the `deeplink` setup view: what the app does with links, and what
/// the project's platform config lets in.
void renderDeepLinkSetup(
  LiveBlock block,
  Map<String, Object?> payload,
  PlatformLinks platform,
) {
  final Object? routes = payload['routes'];
  final int count = routes is List ? routes.length : 0;
  final List<List<String>> rows = [
    ['Deep links', payload['enabled'] == true ? 'on' : 'off'],
    ['Fallback route', '${payload['fallbackRoute'] ?? '-'}'],
    ['onIncomingLink', payload['hasCallback'] == true ? 'set' : 'not set'],
    if (platform.iosFound)
      [
        'iOS schemes',
        platform.iosSchemes.isEmpty ? '-' : platform.iosSchemes.join(', '),
      ],
    if (platform.iosDomains.isNotEmpty)
      ['iOS domains', platform.iosDomains.join(', ')],
    if (platform.androidFound)
      [
        'Android schemes',
        platform.androidSchemes.isEmpty
            ? '-'
            : platform.androidSchemes.join(', '),
      ],
    if (platform.androidHosts.isNotEmpty)
      ['Android hosts', platform.androidHosts.join(', ')],
    ['Routes', '$count registered'],
  ];
  final int width = rows
      .map((List<String> row) => row.first.length)
      .reduce((int a, int b) => a > b ? a : b);
  for (final List<String> row in rows) {
    block.plain('${row.first.padRight(width + 2)}${row.last}');
  }

  if (payload['enabled'] != true) {
    block.note(
      'Links still resolve here, but the app won\'t receive real ones until '
      'you call nylo.useDeepLinks() in a provider.',
    );
  }
}

class _LiveStorageCommand extends _LiveBuiltInCommand {
  _LiveStorageCommand(super.arguments);

  @override
  String get example => 'live:run storage SK_COINS 10';

  @override
  void options(CommandBuilder command) {
    command.addFlag(
      'delete',
      // -d is --device on every live command, so delete takes -D.
      abbr: 'D',
      help: 'Remove the key from local storage and the Backpack.',
    );
    command.addOption(
      'ttl',
      help: 'Saving: expire the value after this many seconds.',
    );
    command.addFlag(
      'backpack',
      help: 'Saving: also put the value in Backpack.',
    );
    command.addFlag(
      'string',
      help: 'Saving: keep the value as text, even if it looks like JSON.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? key = positional(result, 0);
    final bool delete = result.getBool('delete') ?? false;
    // A second argument is the value to save; everything after it joins on.
    final bool saving = result.rest.length > 1;

    final String? ttlText = result.getString('ttl');
    final bool inBackpack = result.getBool('backpack') ?? false;
    final bool asString = result.getBool('string') ?? false;
    final List<String> savingOnly = [
      if (ttlText != null) '--ttl',
      if (inBackpack) '--backpack',
      if (asString) '--string',
    ];
    if (!saving && savingOnly.isNotEmpty) {
      abort(
        '${_andList(savingOnly)} '
        '${savingOnly.length == 1 ? 'only works' : 'only work'} when saving a '
        'value, e.g. ${runner.runActionName('storage SK_COINS 10')}',
        64,
      );
    }

    if (delete) {
      if (key == null) {
        abort(
          'A key is required to delete. To empty local storage, use '
          '${runner.runActionName('storage:clear')}.\n\n'
          'Usage:\n${builder(CommandBuilder()).usage}',
          64,
        );
      }
      if (saving) {
        abort('Use --delete with a key on its own, not with a value.', 64);
      }
      return runner.run(options, (app, block) async {
        final Map<String, Object?> payload = _map(
          await app.call('storage.delete', {'key': key}),
        );
        if (payload['existed'] == false) {
          block.note('$key wasn\'t set');
        } else {
          block.success('Deleted $key');
        }
        return payload;
      });
    }

    if (saving) {
      final String text = result.rest.sublist(1).join(' ');
      final Object? value = asString ? text : _jsonOrString(text);
      int? ttl;
      if (ttlText != null) {
        ttl = int.tryParse(ttlText);
        if (ttl == null || ttl <= 0) {
          abort('--ttl must be a positive number of seconds.', 64);
        }
      }
      return runner.run(options, (app, block) async {
        final Map<String, Object?> payload = _map(
          await app.call('storage.set', {
            'key': key,
            'value': value,
            'ttl': ?ttl,
            if (inBackpack) 'backpack': true,
          }),
        );
        final Object? expiresAt = payload['expiresAt'];
        block.success(
          'Saved $key (${payload['type'] ?? 'value'})'
          '${expiresAt != null ? ', expires $expiresAt' : ''}',
        );
        return payload;
      });
    }

    return runner.run(options, (app, block) async {
      if (key == null) {
        final Map<String, Object?> payload = _map(
          await app.call('storage.list'),
        );
        renderItems(block, payload['items'], empty: 'Storage is empty');
        return payload;
      }
      final Map<String, Object?> payload = _map(
        await app.call('storage.get', {'key': key}),
      );
      renderStoredValue(block, key, payload, missing: '$key isn\'t set');
      return payload;
    });
  }
}

/// [items] written out for a sentence: `a`, `a and b`, `a, b and c`.
String _andList(List<String> items) => items.length < 2
    ? items.join()
    : '${items.sublist(0, items.length - 1).join(', ')} and ${items.last}';

/// Adds a KEY / TYPE / VALUE (/ EXPIRES) table for storage-style [items].
void renderItems(LiveBlock block, Object? items, {required String empty}) {
  if (items is! List || items.isEmpty) {
    block.note(empty);
    return;
  }
  final List<Map<String, Object?>> rows = items.map(_map).toList()
    ..sort((a, b) => '${a['key']}'.compareTo('${b['key']}'));
  final bool expires = rows.any((row) => row['expiresAt'] != null);
  block.table(
    ['KEY', 'TYPE', 'VALUE', if (expires) 'EXPIRES'],
    [
      for (final Map<String, Object?> row in rows)
        [
          '${row['key']}',
          '${row['type'] ?? '-'}',
          LiveFormat.value(row['value']),
          if (expires) '${row['expiresAt'] ?? ''}',
        ],
    ],
  );
}

class _LiveStorageClearCommand extends _LiveBuiltInCommand {
  _LiveStorageClearCommand(super.arguments);

  @override
  String get example => 'live:run storage:clear --keep SK_USER';

  @override
  void options(CommandBuilder command) {
    command.addOption(
      'keep',
      help: 'Comma-separated keys to keep, e.g. --keep SK_USER,SK_BEARER_TOKEN',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final List<String> keep = (result.getString('keep') ?? '')
        .split(',')
        .map((key) => key.trim())
        .where((key) => key.isNotEmpty)
        .toList();
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('storage.clear', {if (keep.isNotEmpty) 'keep': keep}),
      );
      final Object? kept = payload['kept'];
      block.success(
        kept is List && kept.isNotEmpty
            ? 'Cleared storage (kept ${kept.join(', ')})'
            : 'Cleared storage',
      );
      return payload;
    });
  }
}

class _LiveBackpackCommand extends _LiveBuiltInCommand {
  _LiveBackpackCommand(super.arguments);

  @override
  String get example => 'live:run backpack auth_user';

  @override
  void options(CommandBuilder command) {
    command.addFlag(
      'delete',
      // -d is --device on every live command, so delete takes -D.
      abbr: 'D',
      help: 'Remove the key from the Backpack, leaving local storage alone.',
    );
    command.addFlag(
      'string',
      help: 'Saving: keep the value as text, even if it looks like JSON.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? key = positional(result, 0);
    final bool delete = result.getBool('delete') ?? false;
    // A second argument is the value to save; everything after it joins on.
    final bool saving = result.rest.length > 1;
    final bool asString = result.getBool('string') ?? false;

    if (!saving && asString) {
      abort(
        '--string only works when saving a value, e.g. '
        '${runner.runActionName('backpack auth_user \'{"id": 1}\'')}',
        64,
      );
    }

    if (delete) {
      if (key == null) {
        abort(
          'A key is required to delete.\n\n'
          'Usage:\n${builder(CommandBuilder()).usage}',
          64,
        );
      }
      if (saving) {
        abort('Use --delete with a key on its own, not with a value.', 64);
      }
      return runner.run(options, (app, block) async {
        _requireProtocol(app, 5, 'deleting a Backpack value');
        final Map<String, Object?> payload = _map(
          await app.call('backpack.delete', {'key': key}),
        );
        if (payload['existed'] == false) {
          block.note('$key wasn\'t in the Backpack');
        } else {
          block.success('Deleted $key from the Backpack');
        }
        return payload;
      });
    }

    if (saving) {
      final String text = result.rest.sublist(1).join(' ');
      final Object? value = asString ? text : _jsonOrString(text);
      return runner.run(options, (app, block) async {
        _requireProtocol(app, 6, 'saving a Backpack value');
        final Map<String, Object?> payload = _map(
          await app.call('backpack.set', {'key': key, 'value': value}),
        );
        block.success(
          'Saved $key to the Backpack (${payload['type'] ?? 'value'})',
        );
        return payload;
      });
    }

    return runner.run(options, (app, block) async {
      if (key == null) {
        final Map<String, Object?> payload = _map(
          await app.call('backpack.list'),
        );
        renderItems(block, payload['items'], empty: 'Backpack is empty');
        return payload;
      }

      _requireProtocol(app, 4, 'showing one Backpack value');
      final Map<String, Object?> payload = _map(
        await app.call('backpack.get', {'key': key}),
      );
      renderStoredValue(
        block,
        key,
        payload,
        missing: '$key isn\'t in the Backpack',
      );
      return payload;
    });
  }
}

/// Adds the whole value the app holds for [key] to [block], untruncated.
///
/// [missing] is the note shown when the app holds no value for it.
void renderStoredValue(
  LiveBlock block,
  String key,
  Map<String, Object?> payload, {
  required String missing,
}) {
  if (payload['exists'] != true) {
    block.note(missing);
    return;
  }
  final Object? expiresAt = payload['expiresAt'];
  block.heading(
    '$key  ${payload['type'] ?? ''}'
            '${expiresAt != null ? '  expires $expiresAt' : ''}'
        .trimRight(),
  );
  final Object? value = payload['value'];
  if (value is Map || value is List) {
    block.json(value);
  } else {
    block.plain('$value');
  }
}

// ---------------------------------------------------------------------------
// Navigate
// ---------------------------------------------------------------------------

class _LiveRouteCommand extends _LiveBuiltInCommand {
  _LiveRouteCommand(super.arguments);

  @override
  String get example => 'live:run route /profile --data \'{"id": 42}\'';

  @override
  void options(CommandBuilder command) {
    command.addOption('data', help: 'JSON data passed to the page.');
    command.addFlag('replace', help: 'Replace the current route.');
    command.addFlag('clear', help: 'Remove every other route from the stack.');
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    String path = requirePositional(result, 0, 'A route path is required.');
    if (!path.startsWith('/')) path = '/$path';

    final bool replace = result.getBool('replace') ?? false;
    final bool clear = result.getBool('clear') ?? false;
    if (replace && clear) {
      abort('Use either --replace or --clear, not both.', 64);
    }

    final String? dataText = result.getString('data');
    final Object? data = dataText == null
        ? null
        : _decodeJsonArgument('--data', dataText);

    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('route.push', {
          'path': path,
          'data': ?data,
          if (replace) 'navigation': 'replace',
          if (clear) 'navigation': 'clear',
        }),
      );
      renderRouteChange(block, path, payload);
      return payload;
    });
  }
}

/// Adds the outcome of a `route.push` to [path] to [block].
void renderRouteChange(
  LiveBlock block,
  String path,
  Map<String, Object?> payload,
) {
  final Object? from = payload['from'];
  final Object? current = payload['current'];
  if (payload['changed'] == false) {
    block.note(
      'Stayed on ${current ?? from ?? 'the current page'}. A route guard may '
      'have stopped the navigation to $path.',
    );
    return;
  }
  final String redirected = current != null && current != path
      ? ' (redirected from $path)'
      : '';
  block.success('${from ?? '-'} → ${current ?? path}$redirected');
}

class _LiveBackCommand extends _LiveBuiltInCommand {
  _LiveBackCommand(super.arguments);

  @override
  String get example => 'live:run back /home';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? path = positional(result, 0);
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('route.back', {'path': ?path}),
      );
      block.success('${payload['from'] ?? '-'} → ${payload['current'] ?? '-'}');
      return payload;
    });
  }
}

// ---------------------------------------------------------------------------
// Change state
// ---------------------------------------------------------------------------

class _LiveAuthCommand extends _LiveBuiltInCommand {
  _LiveAuthCommand(super.arguments);

  @override
  String get example => 'live:run auth login --data \'{"id": 42}\'';

  @override
  void options(CommandBuilder command) {
    command.addOption('data', help: 'Signing in: the user as a JSON object.');
    command.addOption('session', help: 'A named auth session, e.g. device.');
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String? verb = positional(result, 0);
    final String? session = result.getString('session');
    final String? dataText = result.getString('data');

    if (verb != null && verb != 'login' && verb != 'logout') {
      abort(
        '"$verb" isn\'t something auth does. Use '
        '${runner.runActionName('auth login')} or '
        '${runner.runActionName('auth logout')}, or auth on its own to see '
        'who is signed in.',
        64,
      );
    }
    if (verb != 'login' && dataText != null) {
      abort('--data only works when signing in, e.g. metro $example', 64);
    }

    if (verb == 'login') {
      final String? given = dataText ?? positional(result, 1);
      if (given == null) {
        abort(
          'The user data is required, e.g. metro $example\n\n'
          'Usage:\n${builder(CommandBuilder()).usage}',
          64,
        );
      }
      final String label = dataText == null ? 'The user data' : '--data';
      final Object? data = _decodeJsonArgument(label, given);
      if (data is! Map) {
        abort('$label must be a JSON object.', 64);
      }
      return runner.run(options, (app, block) async {
        final Map<String, Object?> payload = _map(
          await app.call('auth.login', {'data': data, 'session': ?session}),
        );
        block.success(
          payload['authenticated'] == false
              ? 'The app didn\'t keep the session'
              : 'Signed in${session != null ? ' ($session session)' : ''}',
        );
        final Object? user = payload['user'];
        if (user != null) block.note(LiveFormat.value(user, max: 100));
        return payload;
      });
    }

    if (verb == 'logout') {
      return runner.run(options, (app, block) async {
        final Map<String, Object?> payload = _map(
          await app.call('auth.logout', {'session': ?session}),
        );
        block.success(
          'Signed out${session != null ? ' ($session session)' : ''}',
        );
        return payload;
      });
    }

    return runner.run(options, (app, block) async {
      _requireProtocol(app, 7, 'showing who is signed in');
      final Map<String, Object?> payload = _map(
        await app.call('auth.show', {'session': ?session}),
      );
      renderAuth(block, payload, session: session);
      return payload;
    });
  }
}

/// Adds the signed-in sessions of an `auth.show` [payload] to [block].
void renderAuth(
  LiveBlock block,
  Map<String, Object?> payload, {
  String? session,
}) {
  final Object? key = payload['key'];
  if (key == null) {
    block.note(
      'No auth key is set. Pass authKey to nylo.configure(...) in your '
      'AppProvider.',
    );
    return;
  }

  final Object? sessions = payload['sessions'];
  final List<Map<String, Object?>> found = [
    if (sessions is List)
      for (final Object? entry in sessions)
        if (entry is Map) _map(entry),
  ];
  if (found.isEmpty) {
    block.note(
      session == null
          ? 'Nobody is signed in (auth key $key)'
          : 'Nobody is signed in to the $session session',
    );
    return;
  }

  for (final Map<String, Object?> entry in found) {
    block
      ..heading('${entry['session']}')
      ..json(entry['user']);
  }
}

class _LiveLocaleCommand extends _LiveBuiltInCommand {
  _LiveLocaleCommand(super.arguments);

  @override
  String get example => 'live:run locale es';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String language = requirePositional(
      result,
      0,
      'A language code is required.',
    );
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('locale.set', {'language': language}),
      );
      block.success('Locale set to ${payload['locale'] ?? language}');
      return payload;
    });
  }
}

class _LiveThemeCommand extends _LiveBuiltInCommand {
  _LiveThemeCommand(super.arguments);

  @override
  String get example => 'live:run theme dark_theme';

  @override
  void options(CommandBuilder command) {
    command.addFlag('remember', help: 'Keep the theme after the app restarts.');
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String id = requirePositional(result, 0, 'A theme id is required.');
    final bool remember = result.getBool('remember') ?? false;
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('theme.set', {'id': id, if (remember) 'remember': true}),
      );
      block.success('Theme set to ${payload['theme'] ?? id}');
      return payload;
    });
  }
}

class _LiveStateCommand extends _LiveBuiltInCommand {
  _LiveStateCommand(super.arguments);

  @override
  String get example => 'live:run state HomePage --data \'{"count": 2}\'';

  @override
  void options(CommandBuilder command) {
    command.addOption('data', help: 'The data to send (JSON or text).');
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String state = requirePositional(
      result,
      0,
      'A state name is required.',
    );
    final String? dataText = result.getString('data');
    final Object? data = dataText == null ? null : _jsonOrString(dataText);
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('state.update', {
          'state': state,
          if (dataText != null) 'data': data,
        }),
      );
      block.success('Updated $state');
      return payload;
    });
  }
}

class _LiveEventCommand extends _LiveBuiltInCommand {
  _LiveEventCommand(super.arguments);

  @override
  String get example =>
      'live:run event LogoutEvent --data \'{"reason": "test"}\'';

  @override
  void options(CommandBuilder command) {
    command.addOption('data', help: 'The event data as a JSON object.');
    command.addFlag(
      'broadcast',
      help: 'Broadcast the event to every listener.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final String event = requirePositional(
      result,
      0,
      'An event class name is required.',
    );
    final String? dataText = result.getString('data');
    final Object? data = dataText == null
        ? null
        : _decodeJsonArgument('--data', dataText);
    if (data != null && data is! Map) {
      abort('--data must be a JSON object.', 64);
    }
    final bool broadcast = result.getBool('broadcast') ?? false;

    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('event.fire', {
          'event': event,
          'data': ?data,
          if (broadcast) 'broadcast': true,
        }),
      );
      block.success('Fired ${payload['event'] ?? event}');
      return payload;
    });
  }
}

class _LiveToastCommand extends _LiveBuiltInCommand {
  _LiveToastCommand(super.arguments);

  @override
  String get example => 'live:run toast "Item saved" --title Success';

  @override
  void options(CommandBuilder command) {
    command.addOption('title', help: 'The toast title.');
    command.addOption(
      'style',
      help: 'A toast style id registered in your app, e.g. success.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    if (result.rest.isEmpty) {
      abort(
        'A message is required, e.g. metro $example\n\n'
        'Usage:\n${builder(CommandBuilder()).usage}',
        64,
      );
    }
    final String description = result.rest.join(' ');
    final String? title = result.getString('title');
    final String? style = result.getString('style');
    return runner.run(options, (app, block) async {
      final Map<String, Object?> payload = _map(
        await app.call('toast.show', {
          'description': description,
          'title': ?title,
          'style': ?style,
        }),
      );
      block.success('Toast shown');
      return payload;
    });
  }
}

// ---------------------------------------------------------------------------
// Seed
// ---------------------------------------------------------------------------

class _LiveSeedCommand extends _LiveShellOnlyCommand {
  _LiveSeedCommand(super.arguments);

  @override
  String get example => 'seed demo_user';

  @override
  void options(CommandBuilder command) {
    command.addOption(
      'as',
      help:
          'Loading a file: record it under this name, for seed:rollback. '
          'Defaults to the file name.',
    );
    command.addFlag(
      'fresh',
      help:
          'Clear storage and Backpack before seeding. seed:rollback brings '
          'them back.',
    );
    command.addFlag(
      'restart',
      help: 'Hot restart the app afterwards, so it starts up seeded.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final List<String> names = [
      for (final String name in result.rest)
        if (name.trim().isNotEmpty) name.trim(),
    ];
    final bool fresh = result.getBool('fresh') ?? false;
    final bool restart = result.getBool('restart') ?? false;
    final String? asName = result.getString('as');

    if (names.isEmpty) {
      if (fresh || restart || asName != null) {
        abort('Name the seeders to run, e.g. seed demo_user', 64);
      }
      final List<String> registered = runner.registered(registeredSeeders);
      return runner.run(options, (app, block) async {
        _requireSeeders(app);
        final Object? payload = await app.call('seeders.list');
        renderSeederList(
          block,
          app.device,
          payload,
          registered: registered,
          restart: runner.restartCommand,
          seed: runner.commandName('seed'),
          rollback: runner.commandName('seed:rollback'),
        );
        return payload;
      });
    }

    // A snapshot from `export --to` is sent over as it is; a seeder is
    // already in the app and runs by name.
    final String? source = _snapshotSource(names.first, runner);
    if (source != null) {
      if (names.length > 1) {
        abort(
          'A snapshot loads on its own, e.g. '
          '${runner.commandName('seed')} ${names.first}',
          64,
        );
      }
      return _loadSnapshot(
        runner,
        options,
        source,
        typed: names.first,
        asName: asName,
        fresh: fresh,
        restart: restart,
      );
    }

    // A path or a .json names a file and nothing else, so say it's missing
    // rather than sending it to the app as a seeder name.
    final String first = names.first;
    if (first.toLowerCase().endsWith('.json') ||
        first.contains('/') ||
        first.contains(r'\')) {
      abort(
        'Couldn\'t find a snapshot file called "$first". Write one with '
        '${runner.commandName('export')} --to $first',
        64,
      );
    }
    if (asName != null) {
      abort('--as only works when loading a snapshot file.', 64);
    }
    return _runSeeders(
      runner,
      options,
      names,
      direction: 'up',
      fresh: fresh,
      restart: restart,
    );
  }

  /// The snapshot text [name] points at - inline JSON, or a file - or null
  /// when it names a seeder instead.
  ///
  /// A registered seeder always wins, so a project with both a `demo_user`
  /// seeder and `snapshots/demo_user.json` runs the seeder.
  String? _snapshotSource(String name, LiveRunner runner) {
    final String trimmed = name.trimLeft();
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) return name;
    if (runner.registered(registeredSeeders).contains(name)) return null;
    final File? file = findSnapshotFile(name, root: runner.root);
    return file?.readAsStringSync();
  }
}

/// Sends a snapshot [source] to the app as a recorded run, the way a seeder
/// is recorded, so `seed:rollback` undoes it.
///
/// [typed] is what the developer wrote, used in messages and to name the run.
Future<int> _loadSnapshot(
  LiveRunner runner,
  LiveOptions options,
  String source, {
  required String typed,
  String? asName,
  bool fresh = false,
  bool restart = false,
}) async {
  final bool inline =
      typed.trimLeft().startsWith('{') || typed.trimLeft().startsWith('[');
  final String? fileName = inline
      ? null
      : findSnapshotFile(typed, root: runner.root)?.uri.pathSegments.last;

  final LiveSnapshot snapshot;
  try {
    snapshot = LiveSnapshot.decode(source);
  } on FormatException catch (e) {
    runner.output.error('${fileName ?? 'The snapshot'} ${e.message}.');
    return 64;
  }

  final String? name = asName != null
      ? seederNameFrom(asName)
      : fileName != null
      ? snapshotNameFor(fileName)
      : 'snapshot';
  if (name == null) {
    runner.output.error(
      '"$asName" can\'t be a seeder name. Use letters, numbers and '
      'underscores, e.g. demo_user.',
    );
    return 64;
  }
  if (snapshot.isEmpty) {
    runner.output.error(
      '${fileName ?? 'The snapshot'} holds no storage or Backpack values.',
    );
    return 64;
  }

  return runner.run(options, (app, block) async {
    _requireSnapshots(app);
    final Object? payload = await app.call('snapshot.import', {
      'name': name,
      'snapshot': snapshot.toImportJson(),
      'source': ?fileName,
      if (fresh) 'fresh': true,
    }, LiveRunner.commandTimeout);
    final String? failure = renderSeedRuns(
      block,
      payload,
      rollback: runner.commandName('seed:rollback'),
      verbs: (running: 'Loading', done: 'Loaded'),
    );
    if (failure != null) throw LiveReportedFailure(failure, payload);
    if (restart) {
      final Duration took = await app.restart();
      block.success('Hot restarted in ${took.inMilliseconds}ms');
    }
    return payload;
  });
}

class _LiveSeedRollbackCommand extends _LiveShellOnlyCommand {
  _LiveSeedRollbackCommand(super.arguments);

  @override
  String get example => 'seed:rollback demo_user';

  @override
  void options(CommandBuilder command) {
    command.addFlag(
      'restart',
      help: 'Hot restart the app afterwards, so it starts up without the data.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final List<String> names = [
      for (final String name in result.rest)
        if (name.trim().isNotEmpty) name.trim(),
    ];
    if (names.isEmpty) {
      abort('Name the seeders to roll back, e.g. seed:rollback demo_user', 64);
    }
    return _runSeeders(
      runner,
      options,
      names,
      direction: 'down',
      restart: result.getBool('restart') ?? false,
    );
  }
}

/// Runs the seeders [names] `up` or `down` on [runner]'s apps, then hot
/// restarts them when [restart].
Future<int> _runSeeders(
  LiveRunner runner,
  LiveOptions options,
  List<String> names, {
  required String direction,
  bool fresh = false,
  bool restart = false,
}) {
  return runner.run(options, (app, block) async {
    _requireSeeders(app);
    final Object? payload = await app.call('seeders.run', {
      'names': names,
      'direction': direction,
      if (fresh) 'fresh': true,
    }, LiveRunner.commandTimeout);
    final String? failure = renderSeedRuns(
      block,
      payload,
      rollback: runner.commandName('seed:rollback'),
    );
    if (failure != null) throw LiveReportedFailure(failure, payload);
    if (restart) {
      final Duration took = await app.restart();
      block.success('Hot restarted in ${took.inMilliseconds}ms');
    }
    return payload;
  });
}

void _requireSeeders(LiveApp app) {
  if (!app.status.containsKey('seeders')) {
    throw LiveCommandException(
      'This app\'s Nylo version doesn\'t support seeders yet. Update '
      'nylo_framework, then restart the app.',
    );
  }
}

/// Adds each run in a `seeders.run` [payload] to [block]: its changes, its
/// messages and how it ended. After seeding, it ends with how to undo it
/// with [rollback].
///
/// [verbs] name what an `up` run did: `Seeding` and `Seeded` for seeders,
/// `Importing` and `Imported` for snapshots.
///
/// Returns why a run failed, or null when every run succeeded.
String? renderSeedRuns(
  LiveBlock block,
  Object? payload, {
  String rollback = 'seed:rollback',
  ({String running, String done}) verbs = (running: 'Seeding', done: 'Seeded'),
}) {
  final Object? runs = payload is Map ? payload['runs'] : null;
  if (runs is! List || runs.isEmpty) {
    block.note('Nothing ran');
    return null;
  }

  String? failure;
  final List<String> seeded = [];
  for (final Object? run in runs) {
    if (run is! Map) continue;
    final String name = '${run['name']}';
    final bool down = run['direction'] == 'down';
    final List<Map<Object?, Object?>> log = [
      if (run['log'] case final List entries)
        for (final Object? entry in entries)
          if (entry is Map) entry,
    ];
    final Iterable<Map<Object?, Object?>> changes = log.where(
      (entry) => entry['level'] == 'change',
    );
    final int storeWidth = changes.fold(
      0,
      (width, entry) => max(width, '${entry['store']}'.length),
    );
    final int keyWidth = changes.fold(
      0,
      (width, entry) => max(width, '${entry['key']}'.length),
    );

    block.plain(down ? 'Rolling back $name' : '${verbs.running} $name');
    for (final Map<Object?, Object?> entry in log) {
      final String message = '${entry['message'] ?? ''}';
      switch (entry['level']) {
        case 'change':
          final String change = '${entry['change']}';
          final (String symbol, LiveTone tone) = switch (change) {
            'added' => ('+', LiveTone.success),
            'removed' => ('-', LiveTone.failure),
            _ => ('~', LiveTone.warning),
          };
          block.add(
            '  $symbol ${'${entry['store']}'.padRight(storeWidth + 2)}'
            '${'${entry['key']}'.padRight(keyWidth + 2)}'
            '${change == 'restored' ? 'put back' : change}',
            tone,
          );
        case 'success':
          block.add('  ✓ $message', LiveTone.success);
        case 'error':
          block.add('  ✗ $message', LiveTone.failure);
        case 'warning':
          block.add('  ! $message', LiveTone.warning);
        default:
          block.plain('  $message');
      }
    }

    if (run['failed'] == true) {
      failure = '$name failed: ${run['error'] ?? 'unknown error'}';
      block.failure('$name failed');
    } else {
      if (!down) seeded.add(name);
      block.success(
        '${down ? 'Rolled back' : verbs.done} $name in ${run['ms'] ?? 0}ms',
      );
    }
  }
  if (seeded.isNotEmpty && failure == null) {
    block.note('Undo with $rollback ${seeded.join(' ')}');
  }
  return failure;
}

/// Adds the seeders in a `seeders.list` [payload] to [block].
///
/// Seeders in [registered] (from `lib/bootstrap/seeders.dart`) that the app
/// didn't list were usually added after it started, so [block] ends by
/// saying to hot restart with [restart]. [seed] and [rollback] are how to run
/// and undo a seeder from where the list was shown.
void renderSeederList(
  LiveBlock block,
  String device,
  Object? payload, {
  List<String> registered = const [],
  String restart = 'restart',
  String seed = 'seed',
  String rollback = 'seed:rollback',
}) {
  final Object? list = payload is Map ? payload['seeders'] : null;
  final List<Map<Object?, Object?>> seeders = [
    if (list is List)
      for (final Object? seeder in list)
        if (seeder is Map) seeder,
  ];
  final List<String> notLoaded = _notLoaded(registered, [
    for (final Map<Object?, Object?> seeder in seeders)
      if (seeder['registered'] != false) '${seeder['name']}',
  ]);
  if (seeders.isEmpty) {
    if (notLoaded.isEmpty) {
      block.note(
        'This app has no seeders yet. Create one with: '
        'metro make:seeder demo_user',
      );
    }
    _warnNotLoaded(block, notLoaded, restart);
    return;
  }
  block.heading('Seeders on $device:');
  block.table(
    ['NAME', 'DESCRIPTION', 'STATUS'],
    [
      for (final Map<Object?, Object?> seeder in seeders)
        [
          '${seeder['name']}',
          seeder['source'] != null
              ? '(imported from ${seeder['source']})'
              : seeder['registered'] == false
              ? '(no longer registered)'
              : '${seeder['description'] ?? ''}',
          describeSeededAt(seeder['seededAt']),
        ],
    ],
  );
  block.note('Run one with $seed <name>, and undo it with $rollback <name>');
  _warnNotLoaded(block, notLoaded, restart);
}

/// `seeded 10:42` for a time today, `seeded 12 Sep 10:42` for an earlier
/// day, or `not seeded`.
String describeSeededAt(Object? seededAt, {DateTime? now}) {
  final DateTime? time = seededAt is String
      ? DateTime.tryParse(seededAt)?.toLocal()
      : null;
  if (time == null) return 'not seeded';
  final DateTime today = now ?? DateTime.now();
  final String clock = LiveFormat.clock(time).substring(0, 5);
  if (time.year == today.year &&
      time.month == today.month &&
      time.day == today.day) {
    return 'seeded $clock';
  }
  const List<String> months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  return 'seeded ${time.day} ${months[time.month - 1]} $clock';
}

// ---------------------------------------------------------------------------
// Screenshots
// ---------------------------------------------------------------------------

class _LiveScreenshotCommand extends _LiveBuiltInCommand {
  _LiveScreenshotCommand(super.arguments);

  /// Whether `--store` came without a store, which lists them.
  bool _listStores = false;

  @override
  String get example => 'live:run screenshot --open';

  // `--store` on its own lists the stores, so it's kept aside rather than
  // asking for a value.
  @override
  List<String> prepare(List<String> arguments) {
    final List<String> prepared = [];
    for (int i = 0; i < arguments.length; i++) {
      final String argument = arguments[i];
      final bool bare =
          argument == '--store' &&
          (i + 1 == arguments.length || arguments[i + 1].startsWith('-'));
      if (bare || argument == '--store=') {
        _listStores = true;
      } else {
        prepared.add(argument);
      }
    }
    return prepared;
  }

  @override
  void options(CommandBuilder command) {
    command.addOption(
      'area',
      help: 'Capture only this ScreenshotArea, by its name.',
    );
    command.addOption(
      'scale',
      help:
          'The size relative to the device\'s own, up to 4, e.g. 0.5 for '
          'half.',
    );
    command.addOption(
      'locales',
      help:
          'Capture the screen in each of these locales, e.g. en,es, or all '
          'of the app\'s.',
    );
    command.addOption(
      'themes',
      help:
          'Capture the screen in each of these themes, e.g. light,dark, or '
          'all of the app\'s.',
    );
    command.addOption(
      'out',
      help:
          'Save to this .png, or into this folder (default: screenshots/ in '
          'your project).',
    );
    command.addFlag('open', help: 'Open the screenshot once it\'s saved.');
    command.addFlag('copy', help: 'Copy the screenshot to the clipboard.');
    command.addFlag(
      'native',
      defaultValue: true,
      help:
          'Capture with the iOS Simulator or adb, status bar and keyboard '
          'included (--no-native uses the app\'s own capture).',
    );
    command.addFlag(
      'clean-status-bar',
      help: 'Show 9:41 with full signal and battery in a --native capture.',
    );
    _storeOptions(command, caption: true);
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    if (_listStores) return listLiveStores(runner, options);
    final String? area = result.getString('area')?.trim();
    final double? scale = _scaleOption(result);
    final List<String>? locales = _listOption(result, 'locales', 'en,es');
    final List<String>? themes = _listOption(result, 'themes', 'light,dark');
    // Native is the default, and gives way to the options only the app's
    // own capture has, unless --native was asked for.
    bool native = result.getBool('native') ?? true;
    final bool askedNative = native && result.wasParsed('native');
    final bool cleanStatusBar = result.getBool('clean-status-bar') ?? false;
    final String? store = result.getString('store')?.trim();
    final bool frame = result.getBool('frame') ?? false;
    final String? caption = result.getString('caption');
    final String? background = _backgroundOption(result);
    _requireFrame(
      frame,
      store: store,
      caption: caption,
      background: background,
    );
    if (store != null && scale != null) {
      abort('--store sets the size, so leave out --scale.', 64);
    }
    final String? out = result.getString('out')?.trim();
    if (out != null) {
      if (out.isEmpty) {
        abort('Name the file after --out, e.g. --out home.png', 64);
      }
      if (!out.toLowerCase().endsWith('.png') &&
          !liveOutIsFolder(out, root: runner.root)) {
        abort(
          '--out saves a .png, or into a folder ending in /, not "$out".',
          64,
        );
      }
    }
    String? alongside;
    if (native) {
      alongside = area != null
          ? '--area'
          : scale != null
          ? '--scale'
          : store != null
          ? '--store'
          : frame
          ? '--frame'
          : null;
      if (alongside != null) {
        if (askedNative) {
          abort(
            '--native captures the whole screen as it is now, so leave out '
            '$alongside.',
            64,
          );
        }
        native = false;
      }
    }
    if (!native && cleanStatusBar) {
      abort(
        alongside != null
            ? '--clean-status-bar goes with the native capture of the whole '
                  'screen, so leave out $alongside.'
            : '--clean-status-bar goes with --native, the capture that shows '
                  'the status bar.',
        64,
      );
    }
    return takeLiveScreenshot(
      runner,
      options,
      area: area == null || area.isEmpty ? null : area,
      pixelRatio: scale,
      locales: locales,
      themes: themes,
      native: native,
      nativeQuietly: !askedNative,
      cleanStatusBar: cleanStatusBar,
      store: store,
      frame: frame,
      caption: caption,
      background: background,
      out: out,
      open: result.getBool('open') ?? false,
      copy: result.getBool('copy') ?? false,
    );
  }
}

/// Adds `--store`, `--frame` and `--background` to [command], and
/// `--caption` when [caption].
void _storeOptions(CommandBuilder command, {bool caption = false}) {
  command.addOption(
    'store',
    help:
        'Draw at an app store\'s screenshot size, e.g. ios-6.9 (--store on '
        'its own lists them).',
  );
  command.addFlag(
    'frame',
    help: 'Draw the screen inside a phone outline, on a background.',
  );
  if (caption) {
    command.addOption(
      'caption',
      help: 'Text above the --frame, or a translation key.',
    );
  }
  command.addOption(
    'background',
    help:
        'The color around the screen, behind a --frame or beside a --store '
        'size of another shape, e.g. "#1B2027".',
  );
}

/// The `--background` of [result] as `#RRGGBB` (or `#AARRGGBB`), or null
/// when it isn't given.
String? _backgroundOption(CommandResult result) {
  final String? text = result.getString('background')?.trim();
  if (text == null) return null;
  final String hex = text.startsWith('#') ? text.substring(1) : text;
  if (!RegExp(r'^([0-9A-Fa-f]{6}|[0-9A-Fa-f]{8})$').hasMatch(hex)) {
    throw _LiveUsageError(
      '--background takes a hex color, e.g. --background "#1B2027"',
      64,
    );
  }
  return '#$hex';
}

/// Stops a `--caption` that came without `--frame`, and a `--background`
/// that came without `--store` or `--frame`.
void _requireFrame(
  bool frame, {
  String? store,
  String? caption,
  String? background,
}) {
  if (frame) return;
  if (caption != null) {
    throw _LiveUsageError(
      '--caption goes with --frame, which draws the phone it sits above.',
      64,
    );
  }
  if (background != null && store == null) {
    throw _LiveUsageError(
      '--background goes with --store or --frame, the captures with room '
      'around the screen.',
      64,
    );
  }
}

/// Lists the app store sizes each of [runner]'s apps can capture at.
Future<int> listLiveStores(LiveRunner runner, LiveOptions options) {
  return runner.run(options, (app, block) async {
    _requireProtocol(app, 13, 'store screenshots');
    renderStoreList(
      block,
      app.status,
      use: runner.runActionName('screenshot --store'),
    );
    return {'stores': app.status['stores']};
  });
}

/// The `--scale` of [result], or null when it isn't given.
double? _scaleOption(CommandResult result) {
  final String? text = result.getString('scale');
  if (text == null) return null;
  final double? scale = double.tryParse(text.trim());
  if (scale == null || scale <= 0 || scale > 4) {
    throw _LiveUsageError(
      '--scale must be a number above 0 and up to 4, e.g. --scale 0.5',
      64,
    );
  }
  return scale;
}

/// The comma-separated values of the option [name] in [result], or null when
/// it isn't given. [example] shows what to type.
List<String>? _listOption(CommandResult result, String name, String example) {
  final String? text = result.getString(name);
  if (text == null) return null;
  final List<String> values = _csv(text);
  if (values.isEmpty) {
    throw _LiveUsageError(
      'Name them after --$name, e.g. --$name $example, or --$name all',
      64,
    );
  }
  return values;
}

/// Saves a PNG of the screen of each of [runner]'s apps, and prints a line
/// for each file with its size and how long the capture took.
///
/// [area] captures one `ScreenshotArea` instead of the whole screen, and
/// [pixelRatio] sizes the PNG relative to the device. [locales] and [themes]
/// capture the screen once in each pair of them, into a folder; see
/// [liveCells]. [out] is the `.png` or folder to save in, relative to the
/// project; see [liveScreenshotPath] and [liveCellScreenshotPaths].
///
/// [store] draws the capture at that app store's size (see [liveStore]), and
/// adds it to the file names, with [background] beside a screen of another
/// shape. [frame] draws the screen in a phone outline on [background], with
/// [caption] above it.
///
/// With [native], the iOS Simulator or adb captures the whole screen, with a
/// clean status bar when [cleanStatusBar]; with [locales] or [themes] the
/// app switches to each in turn, and back afterwards. Any other device gets
/// the app's own capture and a note. With [nativeQuietly], as when native is
/// the default rather than asked for, a device Metro can't capture gets the
/// app's own capture without the note. With [open] the file (or folder)
/// opens in the system's viewer, and with [copy] the first file is copied to
/// the clipboard. Programs run through [processes]. [now] is the time in the
/// file name.
///
/// Returns `0` when every app was captured, `1` when one wasn't.
Future<int> takeLiveScreenshot(
  LiveRunner runner,
  LiveOptions options, {
  String? area,
  double? pixelRatio,
  List<String>? locales,
  List<String>? themes,
  bool native = false,
  bool nativeQuietly = false,
  bool cleanStatusBar = false,
  String? store,
  bool frame = false,
  String? caption,
  String? background,
  String? out,
  bool open = false,
  bool copy = false,
  LiveProcesses processes = const LiveProcesses(),
  DateTime Function() now = DateTime.now,
  String? os,
}) {
  final Map<String, Object?> drawn = {
    'store': ?store,
    if (frame) 'frame': true,
    if (frame) 'caption': ?caption,
    'background': ?background,
  };
  final String suffix = store == null ? '' : '-$store';
  List<LiveApp> targets = const [];
  return runner.run(options, (app, block) async {
    Future<void> openAndCopy(String opened, String copied) async {
      if (open) {
        await _runFor(block, 'open', processes, () {
          return liveOpenProgram(opened, os: os, processes: processes);
        });
      }
      if (copy) {
        final bool done = await _runFor(block, 'copy', processes, () {
          return liveCopyProgram(copied, os: os, processes: processes);
        });
        if (done) block.note('Copied to the clipboard');
      }
    }

    if (native) {
      LiveRecorder? recorder;
      try {
        recorder = await findLiveRecorder(
          app,
          projectRoot: runner.root,
          processes: processes,
        );
      } on LiveCommandException catch (e) {
        if (!nativeQuietly) {
          if (e is! LiveDeviceUnsupported) rethrow;
          block.note(
            '--native captures the iOS Simulator and Android devices, so this '
            'is the app\'s own capture of ${app.device}.',
          );
        }
      }
      if (recorder != null && (locales != null || themes != null)) {
        _requireProtocol(app, 12, 'screenshots in other locales and themes');
        final List<LiveCell> cells = liveCells(
          app.status,
          locales: locales,
          themes: themes,
        );
        final List<String> paths = liveCellScreenshotPaths(
          root: runner.root,
          device: app.device,
          mode: '${app.status['mode'] ?? 'debug'}',
          at: now(),
          cells: cells,
          requested: out,
          several: targets.length > 1,
          suffix: '-native',
        );
        // Made straight away, so apps saving at once get their own folder.
        final Directory folder = File(paths.first).parent
          ..createSync(recursive: true);
        final List<Map<String, Object?>> files =
            await _takeNativeCellScreenshots(
              runner,
              app,
              block,
              recorder,
              cells: cells,
              paths: paths,
              cleanStatusBar: cleanStatusBar,
              processes: processes,
            );
        renderScreenshotFolders(block, [
          for (final String path in paths) liveRelativePath(path, runner.root),
        ]);
        await openAndCopy(folder.path, paths.first);
        return {'folder': folder.path, 'files': files};
      }
      if (recorder != null) {
        final Map<String, Object?> saved = await _takeNativeScreenshot(
          runner,
          app,
          block,
          recorder,
          cleanStatusBar: cleanStatusBar,
          out: out,
          several: targets.length > 1,
          at: now(),
          processes: processes,
        );
        await openAndCopy('${saved['file']}', '${saved['file']}');
        return saved;
      }
    }

    if (drawn.isNotEmpty) {
      _requireProtocol(app, 13, 'store screenshots and frames');
      if (store != null) liveStore(app.status, store);
    }

    if (locales != null || themes != null) {
      _requireProtocol(app, 12, 'screenshots in other locales and themes');
      final List<LiveCell> cells = liveCells(
        app.status,
        locales: locales,
        themes: themes,
      );
      final List<String> paths = liveCellScreenshotPaths(
        root: runner.root,
        device: app.device,
        mode: '${app.status['mode'] ?? 'debug'}',
        at: now(),
        cells: cells,
        requested: out,
        several: targets.length > 1,
        suffix: suffix,
      );
      // Made straight away, so apps saving at once get their own folder.
      final Directory folder = File(paths.first).parent
        ..createSync(recursive: true);
      final List<Map<String, Object?>> files = [];
      for (int i = 0; i < cells.length; i++) {
        files.add({
          ...await _captureInApp(
            runner,
            app,
            block,
            paths[i],
            area: area,
            pixelRatio: pixelRatio,
            cell: cells[i],
            drawn: drawn,
          ),
          'locale': ?cells[i].locale,
          'theme': ?cells[i].theme,
        });
      }
      renderScreenshotFolders(block, [
        for (final String path in paths) liveRelativePath(path, runner.root),
      ]);
      await openAndCopy(folder.path, paths.first);
      return {'folder': folder.path, 'files': files};
    }

    _requireProtocol(app, 11, 'screenshots');
    final Map<String, Object?> saved = await _captureInApp(
      runner,
      app,
      block,
      null,
      area: area,
      pixelRatio: pixelRatio,
      drawn: drawn,
      name: (String mode) => liveScreenshotPath(
        root: runner.root,
        device: app.device,
        mode: mode,
        at: now(),
        requested: out,
        several: targets.length > 1,
        suffix: suffix,
      ),
    );
    await openAndCopy('${saved['file']}', '${saved['file']}');
    return saved;
  }, onTargets: (List<LiveApp> apps) => targets = apps);
}

/// Captures [app]'s screen with `screenshot.capture`, in [cell] when it's
/// given and drawn the way [drawn] asks (`store`, `frame`, `caption`,
/// `background`), saves it to [path] (or where [name] puts a capture in its
/// mode), and adds its line to [block].
Future<Map<String, Object?>> _captureInApp(
  LiveRunner runner,
  LiveApp app,
  LiveBlock block,
  String? path, {
  String? area,
  double? pixelRatio,
  LiveCell? cell,
  Map<String, Object?> drawn = const {},
  String Function(String mode)? name,
}) async {
  final Stopwatch took = Stopwatch()..start();
  final Map<String, Object?> payload = _map(
    await app.call('screenshot.capture', {
      'area': ?area,
      'pixelRatio': ?pixelRatio,
      'locale': ?cell?.locale,
      'theme': ?cell?.theme,
      ...drawn,
    }, LiveRunner.commandTimeout),
  );
  took.stop();
  final List<int> bytes = liveScreenshotBytes(payload);

  // Named and written in one go, so apps saving at once get their own file.
  final String saved =
      path ?? name!('${payload['mode'] ?? app.status['mode'] ?? 'debug'}');
  final File file = File(saved);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(bytes);

  block.success(
    '${liveRelativePath(saved, runner.root)}  '
    '${payload['width']}×${payload['height']} · '
    '${_describeSize(bytes.length)} · '
    '${describePlaybookTime(took.elapsedMilliseconds)}',
  );
  return {
    'file': saved,
    'width': payload['width'],
    'height': payload['height'],
    'bytes': bytes.length,
    'ms': took.elapsedMilliseconds,
    'area': ?area,
    'store': ?drawn['store'],
    'route': payload['route'],
    'locale': payload['locale'],
    'theme': payload['theme'],
    'mode': payload['mode'],
  };
}

/// Captures the screen of the device [app] runs on with [recorder], saves
/// it to [saveTo] (or a path named from [out]), and adds its line to
/// [block].
Future<Map<String, Object?>> _takeNativeScreenshot(
  LiveRunner runner,
  LiveApp app,
  LiveBlock block,
  LiveRecorder recorder, {
  required bool cleanStatusBar,
  String? saveTo,
  String? out,
  bool several = false,
  DateTime? at,
  required LiveProcesses processes,
}) async {
  final String path =
      saveTo ??
      liveScreenshotPath(
        root: runner.root,
        device: app.device,
        mode: '${app.status['mode'] ?? 'debug'}',
        at: at ?? DateTime.now(),
        requested: out,
        several: several,
        suffix: '-native',
      );
  // Kept until the capture replaces it, so apps saving at once get their
  // own file.
  final File file = File(path);
  file.parent.createSync(recursive: true);
  file.writeAsBytesSync(const []);

  final Stopwatch took = Stopwatch()..start();
  Future<void> Function()? restoreStatusBar;
  try {
    if (cleanStatusBar) {
      restoreStatusBar = await recorder.cleanStatusBar();
      // Give the device a moment to draw it.
      await processes.delay(const Duration(milliseconds: 500));
    }
    final Future<void> Function() restoreScreenPolicy = await _liftScreenPolicy(
      app,
      processes,
    );
    try {
      await recorder.screenshot(path);
    } finally {
      await restoreScreenPolicy();
    }
  } catch (_) {
    if (file.existsSync() && file.lengthSync() == 0) file.deleteSync();
    rethrow;
  } finally {
    try {
      await restoreStatusBar?.call();
    } catch (_) {
      block.warning('Couldn\'t put the status bar back.');
    }
  }
  took.stop();

  final List<int> bytes = file.readAsBytesSync();
  final ({int width, int height})? size = livePngSize(bytes);
  block.success(
    '${liveRelativePath(path, runner.root)}  '
    '${size == null ? '' : '${size.width}×${size.height} · '}'
    '${_describeSize(bytes.length)} · '
    '${describePlaybookTime(took.elapsedMilliseconds)}',
  );
  return {
    'file': path,
    'width': ?size?.width,
    'height': ?size?.height,
    'bytes': bytes.length,
    'ms': took.elapsedMilliseconds,
    'native': true,
    'mode': app.status['mode'],
  };
}

/// Captures the screen of the device [app] runs on with [recorder] in each
/// of [cells], saving them to [paths]. The app's locale and theme are
/// switched for each, and put back afterwards.
Future<List<Map<String, Object?>>> _takeNativeCellScreenshots(
  LiveRunner runner,
  LiveApp app,
  LiveBlock block,
  LiveRecorder recorder, {
  required List<LiveCell> cells,
  required List<String> paths,
  required bool cleanStatusBar,
  required LiveProcesses processes,
}) async {
  final Map<String, Object?> before = _map(await app.call('status'));
  final List<Map<String, Object?>> files = [];
  bool switchedLocale = false;
  bool switchedTheme = false;
  Future<void> Function()? restoreStatusBar;
  try {
    if (cleanStatusBar) restoreStatusBar = await recorder.cleanStatusBar();
    for (int i = 0; i < cells.length; i++) {
      final LiveCell cell = cells[i];
      if (cell.locale != null) {
        switchedLocale = true;
        await app.call('locale.set', {
          'language': cell.locale,
        }, LiveRunner.commandTimeout);
      }
      if (cell.theme != null) {
        switchedTheme = true;
        await app.call('theme.set', {
          'id': cell.theme,
          'save': false,
        }, LiveRunner.commandTimeout);
      }
      // Give the app a moment to draw it.
      await processes.delay(const Duration(milliseconds: 500));
      files.add({
        ...await _takeNativeScreenshot(
          runner,
          app,
          block,
          recorder,
          cleanStatusBar: false,
          saveTo: paths[i],
          processes: processes,
        ),
        'locale': ?cell.locale,
        'theme': ?cell.theme,
      });
    }
  } finally {
    final List<String> restored = [];
    try {
      if (switchedLocale && before['locale'] is String) {
        await app.call('locale.set', {
          'language': before['locale'],
        }, LiveRunner.commandTimeout);
        restored.add('locale ${before['locale']}');
      }
      if (switchedTheme && before['theme'] is String) {
        await app.call('theme.set', {
          'id': before['theme'],
          'save': false,
        }, LiveRunner.commandTimeout);
        restored.add('theme ${before['theme']}');
      }
    } catch (e) {
      block.warning(
        'Couldn\'t put the app\'s locale and theme back '
        '(${describeLiveError(e)}).',
      );
    }
    if (restored.isNotEmpty) block.note('Restored ${restored.join(' and ')}.');
    try {
      await restoreStatusBar?.call();
    } catch (_) {
      block.warning('Couldn\'t put the status bar back.');
    }
  }
  return files;
}

/// Runs the program [program] gives to [verb] a screenshot, adding a
/// warning to [block] when it can't. Returns whether it ran.
Future<bool> _runFor(
  LiveBlock block,
  String verb,
  LiveProcesses processes,
  LiveProgram Function() program,
) async {
  try {
    final LiveProgram run = program();
    final ProcessResult result = await processes.run(
      run.executable,
      run.arguments,
    );
    if (result.exitCode == 0) return true;
    final String reason = '${result.stderr}'.trim().split('\n').last;
    block.warning(
      'Couldn\'t $verb the screenshot${reason.isEmpty ? '' : ' ($reason)'}',
    );
  } on LiveCommandException catch (e) {
    block.warning(e.message);
  } on ProcessException catch (e) {
    block.warning('Couldn\'t $verb the screenshot (${e.message})');
  }
  return false;
}

// ---------------------------------------------------------------------------
// Playbooks
// ---------------------------------------------------------------------------

/// The paces `--speed` accepts, slowest last.
const List<String> playbookSpeeds = ['instant', 'fast', 'natural', 'slow'];

class _LivePlaybookCommand extends _LiveBuiltInCommand {
  _LivePlaybookCommand(super.arguments);

  /// The file given with `--record=<file>`.
  String? _recordTo;

  /// The mode given with `--screenshots=<mode>`, or `off` for
  /// `--no-screenshots`.
  String? _screenshots;

  @override
  String get example => 'live:run playbook sign_up_to_dashboard --speed fast';

  // `--record` and `--screenshots` are flags, so `--record=demo.mp4` and
  // `--screenshots=all` are turned into the flag and the value is kept aside.
  @override
  List<String> prepare(List<String> arguments) {
    final List<String> prepared = [];
    bool options = true;
    for (final String argument in arguments) {
      if (argument == '--') options = false;
      if (options && argument.startsWith('--record=')) {
        final String file = argument.substring('--record='.length).trim();
        if (file.isEmpty) {
          abort('Name the file after --record=, e.g. --record=demo.mp4', 64);
        }
        _recordTo = file;
        prepared.add('--record');
      } else if (options && argument.startsWith('--screenshots=')) {
        final String mode = argument.substring('--screenshots='.length).trim();
        if (!liveScreenshotModes.contains(mode)) {
          abort(
            '--screenshots= takes all, auto, marked, failures or off, not '
            '"$mode".',
            64,
          );
        }
        _screenshots = mode;
        prepared.add('--screenshots');
      } else if (options && argument == '--no-screenshots') {
        _screenshots = 'off';
      } else {
        prepared.add(argument);
      }
    }
    return prepared;
  }

  @override
  void options(CommandBuilder command) {
    command.addFlag('list', help: 'List the playbooks instead of playing one.');
    command.addOption(
      'speed',
      help: 'Play at this pace instead of each playbook\'s own.',
      allowed: playbookSpeeds,
    );
    command.addOption(
      'data',
      help: 'A JSON object every playbook reads in data, over its defaults.',
    );
    command.addFlag(
      'overlay',
      defaultValue: true,
      help:
          'Draw the countdown, and the finger and captions of playbooks that '
          'show them (--no-overlay hides them all).',
    );
    command.addFlag(
      'loop',
      help: 'Play the playbooks again and again until Ctrl+C.',
    );
    command.addFlag(
      'record',
      help:
          'Save a video of the run in build/playbooks. Pick the file with '
          '--record=demo.mp4 (or .gif). Needs ffmpeg.',
    );
    command.addFlag(
      'captions',
      defaultValue: true,
      help:
          'Save the steps as captions and chapters of a recording '
          '(--no-captions leaves them out).',
    );
    command.addFlag(
      'clean-status-bar',
      help:
          'Show 9:41 with full signal and battery while the playbooks play, '
          'for recordings and native screenshots.',
    );
    command.addOption(
      'countdown',
      help: 'Count down this many seconds on screen before the first step.',
    );
    command.addFlag(
      'screenshots',
      help:
          'Save every step\'s screen as well, for a playbook without '
          'screenshot() steps (--screenshots=all for every playbook). '
          'screenshot() steps are always saved in screenshots/<playbook>, and '
          'a failing step\'s screen in build/playbooks/failures; '
          '--screenshots=off turns that off.',
    );
    command.addOption(
      'scale',
      help:
          'The size of screenshots relative to the device\'s own, up to 4, '
          'e.g. 0.5 for half.',
    );
    command.addOption(
      'locales',
      help:
          'Play once in each of these locales, e.g. en,es, or all of the '
          'app\'s. The app\'s locale is put back afterwards.',
    );
    command.addOption(
      'themes',
      help:
          'Play once in each of these themes (in each locale), e.g. '
          'light,dark, or all of the app\'s. The theme is put back '
          'afterwards.',
    );
    _storeOptions(command);
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    final List<String> names = [
      for (final String name in result.rest)
        if (name.trim().isNotEmpty) name.trim(),
    ];
    final String? speed = result.getString('speed');
    final String? dataText = result.getString('data');
    final bool overlay = result.getBool('overlay') ?? true;
    final bool loop = result.getBool('loop') ?? false;
    final bool record = result.getBool('record') ?? false;
    final bool captions = result.getBool('captions') ?? true;
    final bool cleanStatusBar = result.getBool('clean-status-bar') ?? false;
    final String? countdownText = result.getString('countdown');
    final int? countdown = countdownText == null
        ? 0
        : int.tryParse(countdownText.trim());
    if (countdown == null || countdown < 0 || countdown > 10) {
      abort('--countdown must be a whole number of seconds from 0 to 10.', 64);
    }
    final String screenshots =
        _screenshots ??
        ((result.getBool('screenshots') ?? false) ? 'auto' : 'marked');
    final double? scale = _scaleOption(result);
    final List<String>? locales = _listOption(result, 'locales', 'en,es');
    final List<String>? themes = _listOption(result, 'themes', 'light,dark');
    final String? store = result.getString('store')?.trim();
    final bool frame = result.getBool('frame') ?? false;
    final String? background = _backgroundOption(result);
    _requireFrame(frame, store: store, background: background);
    final String? drawing = store != null
        ? '--store'
        : frame
        ? '--frame'
        : background != null
        ? '--background'
        : null;
    if (drawing != null &&
        (screenshots == 'off' || screenshots == 'failures')) {
      abort(
        '$drawing goes with screenshots, so leave out '
        '--screenshots=$screenshots.',
        64,
      );
    }
    final String? recordTo = _recordTo;
    if (recordTo != null &&
        !recordTo.toLowerCase().endsWith('.mp4') &&
        !recordTo.toLowerCase().endsWith('.gif')) {
      abort('--record saves an .mp4 or a .gif, not "$recordTo".', 64);
    }

    if (result.getBool('list') ?? false) {
      if (names.isNotEmpty) {
        abort('--list shows every playbook, so leave out the names.', 64);
      }
      return _listPlaybooks(runner, options);
    }
    if (names.isEmpty) {
      if (speed != null ||
          dataText != null ||
          !overlay ||
          loop ||
          record ||
          cleanStatusBar ||
          countdown > 0 ||
          screenshots != 'marked' ||
          scale != null ||
          drawing != null ||
          locales != null ||
          themes != null) {
        abort(
          'Name the playbooks to play, e.g. '
          '${runner.runActionName('playbook')} sign_up_to_dashboard',
          64,
        );
      }
      return _listPlaybooks(runner, options);
    }

    final Map<String, Object?>? data = dataText == null
        ? null
        : switch (_decodeJsonArgument('--data', dataText)) {
            final Map<String, Object?> map => map,
            final Map map => Map<String, Object?>.from(map),
            _ => throw const FormatException('--data must be a JSON object.'),
          };

    return playLivePlaybooks(
      runner,
      options,
      names,
      speed: speed,
      data: data,
      overlay: overlay,
      loop: loop,
      countdown: countdown,
      cleanStatusBar: cleanStatusBar,
      record: record
          ? LivePlaybookRecording(file: recordTo, captions: captions)
          : null,
      screenshots: screenshots,
      pixelRatio: scale,
      locales: locales,
      themes: themes,
      store: store,
      frame: frame,
      background: background,
    );
  }
}

Future<int> _listPlaybooks(LiveRunner runner, LiveOptions options) {
  final List<String> registered = runner.registered(registeredPlaybooks);
  return runner.run(options, (app, block) async {
    _requirePlaybooks(app);
    final Object? payload = await app.call('playbooks.list');
    renderPlaybookList(
      block,
      app.device,
      payload,
      registered: registered,
      restart: runner.restartCommand,
      play: runner.runActionName('playbook'),
    );
    return payload;
  });
}

/// How `--record` saves a playbook run.
class LivePlaybookRecording {
  /// Creates a [LivePlaybookRecording].
  const LivePlaybookRecording({
    this.file,
    this.captions = true,
    this.at,
    this.preRoll = const Duration(milliseconds: 600),
    this.postRoll = const Duration(milliseconds: 800),
  });

  /// The `.mp4` or `.gif` to save, relative to the project, or null for one
  /// in `build/playbooks`.
  final String? file;

  /// Whether an `.mp4` gets the steps as captions and chapters.
  final bool captions;

  /// The time in the file name, or now.
  final DateTime? at;

  /// How long the screen is recorded before the first step.
  final Duration preRoll;

  /// How long the last screen is held once the run ends.
  final Duration postRoll;
}

/// Plays the playbooks [names] back to back on [runner]'s apps, printing each
/// step the moment the app reports it.
///
/// [speed], [data], [overlay], [loop] and [countdown] are sent with
/// `playbooks.run`. The first Ctrl+C asks the app to stop, which skips the
/// remaining steps but still runs `tearDown`, and the output carries on until
/// the app says the run is over, or [stopTimeout] passes. A second Ctrl+C
/// stops waiting.
///
/// With [record], the device's screen is recorded around the run and saved
/// with ffmpeg, even when a playbook fails. [cleanStatusBar] shows 9:41 with
/// full signal and battery while it plays. [processes] runs the recording
/// programs.
///
/// [screenshots] is one of [liveScreenshotModes], `marked` by default, which
/// saves the `screenshot()` steps and failing steps' screens. [pixelRatio]
/// sizes the screenshots relative to the device. Both are sent to apps on
/// protocol 11 and up, and each screenshot is saved as its step arrives; see
/// [PlaybookScreenshotFiles] for where.
///
/// [store] draws step and `screenshot()` screenshots at that app store's
/// size, saved in a folder for it, with [background] beside a screen of
/// another shape, and [frame] draws them in a phone outline on [background].
/// Failure screenshots stay as the screen was.
///
/// [locales] and [themes] play the playbooks once for each pair of them (see
/// [liveCells]), switching the app with `locale.set` and `theme.set` (with
/// `save: false`, so the developer's saved theme stays as it is) before each
/// pass, and switching it back afterwards, however the run ends. With
/// [loop], the passes play again and again; the countdown comes before the
/// first.
///
/// Inside `metro live` the shell hands Ctrl+C over through
/// [LiveRunner.interruptHandler]; otherwise [interrupts] is watched, which
/// defaults to the process's SIGINT.
///
/// When no step of the run reaches Metro within [firstStepTimeout], it stops
/// waiting and fails: the app is playing, but its events aren't arriving, as
/// happens with an app started with `flutter run --no-dds`.
///
/// Returns `0` when every playbook passed, `1` when one failed and `130`
/// when it was stopped.
Future<int> playLivePlaybooks(
  LiveRunner runner,
  LiveOptions options,
  List<String> names, {
  String? speed,
  Map<String, Object?>? data,
  bool overlay = true,
  bool loop = false,
  int countdown = 0,
  bool cleanStatusBar = false,
  LivePlaybookRecording? record,
  String screenshots = 'marked',
  double? pixelRatio,
  List<String>? locales,
  List<String>? themes,
  String? store,
  bool frame = false,
  String? background,
  LiveProcesses processes = const LiveProcesses(),
  Stream<Object?>? interrupts,
  Duration stopTimeout = const Duration(seconds: 5),
  Duration firstStepTimeout = const Duration(seconds: 20),
}) async {
  String? ffmpeg;
  if (record != null) {
    ffmpeg = processes.find('ffmpeg');
    if (ffmpeg == null) {
      const String message =
          'Recording needs ffmpeg to save the video. Install it (e.g. brew '
          'install ffmpeg), then try again.';
      if (options.json) {
        runner.output.json({'error': message});
      } else {
        runner.output.error(message);
      }
      return 1;
    }
  }

  bool interrupted = false;
  final List<void Function()> stoppers = [];
  final List<void Function()> giveUps = [];
  void onInterrupt() {
    if (!interrupted) {
      interrupted = true;
      for (final void Function() stop in List.of(stoppers)) {
        stop();
      }
    } else {
      for (final void Function() giveUp in List.of(giveUps)) {
        giveUp();
      }
    }
  }

  final void Function()? previousHandler = runner.interruptHandler;
  StreamSubscription<Object?>? watching;
  if (runner.session != null && interrupts == null) {
    runner.interruptHandler = onInterrupt;
  } else {
    watching = (interrupts ?? _sigint())?.listen((_) => onInterrupt());
  }

  List<LiveApp> targets = const [];
  try {
    final int code = await runner.stream(options, (app, print) async {
      _requirePlaybooks(app);
      if (countdown > 0) _requireProtocol(app, 10, 'countdowns');
      if (screenshots == 'auto' || screenshots == 'all') {
        _requireProtocol(app, 11, 'playbook screenshots');
      }
      if (store != null || frame) {
        _requireProtocol(app, 13, 'store screenshots and frames');
        if (store != null) liveStore(app.status, store);
      }
      final Object? protocol = app.status['protocol'];
      final bool sendsScreenshots = protocol is num && protocol >= 11;
      final bool matrix = locales != null || themes != null;
      List<LiveCell> cells = const [LiveCell()];
      Map<String, Object?> before = const {};
      if (matrix) {
        _requireProtocol(app, 12, 'playing in several locales and themes');
        before = _map(await app.call('status'));
        cells = liveCells(before, locales: locales, themes: themes);
      }
      final bool capturing = sendsScreenshots && screenshots != 'off';
      LiveRecorder? recorder = record != null || cleanStatusBar
          ? await findLiveRecorder(
              app,
              projectRoot: runner.root,
              processes: processes,
            )
          : null;
      // Apps on protocol 14 hand screenshot() steps to Metro
      // when it can capture the device; otherwise they capture them
      // themselves.
      final bool offersNative = capturing && protocol >= 14;
      if (offersNative) {
        try {
          recorder ??= await findLiveRecorder(
            app,
            projectRoot: runner.root,
            processes: processes,
          );
        } on LiveCommandException {
          // The app takes its own captures and says why.
        }
      }
      final LiveRecorder? nativeRecorder = offersNative ? recorder : null;
      LiveRecording? recording;
      if (record != null) {
        recording = LiveRecording(
          recorder: recorder!,
          ffmpeg: ffmpeg!,
          captions: record.captions,
          output: liveRecordingPath(
            root: runner.root,
            names: names,
            device: app.device,
            at: record.at ?? DateTime.now(),
            requested: record.file,
            several: targets.length > 1,
            deviceId:
                targets.where((LiveApp t) => t.device == app.device).length > 1
                ? recorder.id
                : null,
          ),
        );
      }
      LiveRecordingSaved? saved;
      String? recordingError;

      Future<void> save() async {
        final LiveRecording? running = recording;
        if (running == null || !running.isRecording) return;
        await processes.delay(record!.postRoll);
        print(LiveBlock()..note('Saving the recording'));
        try {
          saved = await running.finish();
          print(_describeRecording(saved!, runner.root));
        } catch (e) {
          recordingError = describeLiveError(e);
          print(LiveBlock()..failure(recordingError!));
        }
      }

      // Native screenshots by their id, as Metro takes them, until their
      // steps arrive.
      final Map<String, Future<String?>> nativeShots = {};
      Directory? nativeFolder;
      final String? deviceFolder = targets.length > 1
          ? _deviceFolder(app, targets)
          : null;
      PlaybookScreenshotFiles? shotFiles;
      final PlaybookScreenshotSaver? shotSaver = capturing
          ? PlaybookScreenshotSaver(
              app,
              onFailed: (PlaybookScreenshotFile file, String reason) => print(
                LiveBlock()..warning('Couldn\'t save ${file.file} ($reason)'),
              ),
              nativeFile: (String id) async => await nativeShots[id],
            )
          : null;

      // Captures the device for a screenshot() step, then lets
      // the app carry on, saying whether it worked.
      void takeNative(Map<String, Object?> event) {
        final Object? id = event['id'];
        if (id is! String) return;
        nativeShots[id] = () async {
          String? file;
          String? error;
          final LiveRecorder? native = nativeRecorder;
          if (native == null) {
            error = 'Metro has no native capture for ${app.device}';
          } else {
            try {
              final Directory folder = nativeFolder ??= (Directory(
                '${runner.root}/build/playbooks/.native',
              )..createSync(recursive: true)).createTempSync();
              file = '${folder.path}/${event['runId']}-$id.png';
              await native.screenshot(file);
            } catch (e) {
              file = null;
              error = describeLiveError(e);
            }
          }
          try {
            await app.call('screenshot.taken', {
              'runId': event['runId'],
              'id': id,
              'ok': error == null,
              'error': ?error,
            }, LiveRunner.commandTimeout);
          } catch (_) {
            // The app gives up waiting and takes its own capture.
          }
          return file;
        }();
      }

      final PlaybookEventRenderer renderer = PlaybookEventRenderer();
      final List<Map<String, Object?>> events = [];
      final List<(Map<String, Object?>, Duration)> early = [];
      Completer<Map<String, Object?>> done = Completer<Map<String, Object?>>();
      final Completer<void> gaveUp = Completer<void>();
      String? runId;

      void handle(Map<String, Object?> event, Duration at) {
        events.add(event);
        recording?.mark(event, at);
        if (event['event'] == 'native') takeNative(event);
        final List<PlaybookScreenshotFile> shots =
            shotFiles?.filesFor(event) ?? const [];
        for (final PlaybookScreenshotFile shot in shots) {
          shotSaver!.collect(shot);
        }
        final LiveBlock block = LiveBlock();
        renderer.render(block, event, shots: shots);
        if (!block.isEmpty) print(block);
        if (event['event'] == 'done' && !done.isCompleted) done.complete(event);
      }

      // Listen before asking for the run, so its first steps aren't missed.
      final StreamSubscription<LiveEvent> subscription = app.events().listen(
        (LiveEvent event) {
          if (event.kind != 'nylo.playbook') return;
          final Duration at = recording?.elapsed ?? Duration.zero;
          if (runId == null) {
            early.add((event.data, at));
          } else if (event.data['runId'] == runId) {
            handle(event.data, at);
          }
        },
        onError: (Object _) {},
        onDone: () {
          if (!done.isCompleted) {
            done.completeError(
              LiveCommandException(
                '${app.device} disconnected before the playbooks finished.',
              ),
            );
          }
        },
      );

      String? stopSent;
      void stopRun() {
        final String? id = runId;
        if (id == null || stopSent == id) return;
        stopSent = id;
        app
            .call('playbooks.stop', {'runId': id})
            .then((_) {}, onError: (Object _) {});
      }

      // Puts the locale and theme back the way they were before the passes.
      bool switched = false;
      Future<void> restore() async {
        if (!switched) return;
        switched = false;
        final List<String> restored = [];
        try {
          if (locales != null && before['locale'] is String) {
            await app.call('locale.set', {
              'language': before['locale'],
            }, LiveRunner.commandTimeout);
            restored.add('locale ${before['locale']}');
          }
          if (themes != null && before['theme'] is String) {
            await app.call('theme.set', {
              'id': before['theme'],
              'save': false,
            }, LiveRunner.commandTimeout);
            restored.add('theme ${before['theme']}');
          }
        } catch (e) {
          print(
            LiveBlock()..warning(
              'Couldn\'t put the app\'s locale and theme back '
              '(${describeLiveError(e)}).',
            ),
          );
        }
        if (restored.isNotEmpty) {
          print(LiveBlock()..note('Restored ${restored.join(' and ')}.'));
        }
      }

      Future<void> Function()? restoreStatusBar;
      Future<void> Function()? restoreScreenPolicy;
      try {
        if (cleanStatusBar) {
          restoreStatusBar = await recorder!.cleanStatusBar();
        }
        if (recording != null) {
          restoreScreenPolicy = await _liftScreenPolicy(app, processes);
          await recording.start();
          print(LiveBlock()..note('Recording ${app.device}'));
          await processes.delay(record!.preRoll);
        }

        void stop() {
          print(LiveBlock()..note('Stopping, Ctrl+C again to stop waiting'));
          stopRun();
          Timer(stopTimeout, () {
            if (!gaveUp.isCompleted) gaveUp.complete();
          });
        }

        stoppers.add(stop);
        giveUps.add(() {
          if (!gaveUp.isCompleted) gaveUp.complete();
        });
        if (interrupted) stop();

        final List<Map<String, Object?>> passes = [];
        Map<String, Object?>? finished;
        bool first = true;
        playing:
        do {
          for (final LiveCell cell in cells) {
            if (!first && (interrupted || gaveUp.isCompleted)) break playing;
            if (!cell.isEmpty) {
              print(LiveBlock()..heading('▸ ${cell.label}'));
              switched = true;
              if (cell.locale != null) {
                await app.call('locale.set', {
                  'language': cell.locale,
                }, LiveRunner.commandTimeout);
              }
              if (cell.theme != null) {
                await app.call('theme.set', {
                  'id': cell.theme,
                  'save': false,
                }, LiveRunner.commandTimeout);
              }
            }
            shotFiles = capturing
                ? PlaybookScreenshotFiles(
                    root: runner.root,
                    device: deviceFolder,
                    cell: cell.isEmpty ? null : cell,
                  )
                : null;
            done = Completer<Map<String, Object?>>();
            runId = null;
            final int seen = events.length;

            await app.eventsReady();
            final Map<String, Object?> started = _map(
              await app.call('playbooks.run', {
                'names': names,
                'speed': ?speed,
                'data': ?data,
                if (!overlay) 'overlay': false,
                // With passes, Metro plays them again itself.
                if (loop && !matrix) 'loop': true,
                if (countdown > 0 && first) 'countdown': countdown,
                if (sendsScreenshots) 'screenshots': screenshots,
                if (sendsScreenshots) 'pixelRatio': ?pixelRatio,
                if (nativeRecorder != null) 'native': true,
                'store': ?store,
                if (frame) 'frame': true,
                'background': ?background,
                if (!cell.isEmpty) 'matrix': cell.toJson(),
              }, LiveRunner.commandTimeout),
            );
            first = false;
            final Object? id = started['runId'];
            if (id is! String) {
              throw LiveCommandException(
                '${app.device} didn\'t say which run it started.',
              );
            }
            runId = id;
            for (final (Map<String, Object?> event, Duration at) in early) {
              if (event['runId'] == id) handle(event, at);
            }
            early.clear();
            if (interrupted) stopRun();

            // The app answers playbooks.run over the VM service, but streams
            // the steps as service events. If none arrive, nothing ever ends
            // the run.
            final Completer<void> silent = Completer<void>();
            final Timer silence = Timer(firstStepTimeout, () {
              if (events.length == seen &&
                  !done.isCompleted &&
                  !silent.isCompleted) {
                silent.complete();
              }
            });

            finished = await Future.any([
              done.future,
              gaveUp.future.then((_) => null),
              silent.future.then((_) => _noStepsArrived),
            ]);
            silence.cancel();
            passes.add({
              'locale': ?cell.locale,
              'theme': ?cell.theme,
              'runId': id,
              'passed': finished?['passed'] == true,
              'stopped': finished == null || finished['stopped'] == true,
            });
            if (finished == null || identical(finished, _noStepsArrived)) {
              break playing;
            }
          }
        } while (matrix && loop && !interrupted && !gaveUp.isCompleted);

        await save();
        if (finished != null && shotSaver != null) {
          await shotSaver.done;
          final LiveBlock saved = LiveBlock();
          renderScreenshotSummary(saved, shotSaver.saved);
          if (!saved.isEmpty) print(saved);
        }
        final bool stopped =
            finished == null ||
            (matrix && interrupted) ||
            passes.any((Map<String, Object?> pass) => pass['stopped'] == true);
        final bool passed =
            !stopped &&
            passes.every((Map<String, Object?> pass) => pass['passed'] == true);
        final Map<String, Object?> result = {
          'runId': runId,
          'passed': passed,
          'stopped': stopped,
          if (matrix) 'passes': passes,
          'reports': [
            for (final Map<String, Object?> event in events)
              if (event['event'] == 'finish' && _depth(event) == 0)
                event['report'],
          ],
          'events': events,
          if (record != null) 'recording': saved?.file,
          if (saved?.captions != null) 'captions': saved?.captions,
          if (shotSaver != null)
            'screenshots': [
              for (final PlaybookScreenshotFile file in shotSaver.saved)
                file.toJson(),
            ],
        };
        if (identical(finished, _noStepsArrived)) {
          stopRun();
          final String message =
              '${app.device} started the playbooks, but no steps reached '
              'Metro in ${firstStepTimeout.inSeconds}s. This happens when the '
              'app was started with --no-dds: run it with a plain flutter run '
              'and try again.';
          print(LiveBlock()..failure(message));
          throw LiveReportedFailure(message, result);
        }
        if (finished == null) {
          print(
            LiveBlock()..warning(
              'Stopped waiting. The app may still finish the playbook.',
            ),
          );
          throw LiveReportedFailure(
            'Stopped waiting for the playbooks',
            result,
          );
        }
        if (!passed) {
          throw LiveReportedFailure(
            stopped ? 'The playbooks were stopped' : 'A playbook failed',
            result,
          );
        }
        if (recordingError != null) {
          throw LiveReportedFailure(recordingError!, result);
        }
        return result;
      } finally {
        await restore();
        await subscription.cancel();
        // The native screenshots that were taken are moved into place by
        // now, so whatever is left is cleared away.
        await Future.wait(nativeShots.values);
        final Directory? folder = nativeFolder;
        if (folder != null) {
          try {
            folder.deleteSync(recursive: true);
            if (folder.parent.listSync().isEmpty) folder.parent.deleteSync();
          } on FileSystemException {
            // A folder left in build/ is harmless.
          }
        }
        // A run that ended early, e.g. the app disconnecting, is still saved.
        try {
          await save();
        } finally {
          // Put the app's screen policy back even if saving fails.
          await restoreScreenPolicy?.call();
        }
        try {
          await restoreStatusBar?.call();
        } catch (_) {
          print(LiveBlock()..warning('Couldn\'t put the status bar back.'));
        }
      }
    }, onTargets: (List<LiveApp> apps) => targets = apps);
    return interrupted ? 130 : code;
  } finally {
    await watching?.cancel();
    if (watching == null) runner.interruptHandler = previousHandler;
  }
}

/// The folder for [app]'s screenshots when several of [targets] play at
/// once: its device name, and its number when another has the same name.
String _deviceFolder(LiveApp app, List<LiveApp> targets) {
  final String name = liveSlug(app.device);
  final bool shared =
      targets.where((LiveApp target) => target.device == app.device).length > 1;
  return shared ? '$name-${targets.indexOf(app) + 1}' : name;
}

/// What [playLivePlaybooks] waits on when no step of a run arrives in time.
const Map<String, Object?> _noStepsArrived = {
  'passed': false,
  'stopped': false,
};

/// The lines saying where a recording was saved.
LiveBlock _describeRecording(LiveRecordingSaved saved, String root) {
  String relative(String path) {
    final String prefix = '$root${Platform.pathSeparator}';
    return path.startsWith(prefix) ? path.substring(prefix.length) : path;
  }

  final LiveBlock block = LiveBlock()
    ..success(
      'Saved ${relative(saved.file)} '
      '(${describePlaybookTime(saved.length.inMilliseconds)})',
    );
  final String? captions = saved.captions;
  if (captions != null) {
    block.note(
      'Step captions in ${relative(captions)} '
      '(${saved.cues} ${saved.cues == 1 ? 'step' : 'steps'})',
    );
  }
  if (saved.limit != null) {
    block.warning(
      'Android\'s screenrecord stops after '
      '${saved.limit!.inMinutes} minutes, so the video ends there. Install '
      'scrcpy to record longer runs.',
    );
  }
  return block;
}

void _requirePlaybooks(LiveApp app) {
  if (!app.status.containsKey('playbooks')) {
    throw LiveCommandException(
      'This app\'s Nylo version doesn\'t support playbooks yet. Update '
      'nylo_framework, then restart the app.',
    );
  }
}

Stream<ProcessSignal>? _sigint() {
  try {
    return ProcessSignal.sigint.watch();
  } catch (_) {
    return null;
  }
}

int _depth(Map<String, Object?> event) => switch (event['depth']) {
  final int depth => depth,
  final num depth => depth.toInt(),
  _ => 0,
};

/// Turns the `nylo.playbook` events of one run into terminal lines, one
/// event at a time, as they arrive.
///
/// Steps print when they end, with their time. A `play()` or `scene()` step
/// prints a header when it begins, and its steps print indented under it.
class PlaybookEventRenderer {
  /// The group steps that have begun and not ended, innermost last, and
  /// whether a failure has been printed inside each.
  final List<({int depth, Object? index, bool failureShown})> _groups = [];

  /// Adds the lines for [event] to [block], which stays empty for events
  /// that print nothing.
  ///
  /// [shots] are the screenshots the step reported: their file names follow
  /// the step, and a failing step's screenshot gets a line under its error.
  /// A `screenshot()` the app took after Metro couldn't gets a line saying
  /// why.
  void render(
    LiveBlock block,
    Map<String, Object?> event, {
    List<PlaybookScreenshotFile> shots = const [],
  }) {
    final int depth = _depth(event);
    final String indent = '  ${'    ' * depth}';
    switch (event['event']) {
      case 'start':
        if (depth != 0) return;
        final Object? loop = event['loop'];
        block.heading(
          'Playbook "${event['name']}" (${event['speed']})'
          '${loop is num && loop > 1 ? ' · run $loop' : ''}',
        );
      case 'begin':
        if (event['group'] != true) return;
        block.plain('$indent▸ ${event['title']}');
        _groups.add((depth: depth, index: event['index'], failureShown: false));
      case 'step':
        _renderStep(block, event, depth, indent, shots);
      case 'finish':
        if (depth != 0) return;
        final String name = 'Playbook "${event['name']}"';
        final String took = describePlaybookTime(event['ms']);
        if (event['stopped'] == true) {
          block.warning('$name stopped after $took');
        } else if (event['passed'] == true) {
          block.success('$name passed in $took');
        } else {
          block.failure('$name failed in $took');
        }
      case 'countdown':
        block.note('Starting in ${event['left']}');
      case 'done':
        final Object? runs = event['runs'];
        if (runs is num && runs > 1) {
          block.note(
            'Played $runs playbooks in ${describePlaybookTime(event['ms'])}',
          );
        }
    }
  }

  void _renderStep(
    LiveBlock block,
    Map<String, Object?> event,
    int depth,
    String indent,
    List<PlaybookScreenshotFile> shots,
  ) {
    final Object? status = event['status'];
    if (event['group'] == true) {
      bool failureShown = false;
      if (_groups.isNotEmpty &&
          _groups.last.depth == depth &&
          _groups.last.index == event['index']) {
        failureShown = _groups.removeLast().failureShown;
      }
      // A group that passed is summed up by its steps; one that failed
      // without saying why inside it gets a line of its own.
      if (status == 'passed' || (status == 'failed' && failureShown)) return;
    }
    final String ms = '${event['ms'] ?? 0}'.padLeft(5);
    final List<String> files = [
      for (final PlaybookScreenshotFile shot in shots)
        if (!shot.isFailure) shot.shown,
    ];
    final String title =
        '${event['title']}${files.isEmpty ? '' : '  → ${files.join(', ')}'}';
    switch (status) {
      case 'passed':
        block.add('$indent✓ ${ms}ms  $title', LiveTone.success);
      case 'skipped':
        block.add('$indent· ${ms}ms  $title  (skipped)', LiveTone.note);
      default:
        block.add('$indent✗ ${ms}ms  $title', LiveTone.failure);
        final Object? error = event['error'];
        if (error != null) {
          block.add(
            '$error'.split('\n').map((line) => '$indent      $line').join('\n'),
            LiveTone.failure,
          );
        }
        for (final PlaybookScreenshotFile shot in shots) {
          if (shot.isFailure) {
            block.add('$indent      Screenshot: ${shot.file}', LiveTone.note);
          }
        }
        final Object? visible = event['visible'];
        if (visible is List && visible.isNotEmpty) {
          final List<String> texts = [
            for (final Object? text in visible.take(10)) '"$text"',
          ];
          block.add(
            '$indent      Visible text: ${texts.join(', ')}'
            '${visible.length > 10 ? ', …' : ''}',
            LiveTone.note,
          );
        }
        for (int i = 0; i < _groups.length; i++) {
          final ({int depth, Object? index, bool failureShown}) group =
              _groups[i];
          _groups[i] = (
            depth: group.depth,
            index: group.index,
            failureShown: true,
          );
        }
    }
    for (final PlaybookScreenshotFile shot in shots) {
      final String? fallback = shot.nativeFallback;
      if (fallback == null) continue;
      block.add(
        '$indent      ${shot.shown} is the app\'s own capture '
        '(${fallback.replaceAll(RegExp(r'\.$'), '')})',
        LiveTone.note,
      );
    }
  }
}

/// `850ms` under a second, otherwise `29.8s`.
String describePlaybookTime(Object? ms) {
  final int value = ms is num ? ms.round() : 0;
  if (value < 1000) return '${value}ms';
  return '${(value / 1000).toStringAsFixed(1)}s';
}

/// Adds the playbooks in a `playbooks.list` [payload] to [block].
///
/// Playbooks in [registered] (from `lib/bootstrap/playbooks.dart`) that the
/// app didn't list were usually added after it started, so [block] ends by
/// saying to hot restart with [restart]. [play] is how to play one from
/// where the list was shown.
void renderPlaybookList(
  LiveBlock block,
  String device,
  Object? payload, {
  List<String> registered = const [],
  String restart = 'restart',
  String play = 'playbook',
}) {
  final Object? list = payload is Map ? payload['playbooks'] : null;
  final List<Map<Object?, Object?>> playbooks = [
    if (list is List)
      for (final Object? playbook in list)
        if (playbook is Map) playbook,
  ];
  final List<String> notLoaded = _notLoaded(registered, [
    for (final Map<Object?, Object?> playbook in playbooks)
      '${playbook['name']}',
  ]);
  if (playbooks.isEmpty) {
    if (notLoaded.isEmpty) {
      block.note(
        'This app has no playbooks yet. Create one with: '
        'metro make:playbook sign_up_to_dashboard',
      );
    }
    _warnNotLoaded(block, notLoaded, restart);
    return;
  }
  block.heading('Playbooks on $device:');
  block.table(
    ['NAME', 'DESCRIPTION', 'SPEED', 'STEPS'],
    [
      for (final Map<Object?, Object?> playbook in playbooks)
        [
          '${playbook['name']}',
          '${playbook['description'] ?? ''}',
          '${playbook['speed'] ?? ''}',
          switch (playbook['steps']) {
            final List steps => '${steps.length}',
            _ => '?',
          },
        ],
    ],
  );
  final Object? running = payload is Map ? payload['running'] : null;
  if (running != null) block.note('Playing now ($running)');
  block.note('Play one with $play <name>, and add --speed fast to hurry it');
  _warnNotLoaded(block, notLoaded, restart);
}

// ---------------------------------------------------------------------------
// Snapshots
// ---------------------------------------------------------------------------

class _LiveExportCommand extends _LiveShellOnlyCommand {
  _LiveExportCommand(super.arguments);

  @override
  String get example => 'export demo_user';

  @override
  void options(CommandBuilder command) {
    command.addOption(
      'to',
      help:
          'Write the snapshot to this JSON file, e.g. --to snapshots/demo.json',
    );
    command.addOption(
      'description',
      help: 'A one-line description for the seeder, shown when seed lists it.',
    );
    command.addOption(
      'only',
      help:
          'Comma-separated keys to export; * matches anything, '
          'e.g. --only SK_USER,onboarding_*',
    );
    command.addOption(
      'except',
      help: 'Comma-separated keys to leave out, e.g. --except \'cache_*\'',
    );
    command.addFlag(
      'backpack',
      help: 'Include Backpack values (use --no-backpack to leave them out).',
      defaultValue: true,
    );
    command.addFlag(
      'force',
      abbr: 'f',
      help: 'Replace a seeder or file that already exists.',
    );
  }

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    if (options.all) {
      abort('export works on one app at a time. Pick it with -d <#>.', 64);
    }
    final String? rawName = positional(result, 0);
    final String? to = result.getString('to')?.trim();
    final bool force = result.getBool('force') ?? false;
    final String? description = result.getString('description');
    final List<String> only = _csv(result.getString('only'));
    final List<String> except = _csv(result.getString('except'));
    final bool backpack = result.getBool('backpack') ?? true;

    String? name;
    String? creationPath;
    String? seederPath;
    if (rawName != null) {
      final MetroProjectFile projectFile = MetroService.createMetroProjectFile(
        rawName,
        prefix: RegExp(r'_?seeder$', caseSensitive: false),
      );
      name = seederNameFrom(
        projectFile.name.replaceAll(RegExp(r'_?seeder$'), ''),
      );
      if (name == null) {
        abort(
          '"$rawName" can\'t be a seeder name. Use letters, numbers and '
          'underscores, e.g. demo_user.',
          64,
        );
      }
      creationPath = projectFile.creationPath;
      seederPath = MetroService.createPathForDartFile(
        folderPath: seedersFolder,
        className: name,
        prefix: 'seeder',
        creationPath: creationPath,
      );
      // Checked here because MetroService.makeSeeder ends the process when
      // the file exists, which would close metro live.
      if (!force && File(seederPath).existsSync()) {
        abort('$seederPath already exists. Pass --force to replace it.');
      }
    }
    if (to != null && to.isEmpty) {
      abort('--to needs a file path, e.g. --to snapshots/demo.json', 64);
    }
    if (to != null && !force && File(to).existsSync()) {
      abort('$to already exists. Pass --force to replace it.');
    }

    return runner.run(options, (app, block) async {
      _requireSnapshots(app);
      final Object? payload = await app.call('storage.export', {
        if (only.isNotEmpty) 'only': only,
        if (except.isNotEmpty) 'except': except,
        if (!backpack) 'backpack': false,
      }, LiveRunner.commandTimeout);
      final LiveSnapshot snapshot = LiveSnapshot.fromPayload(
        payload,
        device: app.device,
      );

      if (name == null && to == null) {
        renderSnapshotPreview(
          block,
          app.device,
          snapshot,
          export: runner.commandName('export'),
        );
        return payload;
      }
      if (snapshot.isEmpty) {
        block.warning(
          'Nothing to export: storage and Backpack are empty'
          '${only.isNotEmpty || except.isNotEmpty ? ' after filtering' : ''}.',
        );
        return payload;
      }
      if (name != null) {
        await _writeSnapshotSeeder(
          block,
          runner: runner,
          name: name,
          creationPath: creationPath,
          snapshot: snapshot,
          description: description,
          force: force,
        );
      }
      if (to != null) {
        final File file = File(to);
        file.parent.createSync(recursive: true);
        file.writeAsStringSync(snapshot.encode());
        block.success('Wrote $to (${snapshot.summary})');
        block.note(
          'Load it into an app with ${runner.commandName('seed')} $to',
        );
      }
      renderSnapshotWarnings(block, snapshot);
      return payload;
    });
  }
}

/// Creates the seeder [name] holding [snapshot], registers it in
/// `lib/bootstrap/seeders.dart` and wires the app provider, like
/// `make:seeder` does.
///
/// Metro's own `[Seeder] ... created` line is all a successful run prints;
/// [block] only gets what needs attention.
Future<void> _writeSnapshotSeeder(
  LiveBlock block, {
  required LiveRunner runner,
  required String name,
  required String? creationPath,
  required LiveSnapshot snapshot,
  required String? description,
  required bool force,
}) async {
  final ReCase seeder = ReCase(name);
  await MetroService.makeSeeder(
    name,
    snapshotSeederStub(
      seeder: seeder,
      snapshot: snapshot,
      description: description,
    ),
    forceCreate: force,
    creationPath: creationPath,
  );

  final String className = '${seeder.pascalCase}Seeder';
  final LiveRegistration registration = await registerSeeder(
    name: name,
    className: className,
    importPath:
        'app/seeders/${creationPath != null ? '$creationPath/' : ''}${name}_seeder.dart',
  );
  if (registration == LiveRegistration.mapNotFound) {
    block.warning(
      'Couldn\'t find the seeders map in $seedersRegistryPath. Add this '
      'entry to it:\n  \'$name\': $className.new,',
    );
  }

  block.note(
    'Load it with ${runner.restartCommand}, then run it with '
    '${runner.commandName('seed')} $name',
  );

  final String providerPath = '$providerFolder/app_provider.dart';
  switch (await wireSeeders(File(providerPath))) {
    case LiveWiring.added:
      block.note('$providerPath now passes seeders to Nylo');
    case LiveWiring.alreadyWired:
      break;
    case LiveWiring.configureNotFound:
    case LiveWiring.providerMissing:
      block.warning(
        'One more step: pass your seeders to Nylo in $providerPath\n'
        '  $seedersImport\n'
        '  await nylo.configure(..., seeders: seeders);',
      );
  }
}

/// Adds the storage and Backpack tables of [snapshot] from [device] to
/// [block], ending with how to save it with [export].
void renderSnapshotPreview(
  LiveBlock block,
  String device,
  LiveSnapshot snapshot, {
  String export = 'export',
}) {
  List<List<String>> rows(Map<String, Object?> values) => [
    for (final MapEntry<String, Object?> entry in values.entries)
      [
        entry.key,
        LiveSnapshot.describeEntry(entry.value).type,
        LiveFormat.value(LiveSnapshot.describeEntry(entry.value).value),
      ],
  ];

  block.heading(
    'Storage on $device (${snapshot.storage.length} '
    '${snapshot.storage.length == 1 ? 'value' : 'values'}, '
    '${_describeSize(snapshot.sizeInBytes)})',
  );
  if (snapshot.storage.isEmpty) {
    block.note('Storage is empty');
  } else {
    block.table(['KEY', 'TYPE', 'VALUE'], rows(snapshot.storage));
  }
  block.plain('');
  block.heading(
    'Backpack (${snapshot.backpack.length} '
    '${snapshot.backpack.length == 1 ? 'value' : 'values'})',
  );
  if (snapshot.backpack.isEmpty) {
    block.note('Backpack is empty');
  } else {
    block.table(['KEY', 'TYPE', 'VALUE'], rows(snapshot.backpack));
  }
  renderSnapshotWarnings(block, snapshot);
  block.note(
    'Save it as a seeder with $export <name>, or as a file with '
    '$export --to <path>.json',
  );
}

/// Adds what the app left out of [snapshot], keys that look like
/// credentials, and a size warning to [block].
void renderSnapshotWarnings(LiveBlock block, LiveSnapshot snapshot) {
  for (final Map<String, Object?> skip in snapshot.skipped) {
    block.note('Left out ${skip['store']} ${skip['key']}: ${skip['reason']}');
  }
  final List<String> secrets = snapshot.secretKeys;
  if (secrets.isNotEmpty) {
    block.warning(
      'The snapshot includes ${secrets.join(', ')}. Don\'t commit real '
      'credentials; leave them out with --except ${secrets.join(',')}',
    );
  }
  if (snapshot.sizeInBytes > LiveSnapshot.largeSize) {
    block.warning(
      'The snapshot is ${_describeSize(snapshot.sizeInBytes)}. Leave caches '
      'out with --except, e.g. --except \'cache_*\'',
    );
  }
}

void _requireSnapshots(LiveApp app) =>
    _requireProtocol(app, 2, 'storage snapshots');

/// Lifts the app's screen policies while Metro captures the device's screen,
/// so a native screenshot or recording isn't black or covered, and returns
/// a function that puts them back.
///
/// Debug builds only, and only apps on protocol 15 or later; anything else
/// gets a function that does nothing.
Future<Future<void> Function()> _liftScreenPolicy(
  LiveApp app,
  LiveProcesses processes,
) async {
  final Object? protocol = app.status['protocol'];
  if (protocol is! num || protocol < 15) return () async {};
  try {
    final Map<String, Object?> lifted = _map(
      await app.call('screenpolicy.pause', {'paused': true}),
    );
    if (lifted['active'] == true) {
      // Give the app a frame to take its privacy view down.
      await processes.delay(const Duration(milliseconds: 300));
    }
  } catch (_) {
    return () async {};
  }
  return () async {
    try {
      await app.call('screenpolicy.pause', {'paused': false});
    } catch (_) {
      // The app may have gone; nothing to put back.
    }
  };
}

/// Stops a command the running app is too old to answer.
///
/// [feature] names what it can't do, e.g. `storage snapshots`.
void _requireProtocol(LiveApp app, int version, String feature) {
  final Object? protocol = app.status['protocol'];
  if (protocol is! num || protocol < version) {
    throw LiveCommandException(
      'This app\'s Nylo version doesn\'t support $feature yet. '
      'Update nylo_framework, then restart the app.',
    );
  }
}

List<String> _csv(String? text) => [
  for (final String part in (text ?? '').split(','))
    if (part.trim().isNotEmpty) part.trim(),
];

String _describeSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

// ---------------------------------------------------------------------------
// Develop
// ---------------------------------------------------------------------------

class _LiveReloadCommand extends _LiveShellOnlyCommand {
  _LiveReloadCommand(super.arguments);

  @override
  String get example => 'reload --all';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    return runner.run(options, (app, block) async {
      final Duration took = await app.reload();
      block.success('Hot reloaded in ${took.inMilliseconds}ms');
      return {'reloaded': true, 'ms': took.inMilliseconds};
    });
  }
}

class _LiveRestartCommand extends _LiveShellOnlyCommand {
  _LiveRestartCommand(super.arguments);

  @override
  String get example => 'restart --all';

  @override
  Future<int> execute(
    CommandResult result,
    LiveOptions options,
    LiveRunner runner,
  ) {
    return runner.run(options, (app, block) async {
      final Duration took = await app.restart();
      block.success('Hot restarted in ${took.inMilliseconds}ms');
      return {'restarted': true, 'ms': took.inMilliseconds};
    });
  }
}

/// The names in [registered] that aren't in [loaded].
List<String> _notLoaded(List<String> registered, List<String> loaded) => [
  for (final String name in registered)
    if (!loaded.contains(name)) name,
];

/// Warns that the app hasn't loaded [names] and that [restart] loads them.
void _warnNotLoaded(LiveBlock block, List<String> names, String restart) {
  if (names.isEmpty) return;
  block.warning(
    names.length == 1
        ? '${names.single} isn\'t loaded in the running app yet. '
              'Load it with $restart.'
        : '${names.join(', ')} aren\'t loaded in the running app yet. '
              'Load them with $restart.',
  );
}

/// `metro live:run <command>`: a built-in action (route, storage, ...) or a
/// command the app registered (e.g. cart:seed_cart).
Future<void> _runLiveRunCommand(List<String> arguments) async {
  final ({String? name, List<String> arguments, String? stoppedAt}) split =
      splitLiveRunArguments(arguments);
  final String? name = split.name;

  if (name == null) {
    final String? stoppedAt = split.stoppedAt;
    if (stoppedAt == null || stoppedAt == '--help' || stoppedAt == '-h') {
      stdout.writeln(liveRunUsage(LiveManifest.load()));
      return;
    }
    MetroConsole.writeInRed(
      'Put the command name first, e.g. metro live:run route /profile',
    );
    exit(64);
  }

  final LiveRunAction? action = liveRunActions[name];
  if (action != null) {
    await action.run(split.arguments);
    return;
  }

  final String? moved = liveCommandMoved(name);
  if (moved != null) {
    MetroConsole.writeInRed(moved);
    exit(64);
  }

  final ({LiveOptions options, List<String> rest}) extracted;
  try {
    extracted = LiveOptions.extract(split.arguments);
  } on FormatException catch (e) {
    MetroConsole.writeInRed(e.message);
    exit(64);
  }
  final int code = await runLiveCustomCommand(
    name,
    extracted.rest,
    options: extracted.options,
  );
  if (code != 0) exit(code);
}

// ---------------------------------------------------------------------------
// metro live
// ---------------------------------------------------------------------------

/// The commands `metro live` runs itself: `devices` and `status`, which also
/// run as `metro live:devices` and `metro live:status`, and the commands that
/// only run inside the shell.
final Map<String, NyCustomCommand Function(List<String> arguments)>
_liveShellBuiltIns = {
  'devices': _LiveDevicesCommand.new,
  'status': _LiveStatusCommand.new,
  'seed': _LiveSeedCommand.new,
  'seed:rollback': _LiveSeedRollbackCommand.new,
  'export': _LiveExportCommand.new,
  'reload': _LiveReloadCommand.new,
  'restart': _LiveRestartCommand.new,
};

/// The commands `metro live` lists in `help` and completes with Tab.
List<LiveShellCommand> get liveShellCommands {
  List<String> optionsOf(NyCustomCommand Function(List<String>) create) {
    final String usage = create(const []).builder(CommandBuilder()).usage;
    return {
      for (final RegExpMatch match in RegExp(
        r'--(?:\[no-\])?([a-z][a-z0-9-]*)',
      ).allMatches(usage))
        '--${match.group(1)}',
    }.toList();
  }

  LiveShellCommand builtIn(String name, String usage, String description) => (
    name: name,
    usage: usage,
    description: description,
    options: optionsOf(_liveShellBuiltIns[name]!),
  );

  return [
    (
      name: 'devices',
      usage: 'devices',
      description: 'List the running apps, numbered for use',
      options: const [],
    ),
    (
      name: 'use',
      usage: 'use <#|name|all>',
      description: 'Run commands on one app, or on all of them',
      options: const [],
    ),
    builtIn('status', 'status', 'Show the page, stack, locale and session'),
    builtIn(
      'seed',
      'seed [name|file]',
      'Run seeders or load a snapshot, or list them',
    ),
    builtIn(
      'seed:rollback',
      'seed:rollback <name>',
      'Roll seeders back with down()',
    ),
    builtIn(
      'export',
      'export [name]',
      'Save the app\'s storage as a seeder, or with --to as a file',
    ),
    builtIn('reload', 'reload', 'Hot reload the app'),
    builtIn('restart', 'restart', 'Hot restart the app'),
    for (final MapEntry<String, LiveRunAction> action in liveRunActions.entries)
      (
        name: action.key,
        usage: action.key,
        description: action.value.description,
        options: optionsOf(action.value.create),
      ),
    (
      name: 'help',
      usage: 'help [command]',
      description: 'List the commands, or show one command\'s options',
      options: const [],
    ),
    (
      name: 'exit',
      usage: 'exit',
      description: 'Leave the shell (Ctrl+D does too)',
      options: const [],
    ),
  ];
}

/// Runs the `metro live` command [name] with [arguments] on [runner]'s
/// session and returns its exit code.
///
/// [name] is a live command without its prefix (`status`, `seed`), a
/// `live:run` action (`route`), or one of the project's live commands
/// (`app:seed_demo`, or `seed_demo` when only one command has that name).
/// Returns null when nothing has that name.
Future<int?> runLiveShellCommand(
  String name,
  List<String> arguments,
  LiveRunner runner,
) async {
  String command = name.startsWith('live:') ? name.substring(5) : name;
  List<String> rest = arguments;
  if (command == 'run') {
    if (arguments.isEmpty) return null;
    command = arguments.first;
    rest = arguments.sublist(1);
  }

  final NyCustomCommand Function(List<String>)? create =
      _liveShellBuiltIns[command] ?? liveRunActions[command]?.create;
  if (create != null) {
    return (create(rest) as _LiveBuiltInCommand).runWith(runner);
  }

  final String? moved = liveCommandMoved(command, runner: runner);
  if (moved != null) {
    runner.output.error(moved);
    return 64;
  }

  final String? appCommand = resolveLiveAppCommand(
    command,
    LiveManifest.load(),
  );
  if (appCommand == null) return null;
  return runLiveCustomCommand(appCommand, rest, runner: runner);
}

/// The full name of the project live command [name] refers to: an exact
/// `category:name`, or a bare name that only one command in [entries] has.
///
/// Names with a category are returned as they are, since the app may have
/// commands `commands.json` doesn't list.
String? resolveLiveAppCommand(String name, List<LiveManifestEntry> entries) {
  if (name.contains(':')) return name;
  final List<LiveManifestEntry> matches = entries
      .where((entry) => entry.name == name)
      .toList();
  return matches.length == 1 ? matches.single.fullName : null;
}

/// `metro live`: opens the shell.
Future<void> _runLiveShell(List<String> arguments) async {
  if (arguments.contains('--help') || arguments.contains('-h')) {
    stdout.writeln(liveShellUsage);
    return;
  }

  final ({LiveOptions options, List<String> rest}) extracted;
  try {
    extracted = LiveOptions.extract(arguments);
  } on FormatException catch (e) {
    MetroConsole.writeInRed(e.message);
    exit(64);
  }
  if (extracted.rest.isNotEmpty) {
    MetroConsole.writeInRed(liveShellArgumentsError(extracted.rest));
    exit(64);
  }

  final LiveShell shell;
  try {
    shell = LiveShell.forProject(
      options: extracted.options,
      dispatch: runLiveShellCommand,
      commands: liveShellCommands,
    );
  } on LiveCommandException catch (e) {
    MetroConsole.writeInRed(e.message);
    exit(1);
  }
  exit(await shell.start());
}

/// Why `metro live` won't take the command in [rest], and where that command
/// runs instead.
String liveShellArgumentsError(List<String> rest) {
  final String name = rest.first;
  final String typed = [
    for (final String word in rest)
      !word.contains(RegExp(r'\s'))
          ? word
          : word.contains("'")
          ? '"$word"'
          : "'$word'",
  ].join(' ');
  if (_isShellOnly(name)) {
    return '$name runs inside the shell. Open metro live and type $typed';
  }

  final String? oneShot = liveRunActions.containsKey(name)
      ? 'metro live:run $typed'
      : liveBuiltInCommands.containsKey('live:$name')
      ? 'metro live:$typed'
      : name.contains(':')
      ? 'metro $typed'
      : null;
  return 'metro live opens a shell and only takes -d, --all, --uri and '
      '--timeout. ${oneShot == null ? 'Open it and type $typed there.' : 'To run one command, use $oneShot'}';
}

/// The `metro live --help` text.
const String liveShellUsage = """Usage: metro live [options]

Opens a shell connected to your running app. Inside it, live commands drop
their prefix (status, route /profile), and seed, seed:rollback, export,
reload and restart only run there. Type help inside the shell to see them
all.

Pipe a file in to run it as a script, one command per line:
  metro live < seeds/demo.live

Options:
  -d, --device     Start on the app with this number or device name
      --all        Start with commands running on every app
      --uri        Connect to this VM service address instead of finding apps
      --timeout    Seconds to wait for each app while finding apps (default 3)""";
