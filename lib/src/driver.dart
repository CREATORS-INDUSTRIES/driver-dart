/// Dart client for Driver cloud.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:http/http.dart' as http;

import 'events.dart';
import 'tool.dart';

const String _defaultBaseUrl = 'https://driver.tors.app';
const String _runPath = '/api/driver/run';

/// The only event kinds the client surfaces; everything else is dropped.
const Set<String> _allowedKinds = {
  'plan',
  'plan_item_start',
  'action',
  'done',
  'fatal',
};

/// Thrown when a run fails: HTTP errors, or a `fatal` event (in which case
/// [message] is the error category only — the raw message stays server-side).
class DriverException implements Exception {
  final String message;
  DriverException(this.message);

  @override
  String toString() => 'DriverException: $message';
}

/// Dart client for Driver cloud.
///
/// You give it an API key (`dr_…`, the *machine* credential) and a prompt. It
/// POSTs to `/api/driver/run`, then streams the agent's events back over SSE
/// in real time — you don't wait for the run to finish.
///
/// Events surface two ways:
///   - Streams: `driver.events` firehose, plus per-kind channels
///     (`driver.on('action')`, `driver.on('done')`, …).
///   - Future: `await driver.run(prompt)` completes with the final `done`
///     event.
class Driver {
  /// The `dr_…` API key (machine credential).
  final String apiKey;

  /// Cloud base URL (no trailing slash).
  final String baseUrl;

  /// Default tools sent with every [run]; a per-run `tools` overrides this.
  final List<Object> tools;

  final http.Client? _client;
  final StreamController<AgentEvent> _events =
      StreamController<AgentEvent>.broadcast();

  /// Firehose of every surfaced [AgentEvent], across all runs on this client.
  Stream<AgentEvent> get events => _events.stream;

  /// Per-kind channel: `driver.on('action').listen(…)`.
  Stream<AgentEvent> on(String kind) => events.where((e) => e.kind == kind);

  /// [apiKey] falls back to the `DRIVER_API_KEY` env var, [baseUrl] to
  /// `DRIVER_BASE_URL` (default `https://driver.tors.app`). Pass [client] to
  /// supply a custom [http.Client] (kept open; you own its lifecycle) —
  /// otherwise one is created and closed per run.
  Driver({
    String? apiKey,
    String? baseUrl,
    http.Client? client,
    List<Object>? tools,
  })  : apiKey = apiKey ?? Platform.environment['DRIVER_API_KEY'] ?? '',
        baseUrl = (baseUrl ??
                Platform.environment['DRIVER_BASE_URL'] ??
                _defaultBaseUrl)
            .replaceFirst(RegExp(r'/+$'), ''),
        _client = client,
        tools = tools ?? const [] {
    if (this.apiKey.isEmpty) {
      throw ArgumentError(
        'Driver: missing apiKey (pass apiKey: or set DRIVER_API_KEY)',
      );
    }
  }

  /// Run a prompt as an autonomous agent in the cloud, streaming events.
  ///
  /// [onEvent] is invoked for every surfaced event. [tools] overrides the
  /// constructor list for this run; [Tool] instances run locally on
  /// `tool_request`. Completes with the final `done` event (or `null` if the
  /// stream ends without one); throws [DriverException] on HTTP failure or a
  /// `fatal` event.
  Future<AgentEvent?> run(
    String prompt, {
    void Function(AgentEvent event)? onEvent,
    List<Object>? tools,
  }) async {
    final runTools = tools ?? this.tools;
    final client = _client ?? http.Client();
    try {
      final body = <String, dynamic>{'prompt': prompt};
      // Tool instances serialize to their catalog shape; plain maps pass through.
      if (runTools.isNotEmpty) {
        body['tools'] =
            runTools.map((t) => t is Tool ? t.toJson() : t).toList();
      }

      final req = http.Request('POST', Uri.parse('$baseUrl$_runPath'))
        ..headers.addAll({
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
          'Accept': 'text/event-stream',
        })
        ..body = jsonEncode(body);

      final res = await client.send(req);

      if (res.statusCode < 200 || res.statusCode >= 300) {
        final text = await _safeText(res);
        throw DriverException(
          'Driver run failed: HTTP ${res.statusCode} ${res.reasonPhrase ?? ''}'
                  .trimRight() +
              (text.isNotEmpty ? ' — $text' : ''),
        );
      }

      // Registry of locally-runnable tools, keyed by name, for tool_request.
      final registry = <String, Tool>{
        for (final t in runTools)
          if (t is Tool) t.name: t,
      };
      String? runId;

      AgentEvent? done;
      await for (final raw in parseSSE(res.stream)) {
        final kind = raw['kind'];
        if (kind is! String) continue;
        // `run`: first event, carries the run_id we POST tool results against.
        if (kind == 'run') {
          runId = raw['run_id'] as String?;
          continue;
        }
        // `tool_request`: the cloud is asking us to run one of OUR tools
        // locally and hand back the result. Internal — not surfaced.
        if (kind == 'tool_request') {
          await _answerToolRequest(client, runId, raw, registry);
          continue;
        }
        // Allowlist: only surface the five public kinds. Anything else is
        // dropped so internal events can never leak to the client.
        if (!_allowedKinds.contains(kind)) continue;
        final ev = AgentEvent.fromJson(raw);
        onEvent?.call(ev);
        _events.add(ev);
        if (kind == 'done') done = ev;
        if (kind == 'fatal') {
          // Only the error category is exposed; the raw message stays
          // server-side.
          throw DriverException(ev.semantic ?? 'fatal');
        }
      }
      return done;
    } finally {
      if (_client == null) client.close();
    }
  }

  /// Run a locally-registered tool for a `tool_request` and POST the result
  /// back to `/run/{runId}/result`. Never throws into the stream.
  Future<void> _answerToolRequest(
    http.Client client,
    String? runId,
    Map<String, dynamic> ev,
    Map<String, Tool> registry,
  ) async {
    final callId = ev['call_id'];
    final name = '${ev['tool'] ?? ''}';
    if (runId == null || callId == null) return; // nothing to answer against

    final raw = ev['args'];
    final args = raw is List ? raw : (raw == null ? const <Object?>[] : [raw]);

    final tool = registry[name];
    if (tool == null) {
      await _postResult(client, runId, callId, error: 'unknown tool: $name');
      return;
    }

    final outcome = await tool.callSafe(args); // never throws
    if (outcome is ToolError) {
      await _postResult(client, runId, callId, error: outcome.message);
    } else {
      await _postResult(client, runId, callId,
          result: (outcome as ToolResult).value);
    }
  }

  /// POST a tool outcome to `/run/{runId}/result`. Failures are swallowed so a
  /// dead result channel can't crash the event stream.
  Future<void> _postResult(
    http.Client client,
    String runId,
    Object callId, {
    Object? result,
    String? error,
  }) async {
    final payload = <String, dynamic>{'call_id': '$callId'};
    if (error != null) {
      payload['error'] = error;
    } else {
      payload['result'] = result;
    }
    try {
      await client.post(
        Uri.parse('$baseUrl$_runPath/$runId/result'),
        headers: {
          'Authorization': 'Bearer $apiKey',
          'Content-Type': 'application/json',
        },
        body: jsonEncode(payload),
      );
    } catch (_) {
      // Result delivery failed (server timed out the call, run ended, …).
      // Keep reading the stream; the server handles the missing result.
    }
  }

  /// Close the [events] stream. Call when done with this client instance.
  void dispose() {
    _events.close();
  }
}

/// Read a response body as text, swallowing errors (used for error messages).
Future<String> _safeText(http.StreamedResponse res) async {
  try {
    final text = await res.stream.bytesToString();
    return text.length > 500 ? text.substring(0, 500) : text;
  } catch (_) {
    return '';
  }
}

/// Parse decoded JSON events out of an SSE byte stream.
///
/// Handles multi-line `data:` fields and `\n\n` event delimiters. `data`
/// lines that aren't valid JSON objects are skipped (never surfaced as raw
/// text).
Stream<Map<String, dynamic>> parseSSE(Stream<List<int>> body) async* {
  var buffer = '';

  await for (final chunk in body.transform(utf8.decoder)) {
    buffer += chunk;
    // SSE events are separated by a blank line.
    var sep = buffer.indexOf('\n\n');
    while (sep != -1) {
      final raw = buffer.substring(0, sep);
      buffer = buffer.substring(sep + 2);
      final ev = _parseEvent(raw);
      if (ev != null) yield ev;
      sep = buffer.indexOf('\n\n');
    }
  }

  // Flush a trailing event with no final blank line.
  final tail = buffer.trim();
  if (tail.isNotEmpty) {
    final ev = _parseEvent(tail);
    if (ev != null) yield ev;
  }
}

/// Parse one SSE event block into a map, or `null` if there's no data.
Map<String, dynamic>? _parseEvent(String raw) {
  final dataLines = <String>[];
  for (final line in raw.split('\n')) {
    if (line.startsWith(':')) continue; // comment / heartbeat
    if (line.startsWith('data:')) {
      var v = line.substring(5);
      if (v.startsWith(' ')) v = v.substring(1);
      dataLines.add(v);
    }
  }
  if (dataLines.isEmpty) return null;
  final data = dataLines.join('\n');
  try {
    final decoded = jsonDecode(data);
    // Non-object data is dropped, never surfaced as raw text.
    return decoded is Map<String, dynamic> ? decoded : null;
  } catch (_) {
    return null;
  }
}
