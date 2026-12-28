import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';

Future<bool> showGalaxyConfirm(
  BuildContext context, {
  required String title,
  required String message,
  String confirmLabel = '确认',
  String cancelLabel = '取消',
  bool danger = false,
  IconData? icon,
}) async {
  final result = await showDialog<bool>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) => AlertDialog(
      backgroundColor: kDesktopMinimal ? const Color(0xFF131519) : const Color(0xF20E1833),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(kDesktopMinimal ? 18 : 22),
        side: BorderSide(color: (danger ? GColors.coral : GColors.cyan).withValues(alpha: kDesktopMinimal ? 0.16 : 0.35)),
      ),
      titlePadding: const EdgeInsets.fromLTRB(22, 22, 22, 6),
      contentPadding: const EdgeInsets.fromLTRB(22, 8, 22, 8),
      actionsPadding: const EdgeInsets.fromLTRB(22, 8, 22, 18),
      title: Row(
        children: [
          if (kDesktopMinimal)
            Padding(
              padding: const EdgeInsets.only(right: 2),
              child: Icon(icon ?? (danger ? Icons.warning_amber_rounded : Icons.help_outline_rounded),
                  color: danger ? GColors.coral : GColors.cyan, size: 20),
            )
          else
            Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: (danger ? GColors.coral : GColors.cyan).withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: (danger ? GColors.coral : GColors.cyan).withValues(alpha: 0.3)),
              ),
              child: Icon(icon ?? (danger ? Icons.warning_amber_rounded : Icons.help_outline_rounded),
                  color: danger ? GColors.coral : GColors.cyan, size: 20),
            ),
          const SizedBox(width: 12),
          Expanded(child: Text(title, style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700, color: GColors.text))),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: Text(message, style: const TextStyle(fontSize: 13, color: GColors.textSoft, height: 1.6)),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
          child: Text(cancelLabel),
        ),
        GradientButton(
          label: confirmLabel,
          primary: true,
          accent: danger ? GColors.coral : GColors.cyan,
          onPressed: () => Navigator.of(ctx).pop(true),
        ),
      ],
    ),
  );
  return result ?? false;
}

Future<String?> showGalaxyPrompt(
  BuildContext context, {
  required String title,
  String? message,
  String? initialValue,
  String hint = '',
  String confirmLabel = '确定',
  String cancelLabel = '取消',
  int maxLines = 1,
  int? maxLength,
  bool required = true,
}) async {
  final controller = TextEditingController(text: initialValue ?? '');
  final result = await showDialog<String>(
    context: context,
    barrierColor: Colors.black.withValues(alpha: 0.62),
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setState) {
          final value = controller.text.trim();
          final invalid = required && value.isEmpty;
          return AlertDialog(
            backgroundColor: kDesktopMinimal ? const Color(0xFF131519) : const Color(0xF20E1833),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(kDesktopMinimal ? 18 : 22),
              side: BorderSide(color: GColors.cyan.withValues(alpha: kDesktopMinimal ? 0.16 : 0.35)),
            ),
            titlePadding: const EdgeInsets.fromLTRB(22, 22, 22, 6),
            contentPadding: const EdgeInsets.fromLTRB(22, 8, 22, 8),
            actionsPadding: const EdgeInsets.fromLTRB(22, 8, 22, 18),
            title: Text(title, style: const TextStyle(fontSize: 16.5, fontWeight: FontWeight.w700, color: GColors.text)),
            content: SizedBox(
              width: 420,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (message != null) ...[
                    Text(message, style: const TextStyle(fontSize: 12.5, color: GColors.muted, height: 1.5)),
                    const SizedBox(height: 12),
                  ],
                  TextField(
                    controller: controller,
                    autofocus: true,
                    maxLines: maxLines,
                    maxLength: maxLength,
                    decoration: InputDecoration(hintText: hint, counterText: ''),
                    style: const TextStyle(color: GColors.text, fontSize: 13.5),
                    onChanged: (_) => setState(() {}),
                    onSubmitted: (_) {
                      if (!invalid) Navigator.of(ctx).pop(controller.text.trim());
                    },
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(ctx).pop(null),
                style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
                child: Text(cancelLabel),
              ),
              GradientButton(
                label: confirmLabel,
                primary: true,
                onPressed: invalid ? null : () => Navigator.of(ctx).pop(controller.text.trim()),
              ),
            ],
          );
        },
      );
    },
  );
  controller.dispose();
  return result;
}

/// Modal shell with a glass header for richer forms (user editor, provider editor...).
class GalaxyDialog extends StatelessWidget {
  final String title;
  final String? subtitle;
  final IconData? icon;
  final Widget child;
  final List<Widget> actions;
  final double width;
  final EdgeInsetsGeometry bodyPadding;
  final Color accent;

  const GalaxyDialog({
    super.key,
    required this.title,
    this.subtitle,
    this.icon,
    required this.child,
    this.actions = const [],
    this.width = 560,
    this.bodyPadding = const EdgeInsets.fromLTRB(24, 6, 24, 8),
    this.accent = GColors.cyan,
  });

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: Colors.transparent,
      insetPadding: const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxWidth: width, maxHeight: MediaQuery.sizeOf(context).height * 0.88),
        child: Container(
          decoration: kDesktopMinimal
              ? BoxDecoration(
                  borderRadius: BorderRadius.circular(20),
                  gradient: const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFF17191D), Color(0xFF111316)]),
                  border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.55), blurRadius: 48, offset: const Offset(0, 22)),
                  ],
                )
              : BoxDecoration(
                  borderRadius: BorderRadius.circular(24),
                  gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xF5121D3D), Color(0xFA0A1128)]),
                  border: Border.all(color: accent.withValues(alpha: 0.35)),
                  boxShadow: [
                    BoxShadow(color: Colors.black.withValues(alpha: 0.55), blurRadius: 40, offset: const Offset(0, 18)),
                    BoxShadow(color: accent.withValues(alpha: 0.16), blurRadius: 50, offset: const Offset(0, 0)),
                  ],
                ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(kDesktopMinimal ? 20 : 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 20, 16, 12),
                  child: Row(
                    children: [
                      if (icon != null) ...[
                        if (kDesktopMinimal)
                          Padding(
                            padding: const EdgeInsets.only(right: 2),
                            child: Icon(icon, color: Color.lerp(accent, GColors.textSoft, 0.2), size: 19),
                          )
                        else
                          Container(
                            padding: const EdgeInsets.all(8),
                            decoration: BoxDecoration(
                              color: accent.withValues(alpha: 0.13),
                              borderRadius: BorderRadius.circular(11),
                              border: Border.all(color: accent.withValues(alpha: 0.3)),
                            ),
                            child: Icon(icon, color: accent, size: 18),
                          ),
                        const SizedBox(width: 12),
                      ],
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: GColors.text)),
                            if (subtitle != null) Text(subtitle!, style: const TextStyle(fontSize: 11.5, color: GColors.muted)),
                          ],
                        ),
                      ),
                      IconButton(
                        onPressed: () => Navigator.of(context).pop(),
                        icon: const Icon(Icons.close_rounded, color: GColors.muted, size: 19),
                        tooltip: '关闭 (Esc)',
                      ),
                    ],
                  ),
                ),
                Divider(height: 1, color: kDesktopMinimal ? const Color(0x14FFFFFF) : GColors.stroke),
                Flexible(
                  child: SingleChildScrollView(
                    padding: bodyPadding,
                    child: Padding(padding: const EdgeInsets.only(top: 14), child: child),
                  ),
                ),
                if (actions.isNotEmpty) ...[
                  Divider(height: 1, color: kDesktopMinimal ? const Color(0x14FFFFFF) : GColors.stroke),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(24, 12, 24, 16),
                    child: Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                      for (var i = 0; i < actions.length; i++) ...[if (i > 0) const SizedBox(width: 10), actions[i]],
                    ]),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
