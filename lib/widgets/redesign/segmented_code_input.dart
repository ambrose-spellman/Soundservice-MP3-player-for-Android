import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../theme/redesign_tokens.dart';

/// Ввод кода безопасности из 6 симоволов в отдельных клетках (формат XXX-XXX),
/// как на экране авторизации нового дизайна.
class SegmentedCodeInput extends StatefulWidget {
  const SegmentedCodeInput({
    super.key,
    required this.onChanged,
    this.hasError = false,
    this.length = 6,
    this.onCompleted,
  });

  final ValueChanged<String> onChanged;

  /// Все клетки заполнены (вызывается на каждое изменение, после которого
  /// код полный). Экран входа переводит фокус на кнопку — на телефоне это
  /// прячет клавиатуру, на ТВ кнопка сразу под OK пульта.
  final ValueChanged<String>? onCompleted;
  final bool hasError;
  final int length;

  /// onCompleted — только когда код СТАЛ полным вводом в ПОСЛЕДНЮЮ клетку
  /// (обычный ввод по порядку). Раньше он звался на каждое изменение уже
  /// полного кода, и исправление символа в середине (клетка держит один
  /// символ: стереть → ввести заново) уводило фокус на кнопку «Запустить
  /// плеер», на телефоне ещё и пряча клавиатуру — дальше исправлять было
  /// нельзя без повторного тапа.
  @visibleForTesting
  static bool shouldFireCompleted({
    required String previous,
    required String current,
    required int length,
    required int editedIndex,
  }) =>
      current.length == length &&
      previous.length < length &&
      editedIndex == length - 1;

  @override
  State<SegmentedCodeInput> createState() => _SegmentedCodeInputState();
}

class _SegmentedCodeInputState extends State<SegmentedCodeInput> {
  late final List<TextEditingController> _controllers;
  late final List<FocusNode> _focusNodes;

  @override
  void initState() {
    super.initState();
    _controllers = List.generate(widget.length, (_) => TextEditingController());
    _focusNodes = List.generate(widget.length, (_) => FocusNode());
    for (var i = 0; i < widget.length; i++) {
      _focusNodes[i].addListener(() {
        if (_focusNodes[i].hasFocus) {
          setState(() => _focusedIndex = i);
        } else if (_focusedIndex == i) {
          setState(() => _focusedIndex = -1);
        }
      });
    }
  }

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    for (final f in _focusNodes) {
      f.dispose();
    }
    super.dispose();
  }

  int _focusedIndex = -1;

  String get _combinedCode => _controllers.map((c) => c.text).join();

  /// Код на момент предыдущего изменения — чтобы ловить именно переход
  /// "неполный → полный".
  String _lastCode = '';


  void _handleChanged(int index, String value) {
    if (value.isNotEmpty && index < widget.length - 1) {
      _focusNodes[index + 1].requestFocus();
    }
    final code = _combinedCode;
    final previous = _lastCode;
    _lastCode = code;
    widget.onChanged(code);
    if (SegmentedCodeInput.shouldFireCompleted(
      previous: previous,
      current: code,
      length: widget.length,
      editedIndex: index,
    )) {
      widget.onCompleted?.call(code);
    }
  }

  void _handleBackspace(int index) {
    if (_controllers[index].text.isEmpty && index > 0) {
      _focusNodes[index - 1].requestFocus();
      _controllers[index - 1].clear();
      _lastCode = _combinedCode;
      widget.onChanged(_lastCode);
    }
  }

  Color _borderColorFor(int index) {
    if (widget.hasError) return RColors.errorBorder;
    return index == _focusedIndex ? RColors.borderStrong : RColors.border;
  }

  @override
  Widget build(BuildContext context) {
    // 6 клеток по 48 + разделитель ≈ 340px — на узких телефонах (320–360dp
    // с полями 16) не влезает. scaleDown уменьшает только при нехватке места.
    return FittedBox(
      fit: BoxFit.scaleDown,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: List.generate(widget.length, (index) {
          final children = <Widget>[
            _CodeBox(
              controller: _controllers[index],
              focusNode: _focusNodes[index],
              autofocus: index == 0,
              borderColor: _borderColorFor(index),
              onChanged: (v) => _handleChanged(index, v),
              onBackspace: () => _handleBackspace(index),
            ),
          ];
          // Разделитель после первой половины символов (XXX-XXX).
          if (index == (widget.length ~/ 2) - 1 && index != widget.length - 1) {
            children.add(
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: RSpacing.lg),
                child: Text('-', style: RText.codeSeparator),
              ),
            );
          } else if (index != widget.length - 1) {
            children.add(const SizedBox(width: RSpacing.xs));
          }
          return Row(mainAxisSize: MainAxisSize.min, children: children);
        }),
      ),
    );
  }
}

class _CodeBox extends StatelessWidget {
  const _CodeBox({
    required this.controller,
    required this.focusNode,
    required this.autofocus,
    required this.borderColor,
    required this.onChanged,
    required this.onBackspace,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool autofocus;
  final Color borderColor;
  final ValueChanged<String> onChanged;
  final VoidCallback onBackspace;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        borderRadius: RRadius.smBr,
        border: Border.all(color: borderColor, width: 1),
      ),
      child: Focus(
        // Событие всплывает от TextField к этому Focus, если поле само его
        // не обработало (EditableText игнорирует backspace на пустом поле) —
        // так и переходим к предыдущей клетке.
        onKeyEvent: (node, event) {
          if (event is KeyDownEvent &&
              event.logicalKey == LogicalKeyboardKey.backspace &&
              controller.text.isEmpty) {
            onBackspace();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: TextField(
          controller: controller,
          focusNode: focusNode,
          autofocus: autofocus,
          maxLength: 1,
          textAlign: TextAlign.center,
          style: RText.codeDigit,
          cursorColor: RColors.accent,
          textCapitalization: TextCapitalization.characters,
          inputFormatters: [
            FilteringTextInputFormatter.allow(RegExp(r'[a-zA-Z0-9]')),
            TextInputFormatter.withFunction(
              (oldValue, newValue) =>
                  newValue.copyWith(text: newValue.text.toUpperCase()),
            ),
          ],
          decoration: const InputDecoration(
            counterText: '',
            filled: false,
            border: InputBorder.none,
            enabledBorder: InputBorder.none,
            focusedBorder: InputBorder.none,
            disabledBorder: InputBorder.none,
            errorBorder: InputBorder.none,
            focusedErrorBorder: InputBorder.none,
            contentPadding: EdgeInsets.zero,
          ),
          onChanged: onChanged,
        ),
      ),
    );
  }
}
