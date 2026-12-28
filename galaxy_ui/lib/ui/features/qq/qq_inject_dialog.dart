import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:galaxy_ui/domain/models/user_profile.dart';
import 'package:galaxy_ui/ui/core/effects/motion_widgets.dart';
import 'package:galaxy_ui/ui/core/theme/galaxy_theme.dart';
import 'package:galaxy_ui/ui/core/widgets/dialogs.dart';
import 'package:galaxy_ui/ui/core/widgets/states.dart';

/// Three-step, human-gated confirmation for a controlled NeroNet injection.
///
/// The dialog only returns a target PID when ALL of the following hold:
///   1. a positive target PID is selected (from running QQ processes or typed),
///   2. the operator checks the "dedicated bot QQ, not personal QQ" statement,
///   3. the operator types the exact phrase `INJECT`.
///
/// The caller is the only place that sends `{confirm_inject: true, bot_pid: pid}`.
class QqInjectDialog extends StatefulWidget {
  final List<int> qqPids;
  final List<Map<String, dynamic>> qqProcesses;
  final int? suggestedPid;
  final List<int> ownedPids;

  const QqInjectDialog({
    super.key,
    required this.qqPids,
    this.qqProcesses = const [],
    this.suggestedPid,
    this.ownedPids = const [],
  });

  @override
  State<QqInjectDialog> createState() => _QqInjectDialogState();
}

class _QqInjectDialogState extends State<QqInjectDialog> {
  final TextEditingController _pidCtrl = TextEditingController();
  final TextEditingController _phraseCtrl = TextEditingController();
  int? _selectedPid;
  bool _manualSelected = false;
  bool _ack = false;
  String _phrase = '';

  @override
  void dispose() {
    _pidCtrl.dispose();
    _phraseCtrl.dispose();
    super.dispose();
  }

  List<Map<String, dynamic>> _entries() {
    final byPid = <int, Map<String, dynamic>>{};
    for (final p in widget.qqProcesses) {
      final pid = asInt(p['pid']);
      if (pid > 0) byPid[pid] = p;
    }
    final seen = <int>{};
    final out = <Map<String, dynamic>>[];
    for (final pid in widget.qqPids) {
      if (pid <= 0 || !seen.add(pid)) continue;
      out.add({'pid': pid, 'proc': byPid[pid]});
    }
    for (final pid in byPid.keys) {
      if (seen.add(pid)) out.add({'pid': pid, 'proc': byPid[pid]});
    }
    return out;
  }

  void _selectPid(int pid) {
    _pidCtrl.clear();
    setState(() {
      _manualSelected = false;
      _selectedPid = pid;
    });
  }

  void _onManualPid(String raw) {
    final text = raw.trim();
    final parsed = int.tryParse(text);
    setState(() {
      _manualSelected = text.isNotEmpty;
      _selectedPid = (parsed != null && parsed > 0) ? parsed : null;
    });
  }

  String _pidSubtitle(Map<String, dynamic> entry, int pid) {
    final proc = asMap(entry['proc']);
    final w = asInt(proc['w']);
    final h = asInt(proc['h']);
    final visible = asBool(proc['visible']);
    if (pid == widget.suggestedPid) {
      return w > 0 ? '主窗口 $w×$h · 通常是你的个人 QQ，请勿选择' : '主窗口进程 · 通常是你的个人 QQ，请勿选择';
    }
    if (w > 0) {
      return 'QQ 进程 · 窗口 $w×$h${visible ? '' : '（后台/隐藏）'}';
    }
    return 'QQ 进程（来自 qq.qq_pids）';
  }

  @override
  Widget build(BuildContext context) {
    final entries = _entries();
    final pid = _selectedPid;
    final ready = _ack && pid != null && pid > 0 && _phrase.trim() == 'INJECT';
    final missing = <String>[
      if (pid == null || pid <= 0) '选择或输入目标 PID',
      if (!_ack) '勾选「专用 QQ」确认',
      if (_phrase.trim() != 'INJECT') '逐字输入 INJECT',
    ];

    return KeyedSubtree(
      key: const Key('qq_inject_dialog'),
      child: GalaxyDialog(
        title: '受控注入确认',
        subtitle: '危险操作 · 仅限测试 / 机器人专用 QQ',
        icon: Icons.warning_amber_rounded,
        accent: GColors.coral,
        width: 640,
        actions: [
          TextButton(
            key: const Key('qq_inject_cancel'),
            onPressed: () => Navigator.of(context).pop(null),
            style: TextButton.styleFrom(foregroundColor: GColors.textSoft),
            child: const Text('取消'),
          ),
          GradientButton(
            key: const Key('qq_inject_confirm'),
            label: '确认受控注入',
            icon: Icons.bolt_rounded,
            primary: true,
            accent: GColors.coral,
            onPressed: ready ? () => Navigator.of(context).pop(pid) : null,
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: GColors.coral.withValues(alpha: 0.09),
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: GColors.coral.withValues(alpha: 0.38),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(
                      Icons.gpp_maybe_rounded,
                      size: 20,
                      color: GColors.coral,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '将向指定 QQ 进程注入 NeroNet 桥（-BotPid）',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: GColors.coral,
                          ),
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          '只有在你确认目标是「测试 / 机器人专用 QQ」时才可继续。受控注入会向桥接发送 { confirm_inject: true, bot_pid }，'
                          'NeroNet 会以 -BotPid 方式接入该 QQ；若目标是你的个人 QQ，机器人可能读取或回复消息，并带来账号风控。'
                          '本桥不会关闭、结束或重启任何 QQ 进程。',
                          style: TextStyle(
                            fontSize: 12,
                            color: GColors.textSoft,
                            height: 1.6,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 7,
              runSpacing: 7,
              children: [
                PillBadge(
                  widget.qqPids.isNotEmpty
                      ? '检测到 ${widget.qqPids.length} 个 QQ 进程（个人 QQ）'
                      : '未检测到运行中的 QQ 进程',
                  icon: Icons.forum_rounded,
                  color: widget.qqPids.isNotEmpty
                      ? GColors.amber
                      : GColors.muted,
                  dense: true,
                ),
                if (widget.suggestedPid != null)
                  PillBadge(
                    '主窗口 PID ${widget.suggestedPid}',
                    icon: Icons.window_rounded,
                    color: GColors.coral,
                    dense: true,
                  ),
                if (widget.ownedPids.isNotEmpty)
                  PillBadge(
                    '桥自有进程 ${widget.ownedPids.length} 个（非 QQ）',
                    icon: Icons.hub_rounded,
                    color: GColors.sky,
                    dense: true,
                  ),
              ],
            ),
            if (widget.qqPids.isNotEmpty) ...[
              const SizedBox(height: 8),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 11,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: GColors.amber.withValues(alpha: 0.07),
                  borderRadius: BorderRadius.circular(11),
                  border: Border.all(
                    color: GColors.amber.withValues(alpha: 0.26),
                  ),
                ),
                child: const Text(
                  '检测到 QQ 正在运行，且这些进程属于用户个人 QQ。若无法区分哪个是专用机器人 QQ，请取消并先自行退出个人 QQ；'
                  '本页不会替你关闭它，也不会自动选择或自动注入。',
                  style: TextStyle(
                    fontSize: 11.6,
                    color: GColors.amber,
                    height: 1.5,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 16),
            _StepHeader(
              step: '1',
              title: '选择注入目标 PID（bot_pid）',
              subtitle: '只选测试 / 机器人专用 QQ 的进程；标有「主窗口」的通常是个人 QQ',
            ),
            const SizedBox(height: 8),
            if (entries.isEmpty)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white.withValues(alpha: 0.035),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: Colors.white.withValues(alpha: 0.07),
                  ),
                ),
                child: const Text(
                  '当前没有可选的 QQ 进程。注入需要已运行的专用 QQ 进程；请先自行启动专用 QQ 并登录，或在下方向手动输入 PID。',
                  style: TextStyle(
                    fontSize: 12,
                    color: GColors.textSoft,
                    height: 1.5,
                  ),
                ),
              )
            else
              Column(
                children: [
                  for (final e in entries)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: _PidTile(
                        key: Key('qq_inject_pid_${e['pid']}'),
                        pid: e['pid'] as int,
                        subtitle: _pidSubtitle(e, e['pid'] as int),
                        isMain: e['pid'] == widget.suggestedPid,
                        selected: !_manualSelected && _selectedPid == e['pid'],
                        onTap: () => _selectPid(e['pid'] as int),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: 4),
            LabeledField(
              label: '或手动输入 PID',
              hint: '正整数；仅当自动列表缺失或你明确知道目标 PID 时使用',
              child: TextField(
                key: const Key('qq_inject_pid_input'),
                controller: _pidCtrl,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                onChanged: _onManualPid,
                style: const TextStyle(color: GColors.text, fontSize: 13.5),
                decoration: InputDecoration(
                  hintText: '例如 12345',
                  prefixIcon: const Icon(
                    Icons.tag_rounded,
                    size: 16,
                    color: GColors.muted,
                  ),
                  suffixIcon: _manualSelected && _selectedPid != null
                      ? const Icon(
                          Icons.check_circle_rounded,
                          size: 17,
                          color: GColors.coral,
                        )
                      : null,
                ),
              ),
            ),
            if (widget.ownedPids.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(
                '本桥自有 NeroNet 进程（PID ${widget.ownedPids.join('、')}）不是 QQ 进程，不作为注入目标。',
                style: const TextStyle(
                  fontSize: 10.8,
                  color: GColors.muted,
                  height: 1.45,
                ),
              ),
            ],
            const SizedBox(height: 16),
            const _StepHeader(
              step: '2',
              title: '确认目标不是个人 QQ',
              subtitle: '必须由你本人确认；未勾选时确认按钮保持禁用',
            ),
            const SizedBox(height: 6),
            InkWell(
              key: const Key('qq_inject_ack'),
              borderRadius: BorderRadius.circular(12),
              onTap: () => setState(() => _ack = !_ack),
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                padding: const EdgeInsets.fromLTRB(10, 9, 12, 9),
                decoration: BoxDecoration(
                  color: _ack
                      ? GColors.coral.withValues(alpha: 0.1)
                      : Colors.white.withValues(alpha: 0.035),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: _ack
                        ? GColors.coral.withValues(alpha: 0.55)
                        : Colors.white.withValues(alpha: 0.09),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 22,
                      height: 22,
                      child: Checkbox(
                        value: _ack,
                        onChanged: (v) => setState(() => _ack = v ?? false),
                        activeColor: GColors.coral,
                        checkColor: const Color(0xFF1A0808),
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        visualDensity: VisualDensity.compact,
                        side: BorderSide(
                          color: Colors.white.withValues(alpha: 0.35),
                          width: 1.4,
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    const Expanded(
                      child: Text(
                        '我确认：所选 PID 是测试 / 机器人专用 QQ，不是我的个人 QQ；我已知晓注入可能导致的账号风控与消息读取风险，并自行承担后果。',
                        style: TextStyle(
                          fontSize: 12.2,
                          color: GColors.textSoft,
                          height: 1.55,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 16),
            const _StepHeader(
              step: '3',
              title: '输入确认口令',
              subtitle: '逐字输入大写 INJECT（区分大小写）；输入错误不会启用按钮',
            ),
            const SizedBox(height: 6),
            TextField(
              key: const Key('qq_inject_phrase'),
              controller: _phraseCtrl,
              onChanged: (v) => setState(() => _phrase = v),
              style: const TextStyle(
                color: GColors.text,
                fontSize: 14,
                fontWeight: FontWeight.w700,
                letterSpacing: 2,
                fontFamily: 'Consolas',
              ),
              decoration: InputDecoration(
                hintText: 'INJECT',
                prefixIcon: const Icon(
                  Icons.key_rounded,
                  size: 16,
                  color: GColors.muted,
                ),
                suffixIcon: _phrase.trim() == 'INJECT'
                    ? const Icon(
                        Icons.check_circle_rounded,
                        size: 17,
                        color: GColors.mint,
                      )
                    : null,
              ),
            ),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
              decoration: BoxDecoration(
                color: (ready ? GColors.mint : GColors.amber).withValues(
                  alpha: 0.07,
                ),
                borderRadius: BorderRadius.circular(11),
                border: Border.all(
                  color: (ready ? GColors.mint : GColors.amber).withValues(
                    alpha: 0.28,
                  ),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Icon(
                      ready
                          ? Icons.verified_user_rounded
                          : Icons.info_outline_rounded,
                      size: 15,
                      color: ready ? GColors.mint : GColors.amber,
                    ),
                  ),
                  const SizedBox(width: 7),
                  Expanded(
                    child: Text(
                      ready
                          ? '三项确认已完成：将发送 { confirm_inject: true, bot_pid: $pid }，仅当点击「确认受控注入」后才会执行。'
                          : '还需完成：${missing.join('、')}。确认按钮在全部完成前保持禁用。',
                      style: TextStyle(
                        fontSize: 11.6,
                        height: 1.5,
                        color: ready ? GColors.mint : GColors.amber,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _StepHeader extends StatelessWidget {
  final String step;
  final String title;
  final String subtitle;

  const _StepHeader({
    required this.step,
    required this.title,
    required this.subtitle,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 22,
          height: 22,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: GColors.coral.withValues(alpha: 0.14),
            border: Border.all(color: GColors.coral.withValues(alpha: 0.45)),
          ),
          child: Text(
            step,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w800,
              color: GColors.coral,
            ),
          ),
        ),
        const SizedBox(width: 9),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: GColors.text,
                ),
              ),
              const SizedBox(height: 1),
              Text(
                subtitle,
                style: const TextStyle(
                  fontSize: 11,
                  color: GColors.muted,
                  height: 1.4,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _PidTile extends StatefulWidget {
  final int pid;
  final String subtitle;
  final bool isMain;
  final bool selected;
  final VoidCallback onTap;

  const _PidTile({
    super.key,
    required this.pid,
    required this.subtitle,
    required this.isMain,
    required this.selected,
    required this.onTap,
  });

  @override
  State<_PidTile> createState() => _PidTileState();
}

class _PidTileState extends State<_PidTile> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final selected = widget.selected;
    final color = widget.isMain ? GColors.amber : GColors.sky;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 170),
          padding: const EdgeInsets.fromLTRB(10, 9, 10, 9),
          decoration: BoxDecoration(
            color: selected
                ? GColors.coral.withValues(alpha: 0.11)
                : (_hover
                      ? Colors.white.withValues(alpha: 0.06)
                      : Colors.white.withValues(alpha: 0.032)),
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: selected
                  ? GColors.coral.withValues(alpha: 0.7)
                  : (_hover
                        ? color.withValues(alpha: 0.35)
                        : Colors.white.withValues(alpha: 0.08)),
              width: selected ? 1.4 : 1.0,
            ),
          ),
          child: Row(
            children: [
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 19,
                color: selected ? GColors.coral : GColors.muted,
              ),
              const SizedBox(width: 9),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'PID ${widget.pid}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: selected ? GColors.text : GColors.textSoft,
                        fontFamily: 'Consolas',
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      widget.subtitle,
                      style: TextStyle(
                        fontSize: 11,
                        color: widget.isMain
                            ? GColors.amber.withValues(alpha: 0.9)
                            : GColors.muted,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              PillBadge(
                widget.isMain ? '主窗口 · 个人 QQ' : 'QQ 进程',
                color: color,
                dense: true,
                icon: widget.isMain
                    ? Icons.warning_amber_rounded
                    : Icons.forum_rounded,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
