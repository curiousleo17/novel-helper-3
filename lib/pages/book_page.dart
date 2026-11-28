import 'dart:async';

import 'package:flutter/material.dart';

import '../core/prompt.dart';
import '../db.dart';
import '../widgets.dart';
import 'chapter_read_page.dart';
import 'chat_page.dart';
import 'settings_page.dart';

class BookPage extends StatefulWidget {
  final int bookId;
  const BookPage({super.key, required this.bookId});

  @override
  State<BookPage> createState() => _BookPageState();
}

class _BookPageState extends State<BookPage> {
  int _tab = 0;
  int _rev = 0; // 每次从章节页回来 +1，让各标签重新读取
  String _title = '';
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadTitle();
  }

  Future<void> _loadTitle() async {
    try {
      final b = await Db.I.book(widget.bookId);
      if (!mounted) return;
      setState(() => _title = '${b['title']}');
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '读取书失败：$e');
    }
  }

  Future<void> _exportBook() async {
    try {
      final chs = await Db.I.chapters(widget.bookId);
      final acc = chs.where((c) => c['accepted'] == 1).toList();
      if (acc.isEmpty) {
        toast('还没有已接受的章节，没有可导出的内容。', error: true);
        return;
      }
      final text = buildBookText(
          _title, acc.map((c) => ChapterText(c['idx'] as int, '${c['title']}', '${c['body']}')).toList());
      await shareTextFile(_title, text);
    } catch (e) {
      toast('导出失败：$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = <Widget>[
      ChatTab(key: const ValueKey('chat'), bookId: widget.bookId, onData: () => setState(() => _rev++)),
      ChaptersTab(key: ValueKey('ch$_rev'), bookId: widget.bookId, bookTitle: _title, onChanged: () => setState(() => _rev++)),
      EntriesGroupTab(key: ValueKey('eg$_rev'), bookId: widget.bookId),
      CheckpointTab(key: ValueKey('cp$_rev'), bookId: widget.bookId),
    ];
    return Scaffold(
      appBar: AppBar(
        title: Text(_title.isEmpty ? '书' : _title),
        actions: [
          IconButton(tooltip: '导出整本书', icon: const Icon(Icons.ios_share), onPressed: _exportBook),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsPage())),
          ),
        ],
      ),
      body: Column(children: [
        if (_error != null)
          Padding(padding: const EdgeInsets.all(12), child: ErrorBanner(_error!, () => setState(() => _error = null))),
        Expanded(child: IndexedStack(index: _tab, children: pages)),
      ]),
      bottomNavigationBar: NavigationBar(
        selectedIndex: _tab,
        onDestinationSelected: (i) => setState(() => _tab = i),
        labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
        destinations: const [
          NavigationDestination(icon: Icon(Icons.chat_bubble_outline), label: '写作'),
          NavigationDestination(icon: Icon(Icons.menu_book), label: '章节'),
          NavigationDestination(icon: Icon(Icons.people_outline), label: '设定'),
          NavigationDestination(icon: Icon(Icons.bookmark), label: '停点'),
        ],
      ),
    );
  }
}

// ================= 章节列表 =================
class ChaptersTab extends StatefulWidget {
  final int bookId;
  final String bookTitle;
  final VoidCallback onChanged;
  const ChaptersTab({super.key, required this.bookId, required this.bookTitle, required this.onChanged});

  @override
  State<ChaptersTab> createState() => _ChaptersTabState();
}

class _ChaptersTabState extends State<ChaptersTab> {
  List<Map<String, Object?>> _list = [];
  String? _error;
  bool _loading = true;

  static const _stepNames = ['填写大意', '出方案', '审方案', '写前半', '审前半', '写后半', '整章通过'];

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final l = await Db.I.chapters(widget.bookId);
      if (!mounted) return;
      setState(() {
        _list = l;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取章节失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _open(int id) async {
    await Navigator.push(context, MaterialPageRoute(builder: (_) => ChapterReadPage(chapterId: id)));
    widget.onChanged();
  }

  Future<void> _add() async {
    final t = await inputDialog(context, '新建章节', hint: '章节标题（可不填）');
    if (t == null) return;
    try {
      final id = await Db.I.addChapter(widget.bookId, t.trim());
      await _load();
      if (!mounted) return;
      await _open(id);
    } catch (e) {
      toast('新建章节失败：$e', error: true);
    }
  }

  Future<void> _rename(Map<String, Object?> c) async {
    final t = await inputDialog(context, '修改章节标题', initial: '${c['title']}');
    if (t == null) return;
    try {
      await Db.I.updateChapter(c['id'] as int, {'title': t.trim()});
      await _load();
    } catch (e) {
      toast('修改失败：$e', error: true);
    }
  }

  Future<void> _delete(Map<String, Object?> c) async {
    final ok = await confirmDialog(
        context, '确定删除「${chapterHeading(c['idx'] as int, '${c['title']}')}」吗？正文和草稿都会删除，无法恢复。',
        ok: '删除');
    if (!ok) return;
    try {
      await Db.I.deleteChapter(c['id'] as int);
      await _load();
    } catch (e) {
      toast('删除失败：$e', error: true);
    }
  }

  Future<void> _export(Map<String, Object?> c) async {
    final body = c['accepted'] == 1 ? '${c['body']}' : joinHalves('${c['first_half']}', '${c['second_half']}');
    if (body.trim().isEmpty) {
      toast('这一章还没有正文，没有可导出的内容。', error: true);
      return;
    }
    await shareTextFile(chapterHeading(c['idx'] as int, '${c['title']}'),
        buildChapterText(c['idx'] as int, '${c['title']}', body));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
              children: [
                if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
                if (_list.isEmpty)
                  const Padding(
                    padding: EdgeInsets.all(24),
                    child: Text('还没有章节。\n到「写作」里和 AI 聊，写好的章节会自动出现在这里。',
                        textAlign: TextAlign.center, style: TextStyle(fontSize: 18, height: 1.6)),
                  ),
                for (final c in _list)
                  Card(
                    child: ListTile(
                      contentPadding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
                      title: Text(chapterHeading(c['idx'] as int, '${c['title']}'),
                          style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600)),
                      subtitle: Text(
                        c['accepted'] == 1
                            ? '已存档'
                            : ('${c['body']}'.isNotEmpty ? '草稿（说"接着写"就会存档）' : '空章节'),
                        style: TextStyle(fontSize: 15, color: c['accepted'] == 1 ? Colors.black54 : Colors.black87),
                      ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (v) {
                          if (v == 'rename') _rename(c);
                          if (v == 'export') _export(c);
                          if (v == 'delete') _delete(c);
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'rename', child: Text('改标题')),
                          PopupMenuItem(value: 'export', child: Text('导出本章')),
                          PopupMenuItem(value: 'delete', child: Text('删除本章')),
                        ],
                      ),
                      onTap: () => _open(c['id'] as int),
                    ),
                  ),
              ],
            ),
    );
  }
}

// ================= 人物 / 关系 / 世界 =================
class EntriesTab extends StatefulWidget {
  final int bookId;
  final String kind;
  const EntriesTab({super.key, required this.bookId, required this.kind});

  @override
  State<EntriesTab> createState() => _EntriesTabState();
}

class _EntriesTabState extends State<EntriesTab> {
  List<Map<String, Object?>> _list = [];
  String? _error;
  bool _loading = true;

  String get _label => kKindLabels[widget.kind]!;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final l = await Db.I.entries(widget.bookId, widget.kind);
      if (!mounted) return;
      setState(() {
        _list = l;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _edit([Map<String, Object?>? row]) async {
    await Navigator.push(
        context,
        MaterialPageRoute(
            builder: (_) => EntryEditPage(bookId: widget.bookId, kind: widget.kind, row: row)));
    _load();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      floatingActionButton: FloatingActionButton.extended(
        heroTag: 'add_${widget.kind}',
        onPressed: () => _edit(),
        icon: const Icon(Icons.add),
        label: Text('添加$_label', style: const TextStyle(fontSize: 17)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
              children: [
                if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
                if (_list.isEmpty)
                  Padding(
                    padding: const EdgeInsets.all(24),
                    child: Text('还没有「$_label」条目。\n点右下角添加，每条写一段文字。',
                        textAlign: TextAlign.center, style: const TextStyle(fontSize: 18, height: 1.6)),
                  ),
                for (final e in _list)
                  Card(
                    child: ListTile(
                      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      title: Text('${e['content']}',
                          maxLines: 4, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 17, height: 1.4)),
                      onTap: () => _edit(e),
                    ),
                  ),
              ],
            ),
    );
  }
}

class EntryEditPage extends StatefulWidget {
  final int bookId;
  final String kind;
  final Map<String, Object?>? row;
  const EntryEditPage({super.key, required this.bookId, required this.kind, this.row});

  @override
  State<EntryEditPage> createState() => _EntryEditPageState();
}

class _EntryEditPageState extends State<EntryEditPage> {
  late final TextEditingController _c;
  String? _error;

  @override
  void initState() {
    super.initState();
    _c = TextEditingController(text: widget.row == null ? '' : '${widget.row!['content']}');
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_c.text.trim().isEmpty) {
      setState(() => _error = '内容是空的，请先写点文字。');
      return;
    }
    try {
      await Db.I.saveEntry(
          id: widget.row?['id'] as int?, bookId: widget.bookId, kind: widget.kind, content: _c.text.trim());
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      setState(() => _error = '保存失败：$e');
    }
  }

  Future<void> _delete() async {
    final ok = await confirmDialog(context, '确定删除这一条吗？', ok: '删除');
    if (!ok) return;
    try {
      await Db.I.deleteEntry(widget.row!['id'] as int);
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      setState(() => _error = '删除失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final label = kKindLabels[widget.kind]!;
    return Scaffold(
      appBar: AppBar(title: Text(widget.row == null ? '添加$label' : '修改$label')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
          TextField(
            controller: _c,
            minLines: 10,
            maxLines: null,
            autofocus: widget.row == null,
            style: const TextStyle(fontSize: 18, height: 1.5),
            decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '写一段文字'),
          ),
          const SizedBox(height: 16),
          BigButton('保存', _save),
          if (widget.row != null) ...[
            const SizedBox(height: 12),
            BigButton('删除这一条', _delete, outlined: true),
          ],
          const SizedBox(height: 24),
        ],
      ),
    );
  }
}

// ================= 停点记录 =================
class CheckpointTab extends StatefulWidget {
  final int bookId;
  const CheckpointTab({super.key, required this.bookId});

  @override
  State<CheckpointTab> createState() => _CheckpointTabState();
}

class _CheckpointTabState extends State<CheckpointTab> {
  final _c = TextEditingController();
  Timer? _t;
  String? _error;
  String _status = '';
  bool _loaded = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _t?.cancel();
    _c.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final b = await Db.I.book(widget.bookId);
      if (!mounted) return;
      setState(() {
        _c.text = '${b['checkpoint']}';
        _loaded = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '读取停点记录失败：$e');
    }
  }

  Future<void> _save() async {
    try {
      await Db.I.setCheckpoint(widget.bookId, _c.text);
      if (!mounted) return;
      setState(() {
        _status = '已保存';
        _error = null;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _error = '保存停点记录失败：$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
        const Text('停点记录', style: TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
        const SizedBox(height: 4),
        const Text('记录已经接受到哪里、各人手里有什么。每次调用 AI 都会带上它。',
            style: TextStyle(fontSize: 15, color: Colors.black54)),
        const SizedBox(height: 10),
        TextField(
          controller: _c,
          enabled: _loaded,
          minLines: 12,
          maxLines: null,
          style: const TextStyle(fontSize: 18, height: 1.5),
          decoration: const InputDecoration(border: OutlineInputBorder()),
          onChanged: (_) {
            setState(() => _status = '正在保存…');
            _t?.cancel();
            _t = Timer(const Duration(milliseconds: 600), _save);
          },
        ),
        const SizedBox(height: 8),
        Text(_status, style: const TextStyle(fontSize: 15, color: Colors.black54)),
        const SizedBox(height: 8),
        BigButton('立即保存', _save),
        const SizedBox(height: 24),
      ],
    );
  }
}


// ================= 设定（人物 / 关系 / 世界） =================
class EntriesGroupTab extends StatefulWidget {
  final int bookId;
  const EntriesGroupTab({super.key, required this.bookId});

  @override
  State<EntriesGroupTab> createState() => _EntriesGroupTabState();
}

class _EntriesGroupTabState extends State<EntriesGroupTab> {
  String _kind = 'character';

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
        child: SizedBox(
          width: double.infinity,
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'character', label: Text('人物')),
              ButtonSegment(value: 'relation', label: Text('关系与家族')),
              ButtonSegment(value: 'world', label: Text('世界规则')),
            ],
            selected: {_kind},
            onSelectionChanged: (s) => setState(() => _kind = s.first),
          ),
        ),
      ),
      Expanded(child: EntriesTab(key: ValueKey(_kind), bookId: widget.bookId, kind: _kind)),
    ]);
  }
}
