// flutter/lib/common/widgets/key_remap.dart
//
// Key remapping ("key to key"): the user maps a physical key to another
// key, for example Caps Lock to Escape, for remote sessions.
//
// The mappings are stored in LocalConfig under [kKeyRemapLocalConfigKey] as
//   {"enabled": bool, "mappings": [{from, to, fromLabel, toLabel}]}
// `from` and `to` are USB HID usage ids of the keyboard page (the low 16
// bits of PhysicalKeyboardKey.usbHidUsage). src/keyboard/remap.rs reads
// `enabled`, `from` and `to`; the labels are only for display here.

import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:get/get.dart';

import '../../common.dart';
import '../../models/platform_model.dart';

const kKeyRemapLocalConfigKey = 'key-remap';

/// USB HID usage page of keyboard keys. Keys of other pages (media,
/// consumer control) have no keyboard code to send.
const _kKeyboardUsagePage = 0x07;

class KeyRemapping {
  final int from;
  final int to;
  final String fromLabel;
  final String toLabel;

  const KeyRemapping({
    required this.from,
    required this.to,
    required this.fromLabel,
    required this.toLabel,
  });

  static KeyRemapping? fromJson(dynamic json) {
    if (json is! Map) return null;
    final from = json['from'];
    final to = json['to'];
    if (from is! int || to is! int) return null;
    return KeyRemapping(
      from: from,
      to: to,
      fromLabel: json['fromLabel'] as String? ?? keyRemapFallbackLabel(from),
      toLabel: json['toLabel'] as String? ?? keyRemapFallbackLabel(to),
    );
  }

  Map<String, dynamic> toJson() => {
        'from': from,
        'to': to,
        'fromLabel': fromLabel,
        'toLabel': toLabel,
      };
}

String keyRemapFallbackLabel(int usage) =>
    'Key 0x${usage.toRadixString(16).toUpperCase()}';

class KeyRemapModel {
  bool enabled;
  List<KeyRemapping> mappings;

  KeyRemapModel({this.enabled = false, List<KeyRemapping>? mappings})
      : mappings = mappings ?? [];

  static KeyRemapModel load() {
    final raw = bind.mainGetLocalOption(key: kKeyRemapLocalConfigKey);
    if (raw.isEmpty) return KeyRemapModel();
    try {
      final json = jsonDecode(raw);
      if (json is! Map) return KeyRemapModel();
      final list = json['mappings'];
      return KeyRemapModel(
        enabled: json['enabled'] == true,
        mappings: list is List
            ? list.map(KeyRemapping.fromJson).whereType<KeyRemapping>().toList()
            : [],
      );
    } catch (e) {
      debugPrint('Failed to parse key remap config: $e');
      return KeyRemapModel();
    }
  }

  Future<void> save() async {
    await bind.mainSetLocalOption(
      key: kKeyRemapLocalConfigKey,
      value: jsonEncode({
        'enabled': enabled,
        'mappings': mappings.map((m) => m.toJson()).toList(),
      }),
    );
    // Reloads the Rust caches of shortcuts and key remap.
    bind.mainReloadKeyboardShortcuts();
  }

  /// Add [mapping], replacing an existing mapping of the same source key.
  void put(KeyRemapping mapping) {
    mappings.removeWhere((m) => m.from == mapping.from);
    mappings.add(mapping);
  }
}

/// Settings body: the enable toggle, the list of mappings and an Add button.
class KeyRemapSettings extends StatefulWidget {
  const KeyRemapSettings({Key? key}) : super(key: key);

  @override
  State<KeyRemapSettings> createState() => _KeyRemapSettingsState();
}

class _KeyRemapSettingsState extends State<KeyRemapSettings> {
  late KeyRemapModel _model = KeyRemapModel.load();

  Future<void> _update(void Function(KeyRemapModel) change) async {
    change(_model);
    await _model.save();
    setState(() => _model = KeyRemapModel.load());
  }

  Future<void> _add() async {
    final mapping = await showKeyRemapDialog(context);
    if (mapping == null) return;
    await _update((m) => m.put(mapping));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        CheckboxListTile(
          contentPadding: EdgeInsets.zero,
          dense: true,
          controlAffinity: ListTileControlAffinity.leading,
          value: _model.enabled,
          title: Text(translate('Enable key remapping in remote session')),
          onChanged: (v) => _update((m) => m.enabled = v ?? false),
        ),
        if (_model.enabled) ...[
          if (_model.mappings.isEmpty)
            Text(
              translate('No key mappings'),
              style: TextStyle(color: theme.hintColor),
            ).marginOnly(left: 12, bottom: 4),
          for (final m in _model.mappings)
            Row(
              children: [
                _KeyChip(m.fromLabel),
                const Icon(Icons.arrow_forward, size: 16)
                    .marginSymmetric(horizontal: 8),
                _KeyChip(m.toLabel),
                const Spacer(),
                IconButton(
                  tooltip: translate('Delete'),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  onPressed: () => _update(
                      (model) => model.mappings.removeWhere((x) => x.from == m.from)),
                ),
              ],
            ).marginOnly(left: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _add,
              icon: const Icon(Icons.add, size: 18),
              label: Text(translate('Add key mapping')),
            ),
          ).marginOnly(left: 4),
        ],
      ],
    );
  }
}

class _KeyChip extends StatelessWidget {
  final String label;
  const _KeyChip(this.label);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        border: Border.all(color: theme.dividerColor),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(label, style: const TextStyle(fontFamily: 'monospace')),
    );
  }
}

/// A key captured in the dialog.
class _CapturedKey {
  final int usage;
  final String label;
  const _CapturedKey(this.usage, this.label);
}

/// Show the dialog that captures a source key and a target key. Returns
/// null on Cancel.
Future<KeyRemapping?> showKeyRemapDialog(BuildContext context) {
  return showDialog<KeyRemapping>(
    context: context,
    barrierDismissible: false,
    builder: (_) => const _KeyRemapDialog(),
  );
}

class _KeyRemapDialog extends StatefulWidget {
  const _KeyRemapDialog();

  @override
  State<_KeyRemapDialog> createState() => _KeyRemapDialogState();
}

class _KeyRemapDialogState extends State<_KeyRemapDialog> {
  final FocusNode _focusNode = FocusNode();
  _CapturedKey? _from;
  _CapturedKey? _to;
  // Which field the next key press goes to: true for the source key.
  bool _capturingFrom = true;
  String? _unsupported;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _focusNode.requestFocus();
    });
  }

  @override
  void dispose() {
    _focusNode.dispose();
    super.dispose();
  }

  static String _labelOf(KeyEvent event) {
    final label = event.logicalKey.keyLabel;
    if (label.trim().isNotEmpty) {
      return label.length == 1 ? label.toUpperCase() : label;
    }
    return event.physicalKey.debugName ??
        keyRemapFallbackLabel(event.physicalKey.usbHidUsage & 0xFFFF);
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    // Every key is captured, Escape and Tab included, so they can be
    // mapped too. Only the buttons close the dialog.
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final usage = event.physicalKey.usbHidUsage;
    setState(() {
      if ((usage >> 16) != _kKeyboardUsagePage) {
        _unsupported = _labelOf(event);
        return;
      }
      _unsupported = null;
      final key = _CapturedKey(usage & 0xFFFF, _labelOf(event));
      if (_capturingFrom) {
        _from = key;
        _capturingFrom = false;
      } else {
        _to = key;
      }
    });
    return KeyEventResult.handled;
  }

  Widget _field(String title, _CapturedKey? key, bool isFrom) {
    final active = _capturingFrom == isFrom;
    final theme = Theme.of(context);
    return InkWell(
      onTap: () {
        setState(() => _capturingFrom = isFrom);
        _focusNode.requestFocus();
      },
      child: Container(
        width: double.infinity,
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          border: Border.all(
            color: active ? theme.colorScheme.primary : theme.dividerColor,
            width: active ? 2 : 1,
          ),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(translate(title),
                style: TextStyle(fontSize: 12, color: theme.hintColor)),
            const SizedBox(height: 4),
            Text(
              key?.label ??
                  (active ? translate('Press a key...') : translate('Not set')),
              style: const TextStyle(fontSize: 16),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final from = _from;
    final to = _to;
    return AlertDialog(
      title: Text(translate('Add key mapping')),
      content: Focus(
        focusNode: _focusNode,
        autofocus: true,
        onKeyEvent: _onKeyEvent,
        child: SizedBox(
          width: 360,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              _field('Key', from, true),
              const Icon(Icons.arrow_downward).marginSymmetric(vertical: 8),
              _field('Sends', to, false),
              if (_unsupported != null)
                Text(
                  '${translate('This key cannot be mapped')}: $_unsupported',
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ).marginOnly(top: 8),
              if (from != null && to != null && from.usage == to.usage)
                Text(
                  translate('The keys are the same'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ).marginOnly(top: 8),
            ],
          ),
        ),
      ),
      actions: [
        dialogButton('Cancel',
            onPressed: () => Navigator.of(context).pop(), isOutline: true),
        dialogButton('OK',
            onPressed: from != null && to != null && from.usage != to.usage
                ? () => Navigator.of(context).pop(KeyRemapping(
                      from: from.usage,
                      to: to.usage,
                      fromLabel: from.label,
                      toLabel: to.label,
                    ))
                : null),
      ],
    );
  }
}
