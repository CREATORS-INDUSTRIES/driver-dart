// Smoke test: API surface + SSE parsing against a mock client (no network).

import 'dart:async';
import 'dart:convert';

import 'package:crtrs_driver/crtrs_driver.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// Build an SSE byte stream that yields [chunks] as-is (chunk boundaries are
/// preserved, so events can split mid-JSON across chunks).
Stream<List<int>> mockBody(List<String> chunks) async* {
  for (final c in chunks) {
    yield utf8.encode(c);
  }
}

void main() {
  test('requires an apiKey', () {
    expect(
      () => Driver(apiKey: ''),
      throwsA(isA<ArgumentError>()
          .having((e) => e.message, 'message', contains('missing apiKey'))),
    );
  });

  test('defineTool serializes to catalog shape', () {
    final echo = defineTool(
      name: 'echo',
      description: 'Echo back.',
      params: [Param('msg', type: 'string', description: 'text')],
      call: ([String msg = '']) => 'echo:$msg',
    );
    expect(echo.toJSONish(), {
      'name': 'echo',
      'description': 'Echo back.',
      'params': [
        ['msg', 'string'],
      ],
    });
  });

  test('param description length is capped', () {
    expect(() => Param('x', description: 'a' * (paramDescMax + 1)),
        throwsArgumentError);
  });

  test('streams events, drops hidden kinds and non-JSON', () async {
    final client = MockClient.streaming((req, bodyStream) async {
      expect(req.url.path, endsWith('/api/driver/run'));
      expect(req.headers['Authorization'], 'Bearer dr_test');
      expect(jsonDecode(await bodyStream.bytesToString()), {'prompt': 'hi'});
      return http.StreamedResponse(
        mockBody([
          'data: {"kind":"plan","items":["a","b"]}\n\n',
          'data: {"kind":"step","def":"internal leak"}\n\n', // hidden kind: dropped
          'data: not-json should be dropped\n\n', // non-JSON: dropped
          'data: {"kind":"action",', // split mid-event across chunks
          '"tool":"http fetching","is_network":true}\n\ndata: {"kind":"done","result":"ok","steps":2,"errors":0}\n\n',
        ]),
        200,
      );
    });

    final driver = Driver(apiKey: 'dr_test', client: client);
    final kinds = <String>[];
    driver.events.listen((ev) => kinds.add(ev.kind));

    final done = await driver.run('hi');
    // Broadcast stream delivery is async; let listeners drain.
    await Future<void>.delayed(Duration.zero);

    expect(kinds, ['plan', 'action', 'done'],
        reason: 'only allowlisted kinds surface — hidden + non-JSON dropped');
    expect(done?.result, 'ok');
    expect(done?.steps, 2);
    driver.dispose();
  });

  test('tool_request loop: runs local tool and POSTs results', () async {
    final weather = defineTool(
      name: 'get_weather',
      description: 'weather',
      params: [Param('city', type: 'string', description: 'city')],
      call: ([String city = '']) => {'city': city, 'temp': 24},
    );

    final posted = <({String url, Map<String, dynamic> body})>[];
    final client = MockClient.streaming((req, bodyStream) async {
      // The result POST hits /run/{runId}/result — capture and ack it.
      if (req.url.path.endsWith('/result')) {
        posted.add((
          url: req.url.path,
          body: jsonDecode(await bodyStream.bytesToString())
              as Map<String, dynamic>,
        ));
        return http.StreamedResponse(mockBody(['']), 200);
      }
      // Tools serialize to catalog shape in the request body.
      final body =
          jsonDecode(await bodyStream.bytesToString()) as Map<String, dynamic>;
      expect(body['tools'], [
        {
          'name': 'get_weather',
          'description': 'weather',
          'params': [
            ['city', 'string'],
          ],
        },
      ]);
      return http.StreamedResponse(
        mockBody([
          'data: {"kind":"run","run_id":"r1"}\n\n',
          'data: {"kind":"tool_request","call_id":"c1","tool":"get_weather","args":["Barcelona"]}\n\n',
          'data: {"kind":"tool_request","call_id":"c2","tool":"nope","args":[]}\n\n',
          'data: {"kind":"done","result":"sunny","steps":1,"errors":0}\n\n',
        ]),
        200,
      );
    });

    final driver = Driver(apiKey: 'dr_test', client: client, tools: [weather]);
    final kinds = <String>[];
    driver.events.listen((ev) => kinds.add(ev.kind));

    final done = await driver.run('weather?');
    await Future<void>.delayed(Duration.zero);

    expect(kinds, ['done'],
        reason: 'run/tool_request are internal — never surfaced');
    expect(done?.result, 'sunny');
    expect(posted.length, 2, reason: 'one result POST per tool_request');
    expect(posted[0].url, endsWith('/api/driver/run/r1/result'));
    expect(posted[0].body, {
      'call_id': 'c1',
      'result': {'city': 'Barcelona', 'temp': 24},
    });
    expect(posted[1].body, {'call_id': 'c2', 'error': 'unknown tool: nope'});
    driver.dispose();
  });

  test('fatal event throws with the category only', () async {
    final client = MockClient.streaming((req, bodyStream) async {
      return http.StreamedResponse(
        mockBody(['data: {"kind":"fatal","semantic":"provider"}\n\n']),
        200,
      );
    });
    final driver = Driver(apiKey: 'dr_test', client: client);
    expect(
      driver.run('boom'),
      throwsA(isA<DriverException>()
          .having((e) => e.message, 'message', 'provider')),
    );
  });

  test('HTTP errors throw with status and body excerpt', () async {
    final client = MockClient.streaming((req, bodyStream) async {
      return http.StreamedResponse(mockBody(['nope']), 401);
    });
    final driver = Driver(apiKey: 'dr_bad', client: client);
    expect(
      driver.run('hi'),
      throwsA(isA<DriverException>()
          .having((e) => e.message, 'message', contains('HTTP 401'))),
    );
  });
}

extension on Tool {
  /// Deep-convert toJson() so `expect` equality works on nested lists.
  Map<String, dynamic> toJSONish() =>
      jsonDecode(jsonEncode(toJson())) as Map<String, dynamic>;
}
