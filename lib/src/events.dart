/// Typed events streamed from Driver cloud.
library;

// Outside AgentEvent so the `num` field can't shadow the `num` type.
int? _asInt(Object? v) => v is num ? v.toInt() : null;

/// Structured output payload attached to `done` events.
class DataPayload {
  /// The variable name (wire field `var`).
  final String varName;
  final String label;
  final String value;

  const DataPayload(
      {required this.varName, required this.label, required this.value});

  factory DataPayload.fromJson(Map<String, dynamic> json) => DataPayload(
        varName: (json['var'] ?? '') as String,
        label: (json['label'] ?? '') as String,
        value: (json['value'] ?? '') as String,
      );

  Map<String, dynamic> toJson() =>
      {'var': varName, 'label': label, 'value': value};
}

/// Flat, JSON-friendly event streamed from Driver cloud. [kind] is always set;
/// the remaining fields are present only for the variants that carry them.
///
/// Only five kinds are emitted: `plan`, `plan_item_start`, `action`, `done`,
/// `fatal`. Internal details (raw tool ids, action args, raw error messages)
/// are never exposed.
class AgentEvent {
  final String kind;

  /// plan: the list of subtasks (text).
  final List<String>? items;

  /// plan_item_start: index of the item that started.
  final int? num;

  /// plan_item_start: the item text.
  final String? def;

  /// action: opaque tool category (not the internal tool id).
  final String? tool;

  /// action: whether the tool touches the network.
  final bool? isNetwork;

  /// done: the final answer.
  final String? result;

  /// done: structured output payloads.
  final List<DataPayload>? data;

  /// done: error count over the run.
  final int? errors;

  /// done: step count over the run.
  final int? steps;

  /// fatal: error category only; closes the stream.
  final String? semantic;

  /// The raw decoded wire event, in case a field isn't mapped above.
  final Map<String, dynamic> raw;

  const AgentEvent({
    required this.kind,
    this.items,
    this.num,
    this.def,
    this.tool,
    this.isNetwork,
    this.result,
    this.data,
    this.errors,
    this.steps,
    this.semantic,
    this.raw = const {},
  });

  factory AgentEvent.fromJson(Map<String, dynamic> json) => AgentEvent(
        kind: json['kind'] as String,
        items: (json['items'] as List?)?.map((e) => e.toString()).toList(),
        num: _asInt(json['num']),
        def: json['def'] as String?,
        tool: json['tool'] as String?,
        isNetwork: json['is_network'] as bool?,
        result: json['result'] as String?,
        data: (json['data'] as List?)
            ?.whereType<Map<String, dynamic>>()
            .map(DataPayload.fromJson)
            .toList(),
        errors: _asInt(json['errors']),
        steps: _asInt(json['steps']),
        semantic: json['semantic'] as String?,
        raw: json,
      );

  Map<String, dynamic> toJson() => raw;

  @override
  String toString() => 'AgentEvent($raw)';
}
