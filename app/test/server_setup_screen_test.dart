import 'package:flutter/material.dart';
import 'package:flutter_singbox_client/flutter_singbox_client.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:viva_la_resistance/app_config.dart';
import 'package:viva_la_resistance/engine_paths.dart';
import 'package:viva_la_resistance/server_setup_screen.dart';
import 'package:viva_la_resistance/vpn_controller.dart';

void main() {
  testWidgets('TV setup shows import actions before the form fields',
      (tester) async {
    final controller = VpnController(
      client: SingboxClient(),
      paths: const EnginePaths(
        base: '/tmp/viva',
        working: '/tmp/viva/working',
        temp: '/tmp',
      ),
      config: AppConfig.defaults(),
    );

    await tester.pumpWidget(MaterialApp(
      home: ServerSetupScreen(
        controller: controller,
        requiredSetup: true,
      ),
    ));

    // A TV remote must be able to reach import without scrolling 7 fields.
    expect(find.text('Импорт / экспорт настроек'), findsOneWidget);
    for (final label in [
      'Из буфера',
      'Из Загрузок',
      'Выбрать файл',
      'Экспорт',
      'Копировать JSON',
      'Вставить JSON вручную',
    ]) {
      expect(find.text(label), findsOneWidget, reason: 'missing $label');
    }

    final panelTop = tester.getTopLeft(
      find.text('Импорт / экспорт настроек'),
    ).dy;
    final firstFieldTop = tester.getTopLeft(
      find.text('Адрес сервера'),
    ).dy;
    expect(panelTop, lessThan(firstFieldTop));
  });
}
