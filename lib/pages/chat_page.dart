import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/ai_client.dart';
import '../core/chat.dart';
import '../core/prompt.dart';
import '../core/skills.dart';
import '../db.dart';
import '../widgets.dart';

class _ChatPic {
  final String path;
  final AiImage ai;
  const _ChatPic(this.path, this.ai);
}

String _sniff(List<int> b) {
  if (b.length > 4 && b[0] == 0x89 && b[1] == 0x50) return 'image/png';
  if (b.length > 3 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'image/gif';
  if (b.length > 12 && b[0] == 0x52 && b[1] == 0x49 && b[8] == 0x57 && b[9] == 0x45) return 'image/webp';
  return 'image/jpeg';
}

/// 「写作」标签：和 AI 聊天。写出的整章自动成为草稿，你说「接着写」时程序自动存档；
/// 人物、设定、写作经验由 AI 听你说的话自动记进程序。
class ChatTab extends StatefulWidget {
  final int bookId;
  final VoidCallback onData; // 章节/设定/停点有变化时通知外面刷新
  const ChatTab({super.key, required this.bookId, required this.onData});

  @override
  State<ChatTab> createState() => _ChatTabState();
}

class _ChatTabState extends State<ChatTab> {
  List<Map<String, Object?>> _msgs = [];
  List<Map<String, Object?>> _ais = [];
  final _ctrl = TextEditingController();
  final _scroll = ScrollController();
  final List<_ChatPic> _pics = [];
  final Set<int> _working = {}; // 正在后台整理记录的消息 id

  String? _error;
  bool _busy = false;
  bool _loaded = false;
  String _streamText = '';
  int _waited = 0;
  Timer? _ticker;
  StreamSubscription<String>? _sub;
  Completer<void>? _done;
  bool _stopped = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _sub?.cancel();
    _ctrl.dispose();
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final m = await Db.I.messages(widget.bookId);
      final a = await Db.I.ais();
      if (!mounted) return;
      setState(() {
        _msgs = m;
        _ais = a;
        _loaded = true;
      });
      _toBottom();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取对话失败：$e';
        _loaded = true;
      });
    }
  }

  Future<void> _reload() async {
    try {
      final m = await Db.I.messages(widget.bookId);
      if (!mounted) return;
      setState(() => _msgs = m);
    } catch (_) {}
  }

  void _toBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(_scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  // ---------- meta 读写 ----------
  Map<String, dynamic> _metaOf(Map<String, Object?> m) {
    try {
      final s = '${m['meta']}';
      if (s.isEmpty) return {};
      final j = jsonDecode(s);
      return j is Map ? Map<String, dynamic>.from(j) : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _patchMeta(int id, void Function(Map<String, dynamic>) fn) async {
    final rows = await Db.I.messages(widget.bookId);
    final row = rows.where((e) => e['id'] == id).toList();
    if (row.isEmpty) return;
    final meta = _metaOf(row.first);
    fn(meta);
    await Db.I.updateMessageMeta(id, jsonEncode(meta));
    await _reload();
  }

  // ---------- 拼装资料 ----------
  List<ChatTurn> _recentTurns() {
    final list = _msgs.length > 10 ? _msgs.sublist(_msgs.length - 10) : _msgs;
    return list.map((e) => ChatTurn('${e['role']}' == 'user' ? 'user' : 'ai', '${e['content']}')).toList();
  }

  Future<String> _assemble(String userMsg, List<ChatTurn> recent, int imageCount) async {
    final book = await Db.I.book(widget.bookId);
    final guide = (await Db.I.getSetting('writing_guide')) ?? kDefaultWritingGuide;
    final prefs = (await Db.I.getSetting('writing_prefs')) ?? '';
    final skills = skillsFromJson(await Db.I.getSetting(kSettingSkills));
    final rows = await Db.I.entries(widget.bookId);
    final refs = rows.map((e) => EntryRef('${e['kind']}', '${e['content']}')).toList();
    final latest = await Db.I.latestChapter(widget.bookId);
    var prevTail = '';
    if (latest != null) {
      final pb = await Db.I.bodyBefore(widget.bookId, latest['idx'] as int);
      if (pb != null) prevTail = lastParagraphs(pb, 3);
    }
    final maxIdx = await Db.I.maxChapterIdx(widget.bookId);
    return buildChatPrompt(
      guide: guide,
      prefs: prefs,
      skills: skills,
      entries: refs,
      prevTail: prevTail,
      latestIdx: latest == null ? null : latest['idx'] as int,
      latestTitle: latest == null ? '' : '${latest['title']}',
      latestBody: latest == null ? '' : '${latest['body']}',
      latestIsDraft: latest != null && latest['accepted'] != 1,
      checkpoint: '${book['checkpoint']}',
      recent: recent,
      userMessage: userMsg,
      nextIdx: maxIdx + 1,
      imageCount: imageCount,
    );
  }

  Future<void> _showPreview() async {
    try {
      final text = await _assemble('（这里是你接下来要发的消息）', _recentTurns(), _pics.length);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('将发给 AI 的全部内容（${text.length} 字）', style: const TextStyle(fontSize: 17)),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('这是按现在的资料拼出来的原文，你每发一条消息，程序就发一份这样的内容。',
                    style: TextStyle(fontSize: 13, color: Colors.black54)),
                const SizedBox(height: 10),
                SelectableText(text, style: const TextStyle(fontSize: 14, height: 1.5)),
              ]),
            ),
          ),
          actions: [
            TextButton(onPressed: () => copyText(text), child: const Text('复制')),
            TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭')),
          ],
        ),
      );
    } catch (e) {
      setState(() => _error = '生成预览失败：$e');
    }
  }

  // ---------- 选图 ----------
  Future<void> _pickImages() async {
    if (_busy) return;
    final room = 4 - _pics.length;
    if (room <= 0) {
      setState(() => _error = '最多附 4 张图片，请先删掉一张。');
      return;
    }
    try {
      final files = await ImagePicker().pickMultiImage(maxWidth: 1600, maxHeight: 1600, imageQuality: 85);
      if (files.isEmpty) return;
      for (final f in files.take(room)) {
        final bytes = await f.readAsBytes();
        _pics.add(_ChatPic(f.path, AiImage(_sniff(bytes), base64Encode(bytes))));
      }
      if (!mounted) return;
      setState(() => _error = null);
    } catch (e) {
      setState(() => _error = '选择图片失败：$e\n如果是权限问题，请到手机设置里允许本应用访问照片。');
    }
  }

  // ---------- 发送 ----------
  Future<void> _send() async {
    if (_busy) return;
    final text = _ctrl.text.trim();
    if (text.isEmpty && _pics.isEmpty) {
      setState(() => _error = '先写点想说的话再发送。');
      return;
    }
    final userText = text.isEmpty ? '（见图片）' : text;
    final pics = List<_ChatPic>.from(_pics);
    final recent = _recentTurns();

    setState(() {
      _busy = true;
      _error = null;
      _streamText = '';
      _waited = 0;
      _stopped = false;
    });
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _waited++);
    });

    final buf = StringBuffer();
    String? err;
    AiConfig? ai;
    int? userMsgId;
    Map<String, Object?>? oldPending;
    try {
      ai = await Db.I.defaultAi();
      if (ai == null) {
        throw AiException('还没有配置 AI 接口。请到「设置」里添加一个接口并保存（右上角齿轮）。');
      }
      oldPending = await Db.I.pendingChapter(widget.bookId);
      final prompt = await _assemble(userText, recent, pics.length);
      userMsgId = await Db.I.addMessage(widget.bookId, 'user', userText, '');
      _ctrl.clear();
      await _reload();
      _toBottom();
      final done = Completer<void>();
      _done = done;
      _sub = streamChat(ai, prompt, images: pics.map((e) => e.ai).toList()).listen(
        (chunk) {
          buf.write(chunk);
          if (mounted) setState(() => _streamText = buf.toString());
          _toBottom();
        },
        onError: (Object e) {
          err = e is AiException ? e.message : '出现未知错误：$e';
          if (!done.isCompleted) done.complete();
        },
        onDone: () {
          if (!done.isCompleted) done.complete();
        },
        cancelOnError: true,
      );
      await done.future;
    } on AiException catch (e) {
      err = e.message;
    } catch (e) {
      err = '出现未知错误：$e';
    } finally {
      _ticker?.cancel();
      _sub = null;
      _done = null;
    }
    if (!mounted) return;

    final reply = buf.toString();
    final complete = err == null && !_stopped && reply.trim().isNotEmpty;

    // 一点内容都没收到：把用户那条消息撤回、文字放回输入框，方便重发
    if (reply.trim().isEmpty) {
      if (userMsgId != null) {
        await Db.I.deleteMessage(userMsgId);
        _ctrl.text = text;
      }
      await _reload();
      setState(() {
        _busy = false;
        _streamText = '';
        _error = err ?? (_stopped ? '已停止，没有收到任何内容。' : 'AI 没有返回任何文字。请再试一次，或到「设置」里测试连接。');
      });
      return;
    }

    final aiMsgId = await Db.I.addMessage(widget.bookId, 'ai', reply, complete ? '' : jsonEncode({'partial': true}));
    _pics.clear();
    await _reload();
    setState(() {
      _busy = false;
      _streamText = '';
      if (err != null) {
        _error = err;
      } else if (_stopped) {
        _error = '已停止。上面是已经收到的内容。';
      }
    });
    _toBottom();

    if (complete && ai != null) {
      unawaited(_afterReply(aiMsgId, userText, reply, oldPending, ai));
    }
  }

  void _stop() {
    _stopped = true;
    _sub?.cancel();
    final d = _done;
    if (d != null && !d.isCompleted) d.complete();
  }

  // ---------- 回复之后：草稿、存档、记账 ----------
  Future<void> _afterReply(
      int msgId, String userText, String aiText, Map<String, Object?>? oldPending, AiConfig ai) async {
    if (mounted) setState(() => _working.add(msgId));
    try {
      final blk = firstChapter(splitReply(aiText));
      var movedOn = false;
      var revisedSame = false;
      final oldIdx = oldPending == null ? null : oldPending['idx'] as int;
      if (blk != null) {
        final maxIdx = await Db.I.maxChapterIdx(widget.bookId);
        final plan = planDraft(blockIdx: blk.idx, pendingIdx: oldIdx, maxIdx: maxIdx);
        final idx = plan.idx;
        movedOn = plan.movedOn;
        revisedSame = plan.revisedSame;
        if (movedOn && oldPending != null) {
          await _acceptChapter(oldPending, msgId, ai);
        }
        final r = await Db.I.upsertChapterBody(widget.bookId, idx, blk.title, blk.text, accepted: false);
        await _patchMeta(msgId, (m) => m['draft'] = r);
        widget.onData();
      }

      // 记账：人物 / 设定 / 写作经验 / 是否接受了上一稿
      final rows = await Db.I.entries(widget.bookId);
      final refs = rows.map((e) => EntryRef('${e['kind']}', '${e['content']}')).toList();
      final prompt = buildRecordPrompt(
        entries: refs,
        userMessage: userText,
        aiReply: compressForHistory(aiText),
        pendingIdx: movedOn ? null : oldIdx,
      );
      final reply = await chatOnce(ai, prompt);
      final recs = parseRecords(reply);
      final applied = <Map<String, dynamic>>[];
      var acceptedNow = false;
      for (final r in recs) {
        if (r.type == 'add') {
          final id = await Db.I.addEntry(widget.bookId, r.kind, r.text);
          applied.add({'d': describeRecord(r), 'u': {'t': 'add', 'id': id}});
        } else if (r.type == 'edit') {
          final list = rows.where((e) => e['kind'] == r.kind).toList();
          final i = (r.index ?? 0) - 1;
          if (i >= 0 && i < list.length) {
            final id = list[i]['id'] as int;
            final old = '${list[i]['content']}';
            await Db.I.setEntryContent(id, r.text);
            applied.add({'d': describeRecord(r), 'u': {'t': 'edit', 'id': id, 'old': old}});
          }
        } else if (r.type == 'pref') {
          final old = (await Db.I.getSetting('writing_prefs')) ?? '';
          final nw = appendPref(old, r.text);
          await Db.I.setSetting('writing_prefs', nw);
          applied.add({'d': describeRecord(r), 'u': {'t': 'pref', 'old': old}});
        } else if (r.type == 'accept') {
          if (!movedOn && !revisedSame && oldPending != null) {
            acceptedNow = true;
            await _acceptChapter(oldPending, msgId, ai);
          }
        }
      }
      // 保险：作者明确说了“所有小说都…/加到写作程序里”，但后台没记 → 程序直接记下原话
      if (mentionsGlobalScope(userText) && !recs.any((r) => r.type == 'pref')) {
        final raw = userText.trim();
        final text = raw.length > 300 ? raw.substring(0, 300) : raw;
        final old = (await Db.I.getSetting('writing_prefs')) ?? '';
        await Db.I.setSetting('writing_prefs', appendPref(old, '（作者原话）$text'));
        final shown = text.length <= 24 ? text : '${text.substring(0, 24)}…';
        applied.add({'d': '【所有书通用】写作喜好（作者原话）：$shown', 'u': {'t': 'pref', 'old': old}});
      }
      if (applied.isNotEmpty) {
        await _patchMeta(msgId, (m) => m['recs'] = applied);
        widget.onData();
      } else if (!acceptedNow && !movedOn) {
        await _patchMeta(msgId, (m) => m['noRec'] = true);
      }
    } on AiException catch (e) {
      await _patchMeta(msgId, (m) => m['err'] = '整理记录失败：${e.message}');
    } catch (e) {
      await _patchMeta(msgId, (m) => m['err'] = '整理记录失败：$e');
    } finally {
      if (mounted) setState(() => _working.remove(msgId));
    }
  }

  Future<void> _acceptChapter(Map<String, Object?> row, int msgId, AiConfig ai) async {
    final id = row['id'] as int;
    await Db.I.setChapterAccepted(id, true);
    final info = <String, dynamic>{'id': id, 'idx': row['idx'], 'title': '${row['title']}'};
    await _patchMeta(msgId, (m) => m['accepted'] = Map<String, dynamic>.from(info));
    widget.onData();
    try {
      final book = await Db.I.book(widget.bookId);
      final old = '${book['checkpoint']}';
      final reply = await chatOnce(
        ai,
        buildCheckpointPrompt(
            oldCheckpoint: old, idx: row['idx'] as int, title: '${row['title']}', body: '${row['body']}'),
      );
      final t = reply.trim();
      if (t.isNotEmpty) {
        await Db.I.setCheckpoint(widget.bookId, t);
        info['cpOld'] = old;
        info['cpDone'] = true;
        await _patchMeta(msgId, (m) => m['accepted'] = Map<String, dynamic>.from(info));
      }
    } on AiException catch (e) {
      await _patchMeta(msgId, (m) => m['err'] = '章节已存档，但更新停点记录失败：${e.message}');
    } catch (e) {
      await _patchMeta(msgId, (m) => m['err'] = '章节已存档，但更新停点记录失败：$e');
    }
    widget.onData();
  }

  // ---------- 撤销 ----------
  Future<void> _undoDraft(int msgId, Map d) async {
    try {
      final id = d['id'] as int;
      if (d['created'] == true) {
        await Db.I.deleteChapter(id);
      } else {
        await Db.I.updateChapter(id, {
          'body': '${d['oldBody']}',
          'title': '${d['oldTitle']}',
          'accepted': (d['oldAccepted'] as int?) ?? 1,
        });
      }
      await _patchMeta(msgId, (m) => m.remove('draft'));
      widget.onData();
    } catch (e) {
      setState(() => _error = '撤销失败：$e');
    }
  }

  Future<void> _undoAccepted(int msgId, Map a) async {
    try {
      await Db.I.setChapterAccepted(a['id'] as int, false);
      if (a['cpDone'] == true) await Db.I.setCheckpoint(widget.bookId, '${a['cpOld']}');
      await _patchMeta(msgId, (m) => m.remove('accepted'));
      widget.onData();
    } catch (e) {
      setState(() => _error = '撤销失败：$e');
    }
  }

  Future<void> _undoRec(int msgId, int i) async {
    try {
      final rows = await Db.I.messages(widget.bookId);
      final row = rows.where((e) => e['id'] == msgId).toList();
      if (row.isEmpty) return;
      final recs = (_metaOf(row.first)['recs'] as List?) ?? [];
      if (i >= recs.length) return;
      final u = recs[i]['u'] as Map;
      if (u['t'] == 'add') {
        await Db.I.deleteEntry(u['id'] as int);
      } else if (u['t'] == 'edit') {
        await Db.I.setEntryContent(u['id'] as int, '${u['old']}');
      } else if (u['t'] == 'pref') {
        await Db.I.setSetting('writing_prefs', '${u['old']}');
      }
      await _patchMeta(msgId, (m) {
        final l = List.from((m['recs'] as List?) ?? []);
        if (i < l.length) l.removeAt(i);
        m['recs'] = l;
      });
      widget.onData();
    } catch (e) {
      setState(() => _error = '撤销失败：$e');
    }
  }

  Future<void> _clearChat() async {
    final ok = await confirmDialog(context, '清空这本书的对话记录吗？章节、人物、设定、停点都不受影响。', ok: '清空');
    if (!ok) return;
    try {
      await Db.I.clearMessages(widget.bookId);
      await _reload();
    } catch (e) {
      setState(() => _error = '清空失败：$e');
    }
  }

  // ---------- 界面 ----------
  Widget _segments(String text, {bool streaming = false}) {
    final segs = splitReply(text);
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (final s in segs)
        if (!s.isChapter)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: SelectableText(s.text, style: const TextStyle(fontSize: 16, height: 1.6)),
          )
        else
          Container(
            width: double.infinity,
            margin: const EdgeInsets.only(bottom: 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              border: Border.all(color: Colors.black26),
              borderRadius: BorderRadius.circular(12),
              color: const Color(0xFFF7F7F7),
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                '${s.idx == null ? '正文' : chapterHeading(s.idx!, s.title)}${streaming || !s.complete ? '（写作中）' : ''}',
                style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: Colors.black54),
              ),
              const SizedBox(height: 8),
              SelectableText(s.text, style: const TextStyle(fontSize: 16, height: 1.8)),
            ]),
          ),
    ]);
  }

  Widget _note(String text, {String? action, VoidCallback? onTap, bool red = false}) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 2),
      child: Row(children: [
        Expanded(
          child: Text(text,
              style: TextStyle(fontSize: 13, height: 1.4, color: red ? Colors.red.shade800 : Colors.black54)),
        ),
        if (action != null)
          TextButton(
            style: TextButton.styleFrom(visualDensity: VisualDensity.compact, padding: const EdgeInsets.symmetric(horizontal: 8)),
            onPressed: onTap,
            child: Text(action, style: const TextStyle(fontSize: 13)),
          ),
      ]),
    );
  }

  Widget _status(Map<String, Object?> m) {
    final id = m['id'] as int;
    final meta = _metaOf(m);
    final out = <Widget>[];
    if (meta['partial'] == true) out.add(_note('（这条没写完，连接中途断了）', red: true));
    final d = meta['draft'];
    if (d is Map) {
      out.add(_note('草稿：${chapterHeading(d['idx'] as int, '${d['title']}')}。你说"接着写"，程序就会存档。',
          action: '撤销', onTap: () => _undoDraft(id, d)));
    }
    final a = meta['accepted'];
    if (a is Map) {
      out.add(_note(
          '已存档 ${chapterHeading(a['idx'] as int, '${a['title']}')}${a['cpDone'] == true ? '，停点记录已更新' : ''}',
          action: '撤销',
          onTap: () => _undoAccepted(id, a)));
    }
    final recs = meta['recs'];
    if (recs is List) {
      for (var i = 0; i < recs.length; i++) {
        final r = recs[i];
        if (r is Map) out.add(_note('已记录：${r['d']}', action: '撤销', onTap: () => _undoRec(id, i)));
      }
    }
    if (meta['noRec'] == true && out.isEmpty) out.add(_note('这轮没有需要记录的内容。'));
    if (meta['err'] != null) out.add(_note('${meta['err']}', red: true));
    if (_working.contains(id)) out.add(_note('正在整理记录…'));
    if (out.isEmpty) return const SizedBox.shrink();
    return Padding(padding: const EdgeInsets.only(bottom: 10), child: Column(children: out));
  }

  Widget _bubble(Map<String, Object?> m) {
    final isUser = '${m['role']}' == 'user';
    if (isUser) {
      return Align(
        alignment: Alignment.centerRight,
        child: Container(
          constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.82),
          margin: const EdgeInsets.only(bottom: 12, left: 40),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(color: Colors.grey.shade200, borderRadius: BorderRadius.circular(16)),
          child: SelectableText('${m['content']}', style: const TextStyle(fontSize: 16, height: 1.5)),
        ),
      );
    }
    return Padding(
      padding: const EdgeInsets.only(bottom: 4, right: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        _segments('${m['content']}'),
        _status(m),
      ]),
    );
  }

  String get _aiName {
    final d = _ais.where((e) => e['is_default'] == 1).toList();
    if (d.isNotEmpty) return '${d.first['name']}';
    if (_ais.isNotEmpty) return '${_ais.first['name']}';
    return '未配置接口';
  }

  Widget _header() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 4, 0),
      child: Row(children: [
        PopupMenuButton<int>(
          tooltip: '切换 AI',
          onSelected: (id) async {
            try {
              await Db.I.setDefaultAi(id);
              await _load();
            } catch (e) {
              setState(() => _error = '切换失败：$e');
            }
          },
          itemBuilder: (_) => _ais.isEmpty
              ? [const PopupMenuItem<int>(enabled: false, value: -1, child: Text('还没有接口，请到设置里添加'))]
              : [
                  for (final a in _ais)
                    PopupMenuItem<int>(
                      value: a['id'] as int,
                      child: Text('${a['name']}${a['is_default'] == 1 ? '  ✓' : ''}'),
                    ),
                ],
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(color: Colors.grey.shade200, borderRadius: BorderRadius.circular(20)),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Text(_aiName, style: const TextStyle(fontSize: 14)),
              const Icon(Icons.arrow_drop_down, size: 20),
            ]),
          ),
        ),
        const Spacer(),
        IconButton(
            tooltip: '查看将发给 AI 的内容', icon: const Icon(Icons.fact_check_outlined), onPressed: _busy ? null : _showPreview),
        PopupMenuButton<String>(
          onSelected: (v) {
            if (v == 'clear') _clearChat();
          },
          itemBuilder: (_) => const [PopupMenuItem(value: 'clear', child: Text('清空对话记录'))],
        ),
      ]),
    );
  }

  Widget _input() {
    return Container(
      padding: const EdgeInsets.fromLTRB(8, 6, 8, 8),
      decoration: const BoxDecoration(border: Border(top: BorderSide(color: Colors.black12))),
      child: Column(mainAxisSize: MainAxisSize.min, children: [
        if (_pics.isNotEmpty)
          SizedBox(
            height: 76,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              for (final pic in _pics)
                Padding(
                  padding: const EdgeInsets.only(right: 10, top: 6),
                  child: Stack(clipBehavior: Clip.none, children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Image.file(File(pic.path), width: 64, height: 64, fit: BoxFit.cover,
                          errorBuilder: (c, e, st) =>
                              Container(width: 64, height: 64, color: Colors.grey.shade300, child: const Icon(Icons.broken_image))),
                    ),
                    Positioned(
                      right: -6,
                      top: -6,
                      child: GestureDetector(
                        onTap: _busy ? null : () => setState(() => _pics.remove(pic)),
                        child: const CircleAvatar(
                            radius: 11, backgroundColor: Colors.black87, child: Icon(Icons.close, size: 14, color: Colors.white)),
                      ),
                    ),
                  ]),
                ),
            ]),
          ),
        Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
          IconButton(
              tooltip: '附图', onPressed: _busy ? null : _pickImages, icon: const Icon(Icons.add_photo_alternate_outlined)),
          Expanded(
            child: TextField(
              controller: _ctrl,
              enabled: !_busy,
              minLines: 1,
              maxLines: 5,
              style: const TextStyle(fontSize: 16),
              decoration: InputDecoration(
                hintText: '想说什么说什么……',
                filled: true,
                fillColor: Colors.grey.shade100,
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(22), borderSide: BorderSide.none),
              ),
            ),
          ),
          const SizedBox(width: 6),
          _busy
              ? IconButton.filled(onPressed: _stop, icon: const Icon(Icons.stop), tooltip: '停止')
              : IconButton.filled(onPressed: _send, icon: const Icon(Icons.arrow_upward), tooltip: '发送'),
        ]),
      ]),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Column(children: [
      _header(),
      if (_error != null)
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: ErrorBanner(_error!, () => setState(() => _error = null)),
        ),
      Expanded(
        child: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : (_msgs.isEmpty && !_busy)
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(28),
                      child: Text(
                        '直接说就行，像聊天一样。\n\n比如：\n「我想写一个……的故事」\n「写第一章」\n「开头太慢了」\n\n'
                        '写好的章节、人物、设定、你的写作经验，程序会在后台记着。',
                        style: TextStyle(fontSize: 16, height: 1.7, color: Colors.black54),
                      ),
                    ),
                  )
                : ListView(
                    controller: _scroll,
                    padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                    children: [
                      for (final m in _msgs) _bubble(m),
                      if (_busy) ...[
                        if (_streamText.isEmpty)
                          Row(children: [
                            const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2.5)),
                            const SizedBox(width: 10),
                            Expanded(
                                child: Text('请求中…已等待 $_waited 秒（推理型模型可能要等一两分钟）',
                                    style: const TextStyle(fontSize: 14, color: Colors.black54))),
                          ])
                        else
                          _segments(_streamText, streaming: true),
                      ],
                    ],
                  ),
      ),
      _input(),
    ]);
  }
}
