/// Dart port of the Driver `Tool` trait.
///
/// Params are an ordered list of [Param]. Order matters — it's the positional
/// order args are passed to `call`. Dart has no runtime signature reflection,
/// so declare `type` explicitly (defaults to `'unknown'`).
///
/// ```dart
/// final fetchUsers = defineTool(
///   name: 'fetch_users',
///   params: [
///     Param('page', type: 'number', description: 'zero-based page index'),
///     Param('limit', type: 'number', description: 'max users to return'),
///   ],
///   call: (int page, int limit) => db.users(page, limit),
/// );
/// ```
///
/// `call` gets positional args applied in, returns any JSON-encodable value
/// (or a `Future`), and throws normally. Wrapping into [ToolResult] /
/// [ToolError] is internal.
library;

import 'dart:async';

/// Max length of a param description (chars).
const int paramDescMax = 200;

/// A single declared parameter. Mirrors Rust `Param`.
class Param {
  final String name;
  final String type;
  final String description;
  final bool required;

  Param(
    this.name, {
    this.type = 'unknown',
    this.description = '',
    this.required = true,
  }) {
    if (name.isEmpty) {
      throw ArgumentError('Param: name is required');
    }
    if (description.length > paramDescMax) {
      throw ArgumentError(
        'Param "$name": description is ${description.length} chars, max $paramDescMax',
      );
    }
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': type,
        'description': description,
        'required': required,
      };

  /// Wire form the server expects: a `[name, type]` tuple. The kernel's catalog
  /// only renders `name(type)` — description/required stay client-side.
  List<String> toWire() => [name, type];
}

// ── result / error wrappers (internal) ───────────────────────────────────────

/// Successful tool output. Internal wrapper — `call` returns plain values.
class ToolResult {
  final Object? value;
  final Map<String, dynamic> meta;

  ToolResult(this.value, [this.meta = const {}]);

  static ToolResult of(Object? value, [Map<String, dynamic> meta = const {}]) =>
      ToolResult(value, meta);

  Map<String, dynamic> toJson() => {'ok': true, 'value': value, 'meta': meta};
}

/// Tool failure. Internal wrapper for a throw out of `call`.
class ToolError implements Exception {
  final String message;
  final String category;
  final Object? cause;

  ToolError(this.message, {this.category = 'tool', this.cause});

  Map<String, dynamic> toJson() =>
      {'ok': false, 'category': category, 'message': message};

  @override
  String toString() => 'ToolError($category): $message';
}

// ── Tool ─────────────────────────────────────────────────────────────────────

/// Base class equivalent of the Rust `Tool` trait. Subclass and override, or
/// just use [defineTool].
abstract class Tool {
  /// Fully-qualified id, conventionally `module.member` (e.g. `fs.read_file`).
  String get name;

  /// One-line description shown in the catalog — the only thing the LLM sees.
  String get description => '';

  /// Ordered params. Order is the positional arg order passed to `call`.
  List<Param> get params => const [];

  /// Execute. Positional [args] in declaration order; return any plain value.
  /// May be async.
  FutureOr<Object?> call(List<Object?> args);

  /// Catalog entry sent to the cloud — the `tools` payload shape. `params` are
  /// `[name, type]` tuples (what the server's RunRequest expects); per-param
  /// descriptions stay client-side.
  Map<String, dynamic> toJson() => {
        'name': name,
        'description': description,
        'params': params.map((p) => p.toWire()).toList(),
      };

  /// Run `call`, normalizing the return into a [ToolResult] and any throw into
  /// a [ToolError]. Always completes; never throws.
  Future<Object> callSafe([List<Object?> args = const []]) async {
    try {
      final out = await call(args);
      return out is ToolResult ? out : ToolResult(out);
    } on ToolError catch (e) {
      return e;
    } catch (e) {
      return ToolError(e.toString(), category: 'tool', cause: e);
    }
  }
}

class _SpecTool extends Tool {
  final String _name;
  final String _description;
  final List<Param> _params;
  final Function _call;

  _SpecTool(this._name, this._description, this._params, this._call);

  @override
  String get name => _name;

  @override
  String get description => _description;

  @override
  List<Param> get params => _params;

  @override
  FutureOr<Object?> call(List<Object?> args) =>
      Function.apply(_call, args) as FutureOr<Object?>;
}

/// Build a [Tool] from a plain spec — no class, no subclassing.
///
/// ```dart
/// defineTool(
///   name: 'fetch_users',
///   description: 'List users.', // optional
///   params: [
///     Param('page', type: 'number', description: 'page index'),
///     Param('limit', type: 'number', description: 'page size'),
///   ],
///   call: (int page, int limit) => fetchUsers(page, limit),
/// );
/// ```
///
/// [call] is applied with the declared params' positional args
/// (`Function.apply`), so its arity should match [params]. Optional
/// (defaulted) parameters are fine.
Tool defineTool({
  required String name,
  String description = '',
  List<Param> params = const [],
  required Function call,
}) {
  if (name.isEmpty) {
    throw ArgumentError('defineTool: name is required');
  }
  return _SpecTool(name, description, params, call);
}
