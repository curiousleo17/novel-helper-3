import 'package:flutter/material.dart';

import '../core/prompt.dart';
import '../db.dart';
import '../widgets.dart';

/// 查看和手动修改某一章。章节由「写作」里的聊天自动产生。
class ChapterReadPage extends StatefulWidget {
  final int chapterId;
  const ChapterReadPage({super.key, required this.chapterId});

  @override
  State<ChapterReadPage> createState() => _ChapterReadPageState();
}

class _ChapterReadPageState extends State<ChapterReadPage> {
  Map<String, Object?> _ch = {};
  final _title = TextEditingController();
  final _body = TextEditingController();
  bool _accepted = false;
  bool _loaded = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final c = await Db.I.chapter(widget.chapterId);
      if (!mounted) return;
      setState(() {
        _ch = c;
        _title.text = '${c['title']}';
        _body.text = '${c['body']}';
        _accepted = c['accepted'] == 1;
        _loaded = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取章节失败：$e';
        _loaded = true;
      });
    }
  }

  Future<void> _save() async {
    try {
      await Db.I.updateChapter(widget.chapterId, {
        'title': _title.text.trim(),
        'body': _body.text,
        'accepted': _accepted ? 1 : 0,
      });
      if (!mounted) return;
      setState(() => _error = null);
      toast('已保存');
    } catch (e) {
      setState(() => _error = '保存失败：$e');
    }
  }

  Future<void> _export() async {
    if (_body.text.trim().isEmpty) {
      setState(() => _error = '这一章还没有正文，没有可导出的内容。');
      return;
    }
    final idx = _ch['idx'] as int;
    await shareTextFile(chapterHeading(idx, _title.text), buildChapterText(idx, _title.text, _body.text));
  }

  @override
  Widget build(BuildContext context) {
    final idx = _ch['idx'];
    return Scaffold(
      appBar: AppBar(
        title: Text(idx == null ? '章节' : '第$idx章'),
        actions: [IconButton(tooltip: '导出本章', icon: const Icon(Icons.ios_share), onPressed: _export)],
      ),
      body: !_loaded
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
                TextField(
                  controller: _title,
                  style: const TextStyle(fontSize: 16),
                  decoration: const InputDecoration(labelText: '章节标题', border: OutlineInputBorder()),
                ),
                const SizedBox(height: 12),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_accepted ? '已存档' : '草稿（还没存档）', style: const TextStyle(fontSize: 16)),
                  subtitle: const Text('在「写作」里说"接着写"，草稿会自动变成已存档。', style: TextStyle(fontSize: 13)),
                  value: _accepted,
                  onChanged: (v) => setState(() => _accepted = v),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _body,
                  minLines: 16,
                  maxLines: null,
                  style: const TextStyle(fontSize: 17, height: 1.8),
                  decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '正文'),
                ),
                const SizedBox(height: 16),
                BigButton('保存修改', _save),
                const SizedBox(height: 32),
              ],
            ),
    );
  }
}
