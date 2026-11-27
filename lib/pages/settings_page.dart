import 'package:flutter/material.dart';

import '../core/ai_client.dart';
import '../core/prompt.dart';
import '../db.dart';
import '../widgets.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  List<Map<String, Object?>> _ais = [];
  final _guideC = TextEditingController();
  String? _error;
  bool _guideSaved = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _guideC.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final a = await Db.I.ais();
      final g = await Db.I.getSetting('writing_guide');
      if (!mounted) return;
      setState(() {
        _ais = a;
        if (!_guideSaved) _guideC.text = g ?? kDefaultWritingGuide;
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '读取设置失败：$e');
    }
  }

  Future<void> _edit([Map<String, Object?>? row]) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => AiEditPage(row: row)));
    _load();
  }

  Future<void> _saveGuide() async {
    try {
      await Db.I.setSetting('writing_guide', _guideC.text);
      _guideSaved = true;
      toast('写作指令已保存');
    } catch (e) {
      setState(() => _error = '保存写作指令失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
          const Text('AI 接口', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          const Text('点圆圈选择默认使用哪个；点名称进入修改。', style: TextStyle(fontSize: 15, color: Colors.black54)),
          const SizedBox(height: 8),
          if (_ais.isEmpty)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Text('还没有添加任何 AI 接口。', style: TextStyle(fontSize: 17)),
            ),
          for (final a in _ais)
            Card(
              child: ListTile(
                contentPadding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                leading: IconButton(
                  tooltip: '设为默认',
                  icon: Icon(a['is_default'] == 1 ? Icons.radio_button_checked : Icons.radio_button_unchecked),
                  onPressed: () async {
                    try {
                      await Db.I.setDefaultAi(a['id'] as int);
                      _load();
                    } catch (e) {
                      setState(() => _error = '设置默认失败：$e');
                    }
                  },
                ),
                title: Text('${a['name']}', style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                subtitle: Text(
                    '${a['format'] == 'anthropic' ? 'Anthropic 格式' : 'OpenAI 兼容'} · ${a['model']}'
                    '${a['is_default'] == 1 ? '（默认）' : ''}',
                    style: const TextStyle(fontSize: 15)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => _edit(a),
              ),
            ),
          const SizedBox(height: 8),
          BigButton('添加 AI 接口', () => _edit(), icon: Icons.add),
          const SizedBox(height: 32),
          const Text('写作指令', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
          const SizedBox(height: 4),
          const Text('每次调用 AI 时都会放在资料最前面。', style: TextStyle(fontSize: 15, color: Colors.black54)),
          const SizedBox(height: 8),
          TextField(
            controller: _guideC,
            minLines: 8,
            maxLines: null,
            style: const TextStyle(fontSize: 17, height: 1.5),
            decoration: const InputDecoration(border: OutlineInputBorder()),
          ),
          const SizedBox(height: 12),
          BigButton('保存写作指令', _saveGuide),
          const SizedBox(height: 8),
          BigButton('恢复为内置默认', () async {
            final ok = await confirmDialog(context, '把写作指令恢复成内置的默认内容吗？你现在写的会被覆盖。', ok: '恢复');
            if (!ok) return;
            setState(() => _guideC.text = kDefaultWritingGuide);
            await _saveGuide();
          }, outlined: true),
          const SizedBox(height: 32),
        ],
      ),
    );
  }
}

class AiEditPage extends StatefulWidget {
  final Map<String, Object?>? row;
  const AiEditPage({super.key, this.row});

  @override
  State<AiEditPage> createState() => _AiEditPageState();
}

class _AiEditPageState extends State<AiEditPage> {
  late final TextEditingController _name;
  late final TextEditingController _url;
  late final TextEditingController _key;
  late final TextEditingController _model;
  String _format = 'openai';
  bool _showKey = false;
  bool _testing = false;
  String? _error;
  String? _ok;

  @override
  void initState() {
    super.initState();
    final r = widget.row;
    _name = TextEditingController(text: r == null ? '' : '${r['name']}');
    _url = TextEditingController(text: r == null ? '' : '${r['base_url']}');
    _key = TextEditingController(text: r == null ? '' : '${r['api_key']}');
    _model = TextEditingController(text: r == null ? '' : '${r['model']}');
    _format = r == null ? 'openai' : '${r['format']}';
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _key.dispose();
    _model.dispose();
    super.dispose();
  }

  AiConfig _cfg() => AiConfig(
        name: _name.text.trim(),
        format: _format,
        baseUrl: _url.text,
        apiKey: _key.text,
        model: _model.text,
      );

  Future<void> _test() async {
    if (_testing) return;
    setState(() {
      _testing = true;
      _error = null;
      _ok = null;
    });
    try {
      final reply = await chatOnce(_cfg(), '请只回复"连接成功"这四个字。', maxTokens: 100);
      if (!mounted) return;
      setState(() => _ok = '连接成功！\nAI 回复：${reply.trim()}');
    } on AiException catch (e) {
      if (!mounted) return;
      setState(() => _error = '连接失败：${e.message}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '连接失败（未知错误）：$e');
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    if (_name.text.trim().isEmpty) {
      setState(() {
        _ok = null;
        _error = '请先给这个接口起个名称，例如"DeepSeek"。';
      });
      return;
    }
    try {
      await Db.I.saveAi({
        if (widget.row != null) 'id': widget.row!['id'],
        'name': _name.text.trim(),
        'format': _format,
        'base_url': _url.text.trim(),
        'api_key': _key.text.trim(),
        'model': _model.text.trim(),
      });
      if (!mounted) return;
      toast('已保存');
      Navigator.pop(context);
    } catch (e) {
      setState(() => _error = '保存失败：$e');
    }
  }

  Future<void> _delete() async {
    final ok = await confirmDialog(context, '确定删除接口「${_name.text}」吗？', ok: '删除');
    if (!ok) return;
    try {
      await Db.I.deleteAi(widget.row!['id'] as int);
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      setState(() => _error = '删除失败：$e');
    }
  }

  Widget _field(String label, TextEditingController c, String hint,
      {bool obscure = false, Widget? suffix}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: TextField(
        controller: c,
        obscureText: obscure,
        autocorrect: false,
        enableSuggestions: false,
        style: const TextStyle(fontSize: 17),
        decoration: InputDecoration(
          labelText: label,
          hintText: hint,
          border: const OutlineInputBorder(),
          suffixIcon: suffix,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final isAnthropic = _format == 'anthropic';
    return Scaffold(
      appBar: AppBar(title: Text(widget.row == null ? '添加 AI 接口' : '修改 AI 接口')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
          if (_ok != null) OkBanner(_ok!),
          _field('名称', _name, '例如：DeepSeek'),
          const Text('接口格式', style: TextStyle(fontSize: 16)),
          const SizedBox(height: 6),
          SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'openai', label: Text('OpenAI 兼容')),
              ButtonSegment(value: 'anthropic', label: Text('Anthropic')),
            ],
            selected: {_format},
            onSelectionChanged: (s) => setState(() => _format = s.first),
          ),
          const SizedBox(height: 6),
          Text(
            isAnthropic ? 'Claude 官方格式。接口地址一般是 https://api.anthropic.com' : 'DeepSeek、GPT 等大多数服务都选这个。',
            style: const TextStyle(fontSize: 14, color: Colors.black54),
          ),
          const SizedBox(height: 14),
          _field('接口地址', _url,
              isAnthropic ? 'https://api.anthropic.com' : '例如 https://api.deepseek.com 或 https://api.openai.com/v1'),
          _field('API Key', _key, '只保存在这部手机上',
              obscure: !_showKey,
              suffix: IconButton(
                icon: Icon(_showKey ? Icons.visibility_off : Icons.visibility),
                onPressed: () => setState(() => _showKey = !_showKey),
              )),
          _field('模型名', _model, isAnthropic ? '例如 claude-sonnet-4-5' : '例如 deepseek-chat 或 gpt-4o'),
          const SizedBox(height: 4),
          BigButton(_testing ? '正在测试连接…' : '测试连接', _testing ? null : _test, outlined: true, icon: Icons.wifi_tethering),
          if (_testing)
            const Padding(
              padding: EdgeInsets.only(top: 10),
              child: LinearProgressIndicator(),
            ),
          const SizedBox(height: 12),
          BigButton('保存', _testing ? null : _save),
          if (widget.row != null) ...[
            const SizedBox(height: 12),
            BigButton('删除这个接口', _testing ? null : _delete, outlined: true),
          ],
          const SizedBox(height: 32),
        ],
      ),
    );
  }
}
