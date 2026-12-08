import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show TextInputFormatter;

import '../l10n/extra.dart';
import '../l10n/strings.dart';

/// One input of a form dialog ([showForm]).
class PromptField {
  const PromptField({
    this.key,
    required this.label,
    this.hint,
    this.helper,
    this.initial = '',
    this.secret = false,
    this.keyboard,
    this.ltr,
    this.lines = 1,
    this.maxLines,
    this.code = false,
    this.formatters,
    this.resetTo,
    this.resetLabel,
  });

  /// Finds the field in a test.
  final Key? key;

  /// The name of the field, shown inside it and above it once it has text; null for a field that has only a hint.
  final String? label;

  /// A grey example inside the empty field.
  final String? hint;

  /// A short muted line under the field (the problem replaces it while there is one).
  final String? helper;
  final String initial;

  /// A password or a key: hidden, with a button to show it, no suggestions.
  final bool secret;
  final TextInputType? keyboard;

  /// Whether the text is written left to right whatever the language of the app is (an address, a key, a number).
  /// Null decides by itself: a secret, a code, a number, an address or an e-mail are.
  final bool? ltr;

  /// The height of the field in lines: more than one makes a box for longer text (Enter then starts a new line).
  final int lines;

  /// The most lines the box grows to (null: [lines] + 5, or no limit for one line).
  final int? maxLines;

  /// A short code (a pairing code, a CAPTCHA): large, centred and spaced.
  final bool code;
  final List<TextInputFormatter>? formatters;

  /// With [resetLabel]: a small button under the field that puts this text back in it (a default).
  final String? resetTo;
  final String? resetLabel;

  bool get _ltr =>
      ltr ??
      (secret ||
          code ||
          keyboard == TextInputType.number ||
          keyboard == TextInputType.url ||
          keyboard == TextInputType.emailAddress ||
          keyboard == TextInputType.visiblePassword);
}

/// What is wrong with the answers of a form: the sentence, and the field it is shown under (null: the last one).
class PromptProblem {
  const PromptProblem(this.text, {this.field});

  final String text;

  /// The index in the list of fields.
  final int? field;
}

/// Asks for one line of text (a password, a port, a number) in a dialog that says what it is for: an
/// icon, a title, a sentence of explanation, a labelled field and the way to confirm.
///
/// [check] is asked when the user confirms: it returns the text of a problem (shown under the field,
/// and the dialog stays open) or null when the answer is fine. It may take a while (a password that
/// is tried on a file): the button shows that it is working. The result is what was typed, or null
/// when the dialog was cancelled. For more than one field, or a picture, see [showForm].
Future<String?> showPrompt(
  BuildContext context, {
  required String title,
  required String label,
  IconData? icon,
  String? message,
  String? hint,
  String? helper,
  String initial = '',
  bool secret = false,
  TextInputType? keyboard,
  String? confirm,
  Future<String?> Function(String value)? check,
  bool? ltr,
  int lines = 1,
  bool code = false,
  Widget? extra,
}) async {
  final values = await showForm(
    context,
    title: title,
    icon: icon,
    message: message,
    confirm: confirm,
    extra: extra,
    fields: [
      PromptField(
        label: label,
        hint: hint,
        helper: helper,
        initial: initial,
        secret: secret,
        keyboard: keyboard,
        ltr: ltr,
        lines: lines,
        code: code,
      ),
    ],
    check: check == null
        ? null
        : (v) async {
            final problem = await check(v.first);
            return problem == null ? null : PromptProblem(problem);
          },
  );
  return values?.first;
}

/// A dialog with one or more fields, in the look of the app: a round badge with [icon], the [title], the [message] in a
/// muted style, then [extra] (a picture, a note), the [fields], [below], and two buttons side by side. Enter in the last
/// single-line field confirms. It scrolls when the screen is small or the keyboard is open, and is at most 440 wide.
///
/// The result is the text of every field, in order, or null when the dialog was cancelled. [check] is asked when the user
/// confirms; it returns what is wrong (shown under its field, the dialog stays) or null to close with the answers. While it
/// runs the confirm button shows that it works and the fields are locked.
Future<List<String>?> showForm(
  BuildContext context, {
  required String title,
  required List<PromptField> fields,
  IconData? icon,
  String? message,
  Widget? extra,
  Widget? below,
  String? confirm,
  String? cancel,
  Key? confirmKey,
  Future<PromptProblem?> Function(List<String> values)? check,
}) {
  return showDialog<List<String>>(
    context: context,
    builder: (_) => _FormDialog(
      title: title,
      icon: icon,
      message: message,
      extra: extra,
      below: below,
      fields: fields,
      confirm: confirm,
      cancel: cancel,
      confirmKey: confirmKey,
      check: check,
    ),
  );
}

/// The look of every simple dialog: a round badge with [icon], the [title], the [message] in a muted style, [child]
/// (the fields, a list, a picture) and [actions] under it (see [PromptButtons]). Rounded, at most 440 wide, scrolls
/// when it does not fit. For a dialog whose content is not a form.
class PromptShell extends StatelessWidget {
  const PromptShell({super.key, required this.title, this.icon, this.message, this.child, this.actions});

  final String title;
  final IconData? icon;
  final String? message;
  final Widget? child;
  final Widget? actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return AlertDialog(
      scrollable: true,
      backgroundColor: scheme.surfaceContainerHigh,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      contentPadding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
      content: ConstrainedBox(
        // As wide as 440; on a narrower screen the dialog's own limit makes it narrower.
        constraints: const BoxConstraints(minWidth: 440, maxWidth: 440),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (icon != null) ...[
              Center(
                child: Container(
                  width: 56,
                  height: 56,
                  decoration: BoxDecoration(color: scheme.primaryContainer, shape: BoxShape.circle),
                  child: Icon(icon, size: 28, color: scheme.onPrimaryContainer),
                ),
              ),
              const SizedBox(height: 16),
            ],
            Semantics(
              header: true,
              child: Text(title,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700)),
            ),
            if (message != null) ...[
              const SizedBox(height: 8),
              Text(message!,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant, height: 1.45)),
            ],
            if (child != null) ...[const SizedBox(height: 20), child!],
            if (actions != null) ...[const SizedBox(height: 24), actions!],
          ],
        ),
      ),
    );
  }
}

/// Two full-width buttons side by side: the way out and the way on. [onConfirm] null shows the confirm button off;
/// [busy] shows a spinner in it and locks the other. [destructive] makes the confirm button red (a deletion).
class PromptButtons extends StatelessWidget {
  const PromptButtons({
    super.key,
    this.cancel,
    this.confirm,
    required this.onCancel,
    required this.onConfirm,
    this.busy = false,
    this.destructive = false,
    this.confirmKey,
  });

  final Key? confirmKey;
  final String? cancel, confirm;
  final VoidCallback? onCancel;
  final VoidCallback? onConfirm;
  final bool busy;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    // A screen with no app strings above it (a bare test app) still gets English buttons.
    final t = S.forcedLanguage == null ? (Localizations.of<S>(context, S) ?? const SEn()) : S.of(context);
    final scheme = Theme.of(context).colorScheme;
    const size = Size.fromHeight(48);
    return Row(children: [
      Expanded(
        child: OutlinedButton(
          style: OutlinedButton.styleFrom(minimumSize: size),
          onPressed: busy ? null : onCancel,
          child: Text(cancel ?? t.cancel),
        ),
      ),
      const SizedBox(width: 12),
      Expanded(
        child: FilledButton(
          key: confirmKey,
          style: FilledButton.styleFrom(
            minimumSize: size,
            backgroundColor: destructive ? scheme.error : null,
            foregroundColor: destructive ? scheme.onError : null,
          ),
          onPressed: busy ? null : onConfirm,
          child: busy
              ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
              : Text(confirm ?? t.ok),
        ),
      ),
    ]);
  }
}

/// Asks a yes or no question (a deletion, a reset) in the look of the other dialogs. True when confirmed.
/// [destructive] makes the confirm button red.
Future<bool> showConfirm(
  BuildContext context, {
  required String title,
  String? message,
  IconData? icon,
  String? confirm,
  String? cancel,
  bool destructive = false,
  Key? confirmKey,
}) async {
  final answer = await showDialog<bool>(
    context: context,
    builder: (dialog) => PromptShell(
      title: title,
      icon: icon,
      message: message,
      actions: PromptButtons(
        cancel: cancel,
        confirm: confirm,
        destructive: destructive,
        confirmKey: confirmKey,
        onCancel: () => Navigator.pop(dialog, false),
        onConfirm: () => Navigator.pop(dialog, true),
      ),
    ),
  );
  return answer ?? false;
}

class _FormDialog extends StatefulWidget {
  const _FormDialog({
    required this.title,
    required this.fields,
    this.icon,
    this.message,
    this.extra,
    this.below,
    this.confirm,
    this.cancel,
    this.confirmKey,
    this.check,
  });

  final Key? confirmKey;
  final String title;
  final List<PromptField> fields;
  final IconData? icon;
  final String? message, confirm, cancel;
  final Widget? extra, below;
  final Future<PromptProblem?> Function(List<String> values)? check;

  @override
  State<_FormDialog> createState() => _FormDialogState();
}

class _FormDialogState extends State<_FormDialog> {
  late final _controllers = [
    for (final f in widget.fields)
      TextEditingController(text: f.initial)..selection = TextSelection(baseOffset: 0, extentOffset: f.initial.length),
  ];
  late final _hidden = [for (final f in widget.fields) f.secret];
  PromptProblem? _problem;
  bool _working = false;

  @override
  void dispose() {
    for (final c in _controllers) {
      c.dispose();
    }
    super.dispose();
  }

  /// The field the problem is shown under.
  int? get _problemField {
    final p = _problem;
    if (p == null) return null;
    return (p.field ?? widget.fields.length - 1).clamp(0, widget.fields.length - 1);
  }

  Future<void> _submit() async {
    if (_working) return;
    final values = [for (final c in _controllers) c.text];
    final check = widget.check;
    if (check == null) {
      Navigator.pop(context, values);
      return;
    }
    setState(() {
      _working = true;
      _problem = null;
    });
    final problem = await check(values);
    if (!mounted) return;
    if (problem == null) {
      Navigator.pop(context, values);
    } else {
      setState(() {
        _working = false;
        _problem = problem;
      });
    }
  }

  Widget _field(int i) {
    final f = widget.fields[i];
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final last = i == widget.fields.length - 1;
    final multi = f.lines > 1;
    final error = _problemField == i ? _problem!.text : null;
    final radius = BorderRadius.circular(16);
    OutlineInputBorder border(Color color, double width) =>
        OutlineInputBorder(borderRadius: radius, borderSide: BorderSide(color: color, width: width));
    final field = TextField(
      key: f.key,
      controller: _controllers[i],
      autofocus: i == 0,
      obscureText: _hidden[i],
      enabled: !_working,
      keyboardType: multi ? TextInputType.multiline : f.keyboard,
      minLines: multi ? f.lines : 1,
      maxLines: f.secret ? 1 : (multi ? (f.maxLines ?? f.lines + 5) : 1),
      textInputAction: multi ? TextInputAction.newline : (last ? TextInputAction.done : TextInputAction.next),
      textDirection: f._ltr ? TextDirection.ltr : null,
      textAlign: f.code ? TextAlign.center : TextAlign.start,
      autocorrect: !f.secret && f._ltr == false,
      enableSuggestions: !f.secret && f._ltr == false,
      inputFormatters: f.formatters,
      style: f.code
          ? theme.textTheme.headlineSmall?.copyWith(letterSpacing: 8, fontWeight: FontWeight.w700, fontFamily: 'monospace')
          : (multi && f._ltr ? const TextStyle(fontFamily: 'monospace', fontSize: 13) : null),
      onChanged: (_) {
        if (_problem != null) setState(() => _problem = null);
      },
      onSubmitted: multi
          ? null
          : (_) {
              if (last) _submit();
            },
      decoration: InputDecoration(
        labelText: f.label,
        hintText: f.hint,
        hintTextDirection: f._ltr ? TextDirection.ltr : null,
        helperText: f.helper,
        helperMaxLines: 3,
        errorText: error,
        errorMaxLines: 4,
        filled: true,
        fillColor: scheme.surfaceContainerHighest,
        floatingLabelAlignment: f.code ? FloatingLabelAlignment.center : null,
        contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
        border: border(Colors.transparent, 0),
        enabledBorder: border(Colors.transparent, 0),
        disabledBorder: border(Colors.transparent, 0),
        focusedBorder: border(scheme.primary, 2),
        errorBorder: border(scheme.error, 1.5),
        focusedErrorBorder: border(scheme.error, 2),
        suffixIcon: f.secret
            ? IconButton(
                tooltip: tr(context, _hidden[i] ? 'a11yShowPassword' : 'a11yHidePassword'),
                icon: Icon(_hidden[i] ? Icons.visibility_outlined : Icons.visibility_off_outlined),
                onPressed: () => setState(() => _hidden[i] = !_hidden[i]),
              )
            : null,
      ),
    );
    if (f.resetTo == null || f.resetLabel == null) return field;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      field,
      Align(
        alignment: AlignmentDirectional.centerStart,
        child: TextButton.icon(
          icon: const Icon(Icons.restart_alt, size: 18),
          label: Text(f.resetLabel!),
          onPressed: _working ? null : () => setState(() => _controllers[i].text = f.resetTo!),
        ),
      ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return PromptShell(
      title: widget.title,
      icon: widget.icon,
      message: widget.message,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (widget.extra != null) ...[widget.extra!, const SizedBox(height: 16)],
          for (final i in List.generate(widget.fields.length, (i) => i)) ...[
            if (i > 0) const SizedBox(height: 14),
            _field(i),
          ],
          if (widget.below != null) ...[const SizedBox(height: 16), widget.below!],
        ],
      ),
      actions: PromptButtons(
        cancel: widget.cancel,
        confirm: widget.confirm,
        busy: _working,
        confirmKey: widget.confirmKey,
        onCancel: () => Navigator.pop(context),
        onConfirm: _submit,
      ),
    );
  }
}
