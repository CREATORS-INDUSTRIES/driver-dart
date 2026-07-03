// Manual example: run a real prompt against Driver cloud and print events live.
//
//   export DRIVER_API_KEY=dr_xxxxxxxx
//   dart run example/run.dart "what is https://ycombinator.com about?"
//
// Optional:
//   export DRIVER_BASE_URL=https://driver.tors.app
//   export DRIVER_DEBUG=1   # dump raw events

import 'dart:io';

import 'package:crtrs_driver/crtrs_driver.dart';

Future<void> main(List<String> argv) async {
  if (Platform.environment['DRIVER_API_KEY'] == null) {
    stderr.writeln('set DRIVER_API_KEY (dr_...) — get one from the dashboard');
    exit(2);
  }

  final prompt = argv.isNotEmpty
      ? argv.join(' ')
      : 'what is https://ycombinator.com about?';
  final driver = Driver(); // reads DRIVER_API_KEY / DRIVER_BASE_URL from env

  // DRIVER_DEBUG=1 dumps every raw event so we can see the real wire fields.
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
    final data = done?.data ?? const [];
    if (data.isNotEmpty) {
      print('\n[data]');
      for (final d in data) {
        print('  ${d.varName} (${d.label}): ${d.value.length} chars');
      }
    }
  } on DriverException catch (e) {
    // `fatal` fails run() with the error category as the message.
    stderr.writeln('\nfatal: ${e.message}');
    exit(1);
  } finally {
    driver.dispose();
  }
}
