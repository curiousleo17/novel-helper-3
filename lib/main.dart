import 'dart:async';

import 'package:flutter/material.dart';

import 'db.dart';
import 'pages/book_page.dart';
import 'pages/settings_page.dart';
import 'widgets.dart';

void main() {
  runZonedGuarded(() {
    WidgetsFlutterBinding.ensureInitialized();
    FlutterError.onError = (d) {
      toast('程序出现意外错误：${d.exceptionAsString()}', error: true);
    };
    runApp(const NovelApp());
  }, (e, st) {
    toast('程序出现意外错误：$e', error: true);
  });
}

class NovelApp extends StatelessWidget {
  const NovelApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: '小说助手',
      debugShowCheckedModeBanner: false,
      scaffoldMessengerKey: messengerKey,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: Colors.black,
          dynamicSchemeVariant: DynamicSchemeVariant.monochrome,
          surface: Colors.white,
        ),
        scaffoldBackgroundColor: Colors.white,
        visualDensity: VisualDensity.comfortable,
      ),
      builder: (context, child) {
        final mq = MediaQuery.of(context);
        return MediaQuery(
          data: mq.copyWith(textScaler: const TextScaler.linear(0.88)),
          child: child!,
        );
      },
      home: const ShelfPage(),
    );
  }
}

class ShelfPage extends StatefulWidget {
  const ShelfPage({super.key});

  @override
  State<ShelfPage> createState() => _ShelfPageState();
}

class _ShelfPageState extends State<ShelfPage> {
  List<Map<String, Object?>> _books = [];
  String? _error;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final b = await Db.I.books();
      if (!mounted) return;
      setState(() {
        _books = b;
        _error = null;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取书库失败：$e';
        _loading = false;
      });
    }
  }

  Future<void> _add() async {
    final t = await inputDialog(context, '新建一本书', hint: '书名');
    if (t == null) return;
    if (t.trim().isEmpty) {
      toast('书名不能为空', error: true);
      return;
    }
    try {
      await Db.I.addBook(t.trim());
      await _load();
    } catch (e) {
      toast('新建失败：$e', error: true);
    }
  }

  Future<void> _rename(Map<String, Object?> b) async {
    final t = await inputDialog(context, '修改书名', initial: '${b['title']}');
    if (t == null) return;
    if (t.trim().isEmpty) {
      toast('书名不能为空', error: true);
      return;
    }
    try {
      await Db.I.renameBook(b['id'] as int, t.trim());
      await _load();
    } catch (e) {
      toast('修改失败：$e', error: true);
    }
  }

  Future<void> _delete(Map<String, Object?> b) async {
    final ok = await confirmDialog(
        context, '确定删除《${b['title']}》吗？这本书的所有章节、人物、设定都会一起删除，且无法恢复。',
        ok: '删除');
    if (!ok) return;
    try {
      await Db.I.deleteBook(b['id'] as int);
      await _load();
    } catch (e) {
      toast('删除失败：$e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('我的书架'),
        actions: [
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings),
            onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsPage())),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _add,
        icon: const Icon(Icons.add),
        label: const Text('新建书', style: TextStyle(fontSize: 17)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? ListView(padding: const EdgeInsets.all(16), children: [
                  ErrorBanner(_error!, () => setState(() => _error = null)),
                  BigButton('重试', _load),
                ])
              : _books.isEmpty
                  ? const Center(
                      child: Padding(
                        padding: EdgeInsets.all(24),
                        child: Text('还没有书。\n点右下角「新建书」开始。\n\n第一次使用请先点右上角齿轮，添加 AI 接口。',
                            textAlign: TextAlign.center, style: TextStyle(fontSize: 18, height: 1.6)),
                      ),
                    )
                  : ListView.builder(
                      padding: const EdgeInsets.fromLTRB(12, 12, 12, 96),
                      itemCount: _books.length,
                      itemBuilder: (c, i) {
                        final b = _books[i];
                        return Card(
                          child: ListTile(
                            contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                            title: Text('${b['title']}', style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                            trailing: PopupMenuButton<String>(
                              onSelected: (v) {
                                if (v == 'rename') _rename(b);
                                if (v == 'delete') _delete(b);
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(value: 'rename', child: Text('改书名')),
                                PopupMenuItem(value: 'delete', child: Text('删除这本书')),
                              ],
                            ),
                            onTap: () async {
                              await Navigator.push(
                                  context, MaterialPageRoute(builder: (_) => BookPage(bookId: b['id'] as int)));
                              _load();
                            },
                          ),
                        );
                      },
                    ),
    );
  }
}
