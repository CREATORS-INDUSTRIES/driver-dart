// Manual example: register a local `get_weather` tool and let the agent call it.
//
// The agent runs in the cloud, but `get_weather` runs HERE on your machine.
// When the agent decides it needs weather, the cloud sends a `tool_request`;
// the client runs your function locally and POSTs the result back, then the
// run continues.
//
//   export DRIVER_API_KEY=dr_xxxxxxxx
//   dart run example/tool.dart "what should I wear in Barcelona today?"
//
// Optional:
//   export DRIVER_BASE_URL=https://driver.tors.app
//   export DRIVER_DEBUG=1   # dump raw events

import 'dart:io';

import 'package:crtrs_driver/crtrs_driver.dart';

// A fake weather source. Swap the body for a real API call (http, dio, …);
// it runs locally, so it can use your network, keys, and secrets.
const forecast = {
  'barcelona': (24, 'sunny'),
  'london': (14, 'rainy'),
  'oslo': (3, 'snowy'),
};

// Runs locally on tool_request. Positional args are applied in.
Map<String, dynamic> getWeather([String city = '', String units = 'celsius']) {
  final (tempC, sky) = forecast[city.trim().toLowerCase()] ?? (20, 'clear');
  final temp = units == 'celsius' ? tempC : (tempC * 9 / 5 + 32).round();
  return {'city': city, 'temp': temp, 'units': units, 'conditions': sky};
}

Future<void> main(List<String> argv) async {
  if (Platform.environment['DRIVER_API_KEY'] == null) {
    stderr.writeln('set DRIVER_API_KEY (dr_...) — get one from the dashboard');
    exit(2);
  }

  final prompt = argv.isNotEmpty
      ? argv.join(' ')
      : 'what should I wear in Barcelona today?';

  final weather = defineTool(
    name: 'get_weather',
    description: 'Get the current weather for a city.',
    params: [
      Param('city', type: 'string', description: "city name, e.g. 'Barcelona'"),
      Param('units', type: 'string', description: "'celsius' or 'fahrenheit'"),
    ],
    call: getWeather,
  );

  // Reads DRIVER_API_KEY / DRIVER_BASE_URL from env.
  final driver = Driver(tools: [weather]);

  if (Platform.environment['DRIVER_DEBUG'] != null) {
    driver.events.listen((ev) => stderr.writeln('RAW ${ev.raw}'));
  }
  driver.on('plan').listen((ev) {
    print('\n[plan]');
    final items = ev.items ?? const [];
    for (var i = 0; i < items.length; i++) {
      print('  ${i + 1}. ${items[i]}');
    }
  });
  driver.on('plan_item_start').listen((ev) {
    print('\n[->] ${(ev.num ?? 0) + 1}. ${ev.def}');
  });
  driver.on('action').listen((ev) {
    print('  . ${ev.tool}${ev.isNetwork == true ? ' [net]' : ''}');
  });

  print('prompt: $prompt');

  try {
    final done = await driver.run(prompt);
    print('\n[done] steps=${done?.steps} errors=${done?.errors}');
    print('RESULT: ${done?.result}');
  } on DriverException catch (e) {
    stderr.writeln('\nfatal: ${e.message}');
    exit(1);
  } finally {
    driver.dispose();
  }
}
