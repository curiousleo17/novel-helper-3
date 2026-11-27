import 'package:flutter/material.dart';

import '../core/skills.dart';
import '../db.dart';
import '../widgets.dart';

class SkillsPage extends StatefulWidget {
  const SkillsPage({super.key});

  @override
  State<SkillsPage> createState() => _SkillsPageState();
}

class _SkillsPageState extends State<SkillsPage> {
  List<Skill> _skills = [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final s = await Db.I.getSetting(kSettingSkills);
      if (!mounted) return;
      setState(() {
        _skills = skillsFromJson(s);
        _loading = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取技能库失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _persist() async {
    try {
      await Db.I.setSetting(kSettingSkills, skillsToJson(_skills));
    } catch (e) {
      if (mounted) setState(() => _error = '保存失败：$e');
    }
  }

  Future<void> _import() async {
    final result = await Navigator.push<List<Skill>>(
        context, MaterialPageRoute(builder: (_) => SkillImportPage(hasExisting: _skills.isNotEmpty)));
    if (result == null) return;
    setState(() => _skills = result);
    await _persist();
  }

  Future<void> _edit(Skill s) async {
    final r = await Navigator.push<String>(context, MaterialPageRoute(builder: (_) => SkillEditPage(skill: s)));
    if (r == 'delete') {
      setState(() => _skills.remove(s));
    }
    setState(() {});
    await _persist();
  }

  Future<void> _setAll(String kind, bool on) async {
    setState(() {
      for (final s in _skills) {
        if (s.kind == kind) s.enabled = on;
      }
    });
    await _persist();
  }

  Widget _group(String kind, String title) {
    final items = _skills.where((e) => e.kind == kind).toList();
    if (items.isEmpty) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 4),
        child: Row(children: [
          Expanded(child: Text(title, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold))),
          TextButton(onPressed: () => _setAll(kind, true), child: const Text('全开')),
          TextButton(onPressed: () => _setAll(kind, false), child: const Text('全关')),
        ]),
      ),
      for (final s in items)
        Card(
          child: ListTile(
            contentPadding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            title: Text(s.title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
            subtitle: Text('${s.content.length} 字', style: const TextStyle(fontSize: 13)),
            trailing: Switch(
              value: s.enabled,
              onChanged: (v) async {
                setState(() => s.enabled = v);
                await _persist();
              },
            ),
            onTap: () => _edit(s),
          ),
        ),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final total = enabledChars(_skills);
    final on = _skills.where((e) => e.enabled).length;
    return Scaffold(
      appBar: AppBar(title: const Text('写作技能库')),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
                const Text(
                  '把你和 GPT 整理的写作规则粘贴进来，程序按小标题自动拆成一条条技能。'
                  '开着的技能每次调用 AI 时都会发出去，关掉的不发。',
                  style: TextStyle(fontSize: 14, color: Colors.black54, height: 1.5),
                ),
                const SizedBox(height: 12),
                BigButton(_skills.isEmpty ? '粘贴导入' : '重新粘贴导入（会替换现有）', _import, icon: Icons.content_paste),
                if (_skills.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: total > 8000 ? Colors.orange.shade50 : Colors.grey.shade100,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Text(
                      '已开 $on / ${_skills.length} 条，共约 $total 字。'
                      '${total > 8000 ? '\n字数偏多：太长会变慢变贵，规则多了 AI 也容易顾此失彼，建议关掉一些不太相关的。' : ''}',
                      style: const TextStyle(fontSize: 14, height: 1.5),
                    ),
                  ),
                ],
                if (_skills.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 32),
                    child: Text('还没有技能。点上面的「粘贴导入」。', textAlign: TextAlign.center, style: TextStyle(fontSize: 16)),
                  ),
                _group('craft', '写法规则'),
                _group('taste', '我的口味'),
                const SizedBox(height: 32),
              ],
            ),
    );
  }
}

class SkillImportPage extends StatefulWidget {
  final bool hasExisting;
  const SkillImportPage({super.key, required this.hasExisting});

  @override
  State<SkillImportPage> createState() => _SkillImportPageState();
}

class _SkillImportPageState extends State<SkillImportPage> {
  final _c = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Future<void> _do() async {
    if (_c.text.trim().isEmpty) {
      setState(() => _error = '还没有粘贴任何内容。');
      return;
    }
    final r = parseSkills(_c.text);
    if (r.skills.isEmpty) {
      setState(() => _error = '没有识别出任何条目。\n文字需要有类似「一、写法规则」的大标题，或「1. 人物塑造」这样的小标题，下面跟着一条条内容。');
      return;
    }
    if (widget.hasExisting) {
      final ok = await confirmDialog(context, '现有的技能会被这次导入的 ${r.skills.length} 条替换，你对它们做过的修改会丢失。继续吗？', ok: '替换');
      if (!ok) return;
    }
    if (!mounted) return;
    Navigator.pop(context, r.skills);
    toast('已导入 ${r.skills.length} 条技能'
        '${r.disabledCount > 0 ? '，其中 ${r.disabledCount} 条偏聊天协作的已默认关闭' : ''}');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('粘贴导入')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
          const Text(
            '把整份文字粘贴在下面。识别规则：\n'
            '「一、写法规则」「二、我个人的口味」这样的大标题用来分组；\n'
            '「1. 人物塑造」这样的小标题，每个拆成一条技能。\n'
            '偏"和 AI 聊天时怎么配合"的条目（如"理解我的语言""写作协作与资料管理"）会默认关闭，因为这个 App 每次调用都是全新请求，用不上。',
            style: TextStyle(fontSize: 14, color: Colors.black54, height: 1.5),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _c,
            minLines: 12,
            maxLines: 20,
            style: const TextStyle(fontSize: 15, height: 1.5),
            decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '在这里粘贴'),
          ),
          const SizedBox(height: 12),
          BigButton('识别并导入', _do),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

class SkillEditPage extends StatefulWidget {
  final Skill skill;
  const SkillEditPage({super.key, required this.skill});

  @override
  State<SkillEditPage> createState() => _SkillEditPageState();
}

class _SkillEditPageState extends State<SkillEditPage> {
  late final TextEditingController _t;
  late final TextEditingController _c;
  late String _kind;

  @override
  void initState() {
    super.initState();
    _t = TextEditingController(text: widget.skill.title);
    _c = TextEditingController(text: widget.skill.content);
    _kind = widget.skill.kind;
  }

  @override
  void dispose() {
    _t.dispose();
    _c.dispose();
    super.dispose();
  }

  void _save() {
    widget.skill.title = _t.text.trim().isEmpty ? '未命名' : _t.text.trim();
    widget.skill.content = _c.text.trim();
    widget.skill.kind = _kind;
    Navigator.pop(context, 'save');
  }

  Future<void> _delete() async {
    final ok = await confirmDialog(context, '确定删除这条技能吗？', ok: '删除');
    if (!ok || !mounted) return;
    Navigator.pop(context, 'delete');
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('修改技能')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _t,
            style: const TextStyle(fontSize: 16),
            decoration: const InputDecoration(labelText: '标题', border: OutlineInputBorder()),
          ),
          const SizedBox(height: 12),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'craft', label: Text('写法规则')),
              ButtonSegment(value: 'taste', label: Text('我的口味')),
            ],
            selected: {_kind},
            onSelectionChanged: (s) => setState(() => _kind = s.first),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _c,
            minLines: 10,
            maxLines: null,
            style: const TextStyle(fontSize: 16, height: 1.5),
            decoration: const InputDecoration(labelText: '内容（每条一行，用 - 开头）', alignLabelWithHint: true, border: OutlineInputBorder()),
          ),
          const SizedBox(height: 16),
          BigButton('保存', _save),
          const SizedBox(height: 12),
          BigButton('删除这条', _delete, outlined: true),
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}
