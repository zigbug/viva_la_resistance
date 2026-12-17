import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

import 'app_config.dart';
import 'vpn_controller.dart';
import 'vps_setup_guide_screen.dart';

const _configFileName = 'viva_config.json';

class ServerSetupScreen extends StatefulWidget {
  const ServerSetupScreen({
    super.key,
    required this.controller,
    required this.requiredSetup,
    this.onConfigured,
  });

  final VpnController controller;
  final bool requiredSetup;
  final VoidCallback? onConfigured;

  @override
  State<ServerSetupScreen> createState() => _ServerSetupScreenState();
}

class _ServerSetupScreenState extends State<ServerSetupScreen> {
  final _formKey = GlobalKey<FormState>();
  late final TextEditingController _address;
  late final TextEditingController _port;
  late final TextEditingController _uuid;
  late final TextEditingController _flow;
  late final TextEditingController _serverName;
  late final TextEditingController _publicKey;
  late final TextEditingController _shortId;

  // TV Input: a file picker usually opens no document UI on a TV box.
  // These give three deterministic alternatives that need no external app.
  final TextEditingController _configPath = TextEditingController();
  final TextEditingController _pasteJson = TextEditingController();
  bool _pasteExpanded = false;
  List<String> _exportPaths = const [];
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    final c = widget.controller.config;
    _address = TextEditingController(text: c.address);
    _port = TextEditingController(text: c.port.toString());
    _uuid = TextEditingController(text: c.uuid);
    _flow = TextEditingController(text: c.flow);
    _serverName = TextEditingController(text: c.serverName);
    _publicKey = TextEditingController(text: c.realityPublicKey);
    _shortId = TextEditingController(text: c.realityShortId);
  }

  @override
  void dispose() {
    _address.dispose();
    _port.dispose();
    _uuid.dispose();
    _flow.dispose();
    _serverName.dispose();
    _publicKey.dispose();
    _shortId.dispose();
    _configPath.dispose();
    _pasteJson.dispose();
    super.dispose();
  }

  AppConfig _draftFromForm() {
    final port = int.tryParse(_port.text.trim());
    return widget.controller.config.copyWithServer(
      address: _address.text.trim(),
      port: port ?? widget.controller.config.port,
      uuid: _uuid.text.trim(),
      flow: _flow.text.trim(),
      serverName: _serverName.text.trim(),
      realityPublicKey: _publicKey.text.trim(),
      realityShortId: _shortId.text.trim(),
    );
  }

  void _applyConfigToForm(AppConfig c) {
    _address.text = c.address;
    _port.text = c.port.toString();
    _uuid.text = c.uuid;
    _flow.text = c.flow;
    _serverName.text = c.serverName;
    _publicKey.text = c.realityPublicKey;
    _shortId.text = c.realityShortId;
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      final draft = _draftFromForm();
      final err = draft.serverValidationError();
      if (err != null) {
        setState(() => _error = err);
        return;
      }
      await draft.saveServer(widget.controller.paths.base);
      widget.controller.updateConfig(draft);
      if (!mounted) return;
      if (widget.requiredSetup) {
        widget.onConfigured?.call();
      } else {
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (mounted) setState(() => _error = e.toString());
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  // ── Import ────────────────────────────────────────────────────────────────

  /// Single place that checks and applies imported JSON, whatever its source.
  Future<bool> _applyJson(String raw, String source) async {
    try {
      final decoded = jsonDecode(raw.trim());
      if (decoded is! Map) {
        setState(() => _error = 'Файл должен содержать JSON-объект.');
        return false;
      }
      final map = Map<String, dynamic>.from(decoded);
      final imported = AppConfig.fromJson({
        ...widget.controller.config.toJson(),
        ...map,
      });
      final err = imported.serverValidationError();
      if (err != null) {
        setState(() => _error = 'Импортированный конфиг некорректен: $err');
        return false;
      }
      _applyConfigToForm(imported);
      if (!mounted) return true;
      setState(() => _error = null);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Конфиг импортирован ($source). Нажмите «Сохранить».')),
      );
      return true;
    } catch (e) {
      if (mounted) setState(() => _error = 'Не удалось импортировать ($source): $e');
      return false;
    }
  }

  Future<void> _importFromClipboard() async {
    setState(() => _error = null);
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text?.trim() ?? '';
      if (text.isEmpty) {
        setState(() => _error = 'Буфер обмена пуст. Скопируйте JSON конфига '
            'на телефоне/компьютере или вставьте текст в поле ниже.');
        return;
      }
      _pasteJson.text = text;
      await _applyJson(text, 'буфер обмена');
    } catch (e) {
      if (mounted) setState(() => _error = 'Буфер обмена недоступен: $e');
    }
  }

  Future<void> _importFromPath([String? path]) async {
    final target = (path ?? _configPath.text).trim();
    if (target.isEmpty) {
      setState(() => _error = 'Укажите путь к JSON-файлу.');
      return;
    }
    setState(() => _error = null);
    try {
      final file = File(target);
      if (!await file.exists()) {
        setState(() => _error = 'Файл не найден: $target');
        return;
      }
      await _applyJson(await file.readAsString(), target);
    } catch (e) {
      if (mounted) setState(() => _error = 'Не удалось прочитать $target: $e');
    }
  }

  /// Looks for an exported config in predictable, always-accessible places.
  /// Works even when the TV has no file manager / SAF document UI.
  Future<void> _importFromKnownFolder() async {
    setState(() => _error = null);
    final candidates = <String>[
      p.join(widget.controller.paths.base, _configFileName),
    ];
    for (final getter in <Future<Directory?> Function()>[
      getApplicationDocumentsDirectory,
      getTemporaryDirectory,
      getExternalStorageDirectory,
    ]) {
      try {
        final dir = await getter();
        if (dir != null) candidates.add(p.join(dir.path, _configFileName));
      } catch (_) {
        // Some TV firmware denies external storage — other candidates remain.
      }
    }
    candidates.addAll(const [
      '/sdcard/Download/viva_config.json',
      '/storage/emulated/0/Download/viva_config.json',
      '/sdcard/viva_config.json',
    ]);

    for (final path in candidates.toSet()) {
      try {
        final file = File(path);
        if (!await file.exists()) continue;
        final raw = await file.readAsString();
        if (await _applyJson(raw, path)) return;
        return; // File exists but is invalid — report that, don't try others.
      } catch (_) {
        // Unreadable candidate — try the next one.
      }
    }
    if (!mounted) return;
    setState(() => _error =
        'Не нашёл $_configFileName в доступных папках. '
        'Положите файл в Загрузки или используйте «Вставить JSON»/«Из буфера».');
  }

  Future<void> _importViaPicker() async {
    setState(() => _error = null);
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['json', 'txt', 'conf', 'config'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final picked = result.files.single;
      final raw = picked.bytes != null
          ? utf8.decode(picked.bytes!, allowMalformed: true)
          : picked.path != null
              ? await File(picked.path!).readAsString()
              : null;
      if (raw == null) {
        setState(() => _error = 'Не удалось прочитать выбранный файл.');
        return;
      }
      await _applyJson(raw, 'файла');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = 'Выбор файла на ТВ часто недоступен '
          '(нет приложения «Файлы»). Используйте «Вставить JSON», '
          '«Из буфера» или укажите путь. Ошибка: $e');
    }
  }

  // ── Export ────────────────────────────────────────────────────────────────

  Future<void> _exportConfig() async {
    setState(() => _error = null);
    final draft = _draftFromForm();
    final err = draft.serverValidationError();
    if (err != null) {
      setState(() => _error = 'Перед экспортом заполните конфиг: $err');
      return;
    }
    final jsonText = const JsonEncoder.withIndent('  ').convert(draft.toJson());
    final dirs = <Directory>[Directory(widget.controller.paths.base)];
    for (final getter in <Future<Directory> Function()>[
      getApplicationDocumentsDirectory,
      getTemporaryDirectory,
    ]) {
      try {
        dirs.add(await getter());
      } catch (_) {}
    }
    try {
      final external = await getExternalStorageDirectory();
      if (external != null) dirs.add(external);
    } catch (_) {}

    final written = <String>[];
    for (final dir in dirs) {
      try {
        final file = File(p.join(dir.path, _configFileName));
        await file.writeAsString(jsonText);
        written.add(file.path);
      } catch (_) {}
    }
    try {
      await Clipboard.setData(ClipboardData(text: jsonText));
    } catch (_) {}

    if (!mounted) return;
    setState(() => _exportPaths = written);

    // Sharing is a bonus: most TV boxes have no share target, and a failure
    // here must not hide the fact that the file was written and copied.
    if (written.isNotEmpty) {
      try {
        await Share.shareXFiles([
          XFile(written.last, mimeType: 'application/json', name: _configFileName),
        ], subject: 'Viva la Resistance config');
      } catch (_) {}
    }
  }

  Future<void> _copyConfig() async {
    final draft = _draftFromForm();
    final err = draft.serverValidationError();
    if (err != null) {
      setState(() => _error = 'Перед копированием заполните конфиг: $err');
      return;
    }
    final jsonText = const JsonEncoder.withIndent('  ').convert(draft.toJson());
    try {
      await Clipboard.setData(ClipboardData(text: jsonText));
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('JSON скопирован в буфер обмена')),
      );
    } catch (e) {
      if (mounted) setState(() => _error = 'Не удалось скопировать: $e');
    }
  }

  // ── UI ────────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final wide = MediaQuery.sizeOf(context).width >= 900;
    final body = SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: wide ? 1040 : 560),
          child: SingleChildScrollView(
            padding: EdgeInsets.fromLTRB(wide ? 32 : 20, 12, wide ? 32 : 20, 28),
            child: Form(
              key: _formKey,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: () {
                        Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const VpsSetupGuideScreen(),
                          ),
                        );
                      },
                      icon: const Icon(Icons.menu_book_outlined),
                      label: const Text('Инструкция по настройке VPS'),
                    ),
                  ),
                  const SizedBox(height: 12),
                  _buildImportPanel(theme),
                  const SizedBox(height: 16),
                  if (widget.requiredSetup) ...[
                    Icon(
                      Icons.dns_outlined,
                      size: wide ? 48 : 56,
                      color: theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Настройка сервера',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      'Укажите параметры вашего VPS (VLESS + Reality). '
                      'Эти данные хранятся только на устройстве.',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 20),
                  ] else
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        'Параметры VPS (VLESS + Reality). Изменения применятся при следующем подключении.',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  _buildFields(wide),
                  if (_error != null) ...[
                    const SizedBox(height: 14),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: theme.colorScheme.errorContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _error!,
                        style: TextStyle(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 20),
                  FilledButton.icon(
                    onPressed: _saving ? null : _save,
                    icon: _saving
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.save_outlined),
                    label: const Text('Сохранить'),
                  ),
                  if (!widget.requiredSetup) ...[
                    const SizedBox(height: 8),
                    TextButton(
                      onPressed: _saving
                          ? null
                          : () => Navigator.of(context).pop(false),
                      child: const Text('Отмена'),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );

    if (widget.requiredSetup) {
      return Scaffold(
        appBar: AppBar(title: const Text('Viva la Resistance')),
        body: body,
      );
    }
    return Scaffold(
      appBar: AppBar(title: const Text('Сервер')),
      body: body,
    );
  }

  Widget _buildImportPanel(ThemeData theme) {
    return Card(
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.file_open_outlined,
                    size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text('Импорт / экспорт настроек',
                    style: theme.textTheme.titleSmall),
              ],
            ),
            const SizedBox(height: 10),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                OutlinedButton.icon(
                  onPressed: _saving ? null : _importFromClipboard,
                  icon: const Icon(Icons.content_paste_go_outlined),
                  label: const Text('Из буфера'),
                ),
                OutlinedButton.icon(
                  onPressed: _saving ? null : _importFromKnownFolder,
                  icon: const Icon(Icons.folder_open_outlined),
                  label: const Text('Из Загрузок'),
                ),
                OutlinedButton.icon(
                  onPressed: _saving ? null : _importViaPicker,
                  icon: const Icon(Icons.file_open_outlined),
                  label: const Text('Выбрать файл'),
                ),
                OutlinedButton.icon(
                  onPressed: _saving ? null : _exportConfig,
                  icon: const Icon(Icons.ios_share_outlined),
                  label: const Text('Экспорт'),
                ),
                OutlinedButton.icon(
                  onPressed: _saving ? null : _copyConfig,
                  icon: const Icon(Icons.copy_outlined),
                  label: const Text('Копировать JSON'),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _configPath,
              decoration: InputDecoration(
                labelText: 'Путь к JSON (например /sdcard/Download/viva_config.json)',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: IconButton(
                  tooltip: 'Импортировать по пути',
                  icon: const Icon(Icons.file_open_outlined),
                  onPressed: _saving ? null : () => _importFromPath(),
                ),
              ),
            ),
            const SizedBox(height: 4),
            TextButton.icon(
              onPressed: () =>
                  setState(() => _pasteExpanded = !_pasteExpanded),
              icon: const Icon(Icons.text_snippet_outlined),
              label: Text(_pasteExpanded
                  ? 'Скрыть поле JSON'
                  : 'Вставить JSON вручную'),
            ),
            if (_pasteExpanded) ...[
              TextField(
                controller: _pasteJson,
                maxLines: 6,
                keyboardType: TextInputType.multiline,
                decoration: const InputDecoration(
                  labelText: 'JSON конфига',
                  border: OutlineInputBorder(),
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: FilledButton.tonalIcon(
                  onPressed: _saving
                      ? null
                      : () => _applyJson(_pasteJson.text, 'вставленного JSON'),
                  icon: const Icon(Icons.check),
                  label: const Text('Применить JSON'),
                ),
              ),
            ],
            if (_exportPaths.isNotEmpty) ...[
              const SizedBox(height: 10),
              Text('Файл сохранён. Он также скопирован в буфер обмена:',
                  style: theme.textTheme.bodySmall),
              for (final path in _exportPaths)
                SelectableText(path, style: theme.textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildFields(bool wide) {
    final address = _field(
      _address,
      'Адрес сервера',
      hint: 'IP или домен VPS',
      icon: Icons.language,
      keyboard: TextInputType.url,
    );
    final port = _field(
      _port,
      'Порт',
      hint: '443',
      icon: Icons.numbers,
      keyboard: TextInputType.number,
      formatters: [FilteringTextInputFormatter.digitsOnly],
    );
    final uuid = _field(
      _uuid,
      'UUID',
      hint: 'xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx',
      icon: Icons.fingerprint,
      keyboard: TextInputType.text,
    );
    final flow = _field(
      _flow,
      'Flow',
      hint: 'xtls-rprx-vision',
      icon: Icons.route_outlined,
    );
    final serverName = _field(
      _serverName,
      'SNI / server_name',
      hint: 'example.com',
      icon: Icons.badge_outlined,
      keyboard: TextInputType.url,
    );
    final publicKey = _field(
      _publicKey,
      'Reality public key',
      hint: 'публичный ключ',
      icon: Icons.vpn_key_outlined,
    );
    final shortId = _field(
      _shortId,
      'Reality short id',
      hint: 'short id',
      icon: Icons.tag,
    );

    if (!wide) {
      return Column(
        children: [
          address,
          const SizedBox(height: 12),
          port,
          const SizedBox(height: 12),
          uuid,
          const SizedBox(height: 12),
          flow,
          const SizedBox(height: 12),
          serverName,
          const SizedBox(height: 12),
          publicKey,
          const SizedBox(height: 12),
          shortId,
        ],
      );
    }

    // TV: fewer rows to navigate with the D-pad.
    return Column(
      children: [
        Row(children: [
          Expanded(child: address),
          const SizedBox(width: 16),
          Expanded(child: port),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: uuid),
          const SizedBox(width: 16),
          Expanded(child: flow),
        ]),
        const SizedBox(height: 12),
        Row(children: [
          Expanded(child: serverName),
          const SizedBox(width: 16),
          Expanded(child: shortId),
        ]),
        const SizedBox(height: 12),
        publicKey,
      ],
    );
  }

  Widget _field(
    TextEditingController c,
    String label, {
    String? hint,
    IconData? icon,
    TextInputType? keyboard,
    List<TextInputFormatter>? formatters,
  }) {
    return TextFormField(
      controller: c,
      keyboardType: keyboard,
      inputFormatters: formatters,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        prefixIcon: icon != null ? Icon(icon) : null,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
        isDense: true,
      ),
    );
  }
}
