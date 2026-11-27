import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';

import '../core/ai_client.dart';
import '../core/prompt.dart';
import '../core/skills.dart';
import '../db.dart';
import '../widgets.dart';
import 'settings_page.dart';

const List<String> kStepNames = ['填写本章大意', '出方案', '审方案', '写前半', '审前半', '写后半', '整章通过'];

class _Pic {
  final String path;
  final AiImage ai;
  const _Pic(this.path, this.ai);
}

String _sniffMime(List<int> b) {
  if (b.length > 4 && b[0] == 0x89 && b[1] == 0x50) return 'image/png';
  if (b.length > 3 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'image/gif';
  if (b.length > 12 && b[0] == 0x52 && b[1] == 0x49 && b[8] == 0x57 && b[9] == 0x45) return 'image/webp';
  return 'image/jpeg';
}

class ChapterPage extends StatefulWidget {
  final int chapterId;
  const ChapterPage({super.key, required this.chapterId});

  @override
  State<ChapterPage> createState() => _ChapterPageState();
}

class _ChapterPageState extends State<ChapterPage> {
  Map<String, Object?> _ch = {};
  List<Map<String, Object?>> _entries = [];
  final Set<int> _selected = {};
  final List<_Pic> _pics = []; // 临时附图：只用于下一次调用，成功后清空，不存档
  bool _loaded = false;

  final _summaryC = TextEditingController();
  final _planC = TextEditingController();
  final _firstC = TextEditingController();
  final _secondC = TextEditingController();
  final _bodyC = TextEditingController();
  final _reasonC = TextEditingController();
  final _feedbackC = TextEditingController();

  String? _error;
  bool _busy = false;
  String _streamField = ''; // plan / first_half / second_half
  String _streamText = '';
  bool _partial = false; // 有一段没存的半截内容，等用户决定
  int _waited = 0;
  Timer? _ticker;
  StreamSubscription<String>? _sub;
  Completer<void>? _done;
  Timer? _saveTimer;

  int get _step => (_ch['step'] as int?) ?? 1;
  bool get _accepted => _ch['accepted'] == 1;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _ticker?.cancel();
    _saveTimer?.cancel();
    _sub?.cancel();
    for (final c in [_summaryC, _planC, _firstC, _secondC, _bodyC, _reasonC, _feedbackC]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final ch = await Db.I.chapter(widget.chapterId);
      final es = await Db.I.entries(ch['book_id'] as int);
      if (!mounted) return;
      setState(() {
        _ch = ch;
        _entries = es;
        _selected
          ..clear()
          ..addAll('${ch['selected']}'.split(',').where((e) => e.isNotEmpty).map(int.parse));
        _summaryC.text = '${ch['summary']}';
        _planC.text = '${ch['plan']}';
        _firstC.text = '${ch['first_half']}';
        _secondC.text = '${ch['second_half']}';
        _bodyC.text = '${ch['body']}';
        _loaded = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = '读取本章失败：$e';
        _loaded = true;
      });
    }
  }

  Future<void> _save(Map<String, Object?> vals) async {
    await Db.I.updateChapter(widget.chapterId, vals);
    _ch.addAll(vals);
  }

  /// 手动编辑的文字：停顿 0.6 秒后自动存档。
  void _autoSave(String field, TextEditingController c) {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), () async {
      try {
        await _save({field: c.text});
      } catch (e) {
        if (mounted) setState(() => _error = '自动保存失败：$e');
      }
    });
  }

  void _fail(String msg) {
    if (!mounted) return;
    setState(() => _error = msg);
  }

  Future<void> _goStep(int s) async {
    try {
      await _save({'step': s});
      if (mounted) {
        setState(() {
          _error = null;
          _partial = false;
          _streamText = '';
          _streamField = '';
        });
      }
    } catch (e) {
      _fail('保存进度失败：$e');
    }
  }

  // ---------- 拼装资料 ----------
  Future<String> _assemble(String instruction) async {
    final book = await Db.I.book(_ch['book_id'] as int);
    final guide = (await Db.I.getSetting('writing_guide')) ?? kDefaultWritingGuide;
    final prefs = (await Db.I.getSetting('writing_prefs')) ?? '';
    final skills = skillsFromJson(await Db.I.getSetting(kSettingSkills));
    final prev = await Db.I.prevAcceptedBody(_ch['book_id'] as int, _ch['idx'] as int);
    final refs = _entries
        .where((e) => _selected.contains(e['id'] as int))
        .map((e) => EntryRef('${e['kind']}', '${e['content']}'))
        .toList();
    return buildPrompt(
      guide: guide,
      prefs: prefs,
      skills: skills,
      entries: refs,
      prevTail: prev == null ? '' : lastParagraphs(prev, 3),
      checkpoint: '${book['checkpoint']}',
      summary: _summaryC.text,
      instruction: instruction,
    );
  }

  // ---------- 调用 AI（流式） ----------
  Future<void> _generate({
    required String field,
    required String Function() instruction,
    required TextEditingController target,
    required int nextStep,
    bool stayOnStep = false,
    VoidCallback? onSuccess,
  }) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
      _partial = false;
      _streamField = field;
      _streamText = '';
      _waited = 0;
    });
    _ticker?.cancel();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _waited++);
    });

    final buf = StringBuffer();
    String? err;
    var stopped = false;
    try {
      final ai = await Db.I.defaultAi();
      if (ai == null) {
        throw AiException('还没有配置 AI 接口。请点右上角齿轮进入「设置」，添加一个接口并保存。');
      }
      final note = _pics.isEmpty ? '' : '\n\n（本次随消息附带了 ${_pics.length} 张图片，请结合图片内容。）';
      final prompt = await _assemble(instruction() + note);
      final sendPics = _pics.map((e) => e.ai).toList();
      final done = Completer<void>();
      _done = done;
      _sub = streamChat(ai, prompt, images: sendPics).listen(
        (chunk) {
          buf.write(chunk);
          if (mounted) setState(() => _streamText = buf.toString());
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
      stopped = _stoppedByUser;
    } on AiException catch (e) {
      err = e.message;
    } catch (e) {
      err = '出现未知错误：$e';
    } finally {
      _ticker?.cancel();
      _sub = null;
      _done = null;
      _stoppedByUser = false;
    }

    final text = buf.toString();
    if (!mounted) return;

    if (err == null && !stopped && text.trim().isNotEmpty) {
      try {
        await _save({field: text, if (!stayOnStep) 'step': nextStep});
        target.text = text;
        setState(() {
          _pics.clear();
          _busy = false;
          _streamText = '';
          _streamField = '';
        });
        if (onSuccess != null) onSuccess();
      } catch (e) {
        setState(() {
          _busy = false;
          _partial = true;
          _error = '内容已生成，但保存到本地失败：$e\n内容还显示在下面，请复制保存，或再点一次「保留这段内容」。';
        });
      }
      return;
    }

    // 出错或被停止：已收到的内容保留在界面上，由用户决定要不要采用
    setState(() {
      _busy = false;
      _partial = text.trim().isNotEmpty;
      if (err != null) {
        _error = err;
      } else if (stopped) {
        _error = text.trim().isEmpty ? '已停止，没有收到任何内容。' : '已停止。下面是已经收到的内容，你可以保留它或重新来。';
      } else {
        _error = 'AI 没有返回任何文字。请再试一次，或到「设置」里测试连接。';
      }
      if (!_partial) _streamField = '';
    });
  }

  bool _stoppedByUser = false;

  void _stop() {
    _stoppedByUser = true;
    _sub?.cancel();
    final d = _done;
    if (d != null && !d.isCompleted) d.complete();
  }

  Future<void> _keepPartial() async {
    final field = _streamField;
    if (field.isEmpty) return;
    try {
      await _save({field: _streamText});
      final target = field == 'plan' ? _planC : (field == 'first_half' ? _firstC : _secondC);
      target.text = _streamText;
      setState(() {
        _partial = false;
        _streamText = '';
        _streamField = '';
        _error = null;
      });
      toast('已保留，可以直接修改或继续。');
    } catch (e) {
      _fail('保存失败：$e');
    }
  }

  // ---------- 各步骤动作 ----------
  Future<void> _step1Next() async {
    if (_summaryC.text.trim().isEmpty) {
      _fail('请先写本章大意（用大白话说这一章要发生什么）。');
      return;
    }
    try {
      await _save({
        'summary': _summaryC.text,
        'selected': _selected.join(','),
        'step': 2,
      });
      if (mounted) setState(() => _error = null);
    } catch (e) {
      _fail('保存失败：$e');
    }
  }

  Future<void> _makePlan() async {
    try {
      await _save({'summary': _summaryC.text, 'selected': _selected.join(',')});
    } catch (e) {
      _fail('保存失败：$e');
      return;
    }
    await _generate(
      field: 'plan',
      instruction: () => outlineInstruction(),
      target: _planC,
      nextStep: 3,
    );
  }

  Future<void> _changePlan() async {
    final old = _planC.text;
    final reason = _reasonC.text;
    await _generate(
      field: 'plan',
      instruction: () => outlineInstruction(prevPlan: old, reason: reason),
      target: _planC,
      nextStep: 3,
      stayOnStep: true,
      onSuccess: () => _reasonC.clear(),
    );
  }

  Future<void> _approvePlan() async {
    if (_planC.text.trim().isEmpty) {
      _fail('方案是空的，请先出方案。');
      return;
    }
    await _save({'plan': _planC.text});
    await _goStep(4);
  }

  Future<void> _writeFirst() => _generate(
        field: 'first_half',
        instruction: () => firstHalfInstruction(plan: _planC.text),
        target: _firstC,
        nextStep: 5,
      );

  Future<void> _rewriteFirst() async {
    if (_feedbackC.text.trim().isEmpty) {
      _fail('请先写修改意见，再点「按意见重写」。');
      return;
    }
    final cur = _firstC.text;
    final fb = _feedbackC.text;
    await _generate(
      field: 'first_half',
      instruction: () => firstHalfInstruction(plan: _planC.text, current: cur, feedback: fb),
      target: _firstC,
      nextStep: 5,
      stayOnStep: true,
      onSuccess: () => _feedbackC.clear(),
    );
  }

  Future<void> _approveFirst() async {
    if (_firstC.text.trim().isEmpty) {
      _fail('前半是空的，请先写前半。');
      return;
    }
    await _save({'first_half': _firstC.text});
    _feedbackC.clear();
    await _goStep(6);
  }

  Future<void> _writeSecond() => _generate(
        field: 'second_half',
        instruction: () => secondHalfInstruction(plan: _planC.text, firstHalf: _firstC.text),
        target: _secondC,
        nextStep: 6,
        stayOnStep: true,
      );

  Future<void> _rewriteSecond() async {
    if (_feedbackC.text.trim().isEmpty) {
      _fail('请先写修改意见，再点「按意见重写」。');
      return;
    }
    final cur = _secondC.text;
    final fb = _feedbackC.text;
    await _generate(
      field: 'second_half',
      instruction: () =>
          secondHalfInstruction(plan: _planC.text, firstHalf: _firstC.text, current: cur, feedback: fb),
      target: _secondC,
      nextStep: 6,
      stayOnStep: true,
      onSuccess: () => _feedbackC.clear(),
    );
  }

  Future<void> _approveSecond() async {
    if (_secondC.text.trim().isEmpty) {
      _fail('后半是空的，请先写后半。');
      return;
    }
    try {
      await _save({
        'second_half': _secondC.text,
        'body': joinHalves(_firstC.text, _secondC.text),
        'step': 7,
      });
      _bodyC.text = '${_ch['body']}';
      _feedbackC.clear();
      if (mounted) setState(() => _error = null);
    } catch (e) {
      _fail('保存失败：$e');
    }
  }

  Future<void> _acceptAndArchive() async {
    if (_bodyC.text.trim().isEmpty) {
      _fail('正文是空的，不能存档。');
      return;
    }
    try {
      await _save({'body': _bodyC.text, 'accepted': 1, 'step': 7});
      if (!mounted) return;
      setState(() => _error = null);
      toast('已接受并存档');
      await _editCheckpoint(afterAccept: true);
      if (!mounted) return;
      Navigator.pop(context);
    } catch (e) {
      _fail('存档失败：$e');
    }
  }

  Future<void> _editCheckpoint({bool afterAccept = false}) async {
    try {
      final book = await Db.I.book(_ch['book_id'] as int);
      if (!mounted) return;
      final c = TextEditingController(text: '${book['checkpoint']}');
      final result = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => AlertDialog(
          title: Text(afterAccept ? '更新停点记录' : '编辑停点记录'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (afterAccept)
                const Padding(
                  padding: EdgeInsets.only(bottom: 10),
                  child: Text('本章已存档。请把"已接受到哪、各人手里有什么"更新一下：', style: TextStyle(fontSize: 16)),
                ),
              TextField(
                controller: c,
                minLines: 8,
                maxLines: 14,
                style: const TextStyle(fontSize: 17, height: 1.5),
                decoration: const InputDecoration(border: OutlineInputBorder()),
              ),
            ]),
          ),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx), child: Text(afterAccept ? '稍后再改' : '取消')),
            TextButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('保存')),
          ],
        ),
      );
      if (result != null) {
        await Db.I.setCheckpoint(_ch['book_id'] as int, result);
        toast('停点记录已保存');
      }
    } catch (e) {
      toast('停点记录保存失败：$e', error: true);
    }
  }

  Future<void> _saveAcceptedBody() async {
    try {
      await _save({'body': _bodyC.text});
      toast('已保存修改');
    } catch (e) {
      _fail('保存失败：$e');
    }
  }

  String? _previewInstruction() {
    if (_accepted || _step >= 7) return null;
    final fb = _feedbackC.text.trim();
    switch (_step) {
      case 3:
        return _planC.text.trim().isEmpty
            ? outlineInstruction()
            : outlineInstruction(prevPlan: _planC.text, reason: _reasonC.text);
      case 4:
        return firstHalfInstruction(plan: _planC.text);
      case 5:
        return fb.isEmpty
            ? firstHalfInstruction(plan: _planC.text)
            : firstHalfInstruction(plan: _planC.text, current: _firstC.text, feedback: fb);
      case 6:
        return (_secondC.text.trim().isEmpty || fb.isEmpty)
            ? secondHalfInstruction(plan: _planC.text, firstHalf: _firstC.text)
            : secondHalfInstruction(
                plan: _planC.text, firstHalf: _firstC.text, current: _secondC.text, feedback: fb);
      default:
        return outlineInstruction();
    }
  }

  Future<void> _showPreview() async {
    final ins = _previewInstruction();
    if (ins == null) {
      toast('这一步不会调用 AI。');
      return;
    }
    try {
      final text = await _assemble(ins);
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text('将发给 AI 的全部内容（${text.length} 字）', style: const TextStyle(fontSize: 17)),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(
                  '这是按当前步骤、当前填写的内容拼出来的原文，点按钮时就发这些。'
                  '${_pics.isEmpty ? '' : '另外还会附带 ${_pics.length} 张图片。'}',
                  style: const TextStyle(fontSize: 13, color: Colors.black54),
                ),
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
      _fail('生成预览失败：$e');
    }
  }

  Future<void> _export() async {
    final body = _accepted ? _bodyC.text : joinHalves(_firstC.text, _secondC.text);
    if (body.trim().isEmpty) {
      _fail('这一章还没有正文，没有可导出的内容。');
      return;
    }
    await shareTextFile(chapterHeading(_ch['idx'] as int, '${_ch['title']}'),
        buildChapterText(_ch['idx'] as int, '${_ch['title']}', body));
  }

  Future<void> _pickImages() async {
    if (_busy) return;
    final room = 4 - _pics.length;
    if (room <= 0) {
      _fail('最多附 4 张图片，请先删掉一张。');
      return;
    }
    try {
      final files = await ImagePicker().pickMultiImage(maxWidth: 1600, maxHeight: 1600, imageQuality: 85);
      if (files.isEmpty) return;
      for (final f in files.take(room)) {
        final bytes = await f.readAsBytes();
        _pics.add(_Pic(f.path, AiImage(_sniffMime(bytes), base64Encode(bytes))));
      }
      if (!mounted) return;
      setState(() => _error = null);
      if (files.length > room) toast('最多附 4 张，多选的已忽略。');
    } catch (e) {
      _fail('选择图片失败：$e\n如果是权限问题，请到手机设置里允许本应用访问照片。');
    }
  }

  Widget _attach() {
    if (_showStream) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (_pics.isNotEmpty)
          SizedBox(
            height: 92,
            child: ListView(scrollDirection: Axis.horizontal, children: [
              for (final pic in _pics)
                Padding(
                  padding: const EdgeInsets.only(right: 10, top: 6),
                  child: Stack(clipBehavior: Clip.none, children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(12),
                      child: Image.file(File(pic.path), width: 80, height: 80, fit: BoxFit.cover,
                          errorBuilder: (c, e, st) => Container(
                              width: 80, height: 80, color: Colors.grey.shade300, child: const Icon(Icons.broken_image))),
                    ),
                    Positioned(
                      right: -6,
                      top: -6,
                      child: GestureDetector(
                        onTap: _busy ? null : () => setState(() => _pics.remove(pic)),
                        child: const CircleAvatar(
                            radius: 13, backgroundColor: Colors.black87, child: Icon(Icons.close, size: 16, color: Colors.white)),
                      ),
                    ),
                  ]),
                ),
            ]),
          ),
        OutlinedButton.icon(
          style: bigOutlineStyle,
          onPressed: _busy ? null : _pickImages,
          icon: const Icon(Icons.add_photo_alternate_outlined),
          label: Text(_pics.isEmpty ? '附图（可选）' : '再加一张（已附 ${_pics.length}/4）'),
        ),
        _hint('图片只用于下一次点 AI 按钮，发出去成功后自动清掉，不会存档。需要所用模型支持看图。'),
      ]),
    );
  }

  // ---------- 界面零件 ----------
  Widget _label(String t) => Padding(
        padding: const EdgeInsets.only(top: 6, bottom: 6),
        child: Text(t, style: const TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
      );

  Widget _hint(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Text(t, style: const TextStyle(fontSize: 15, color: Colors.black54, height: 1.4)),
      );

  Widget _editor(TextEditingController c, String field, {int minLines = 8, String? hint}) => TextField(
        controller: c,
        enabled: !_busy,
        minLines: minLines,
        maxLines: null,
        style: const TextStyle(fontSize: 18, height: 1.6),
        decoration: InputDecoration(border: const OutlineInputBorder(), hintText: hint),
        onChanged: (_) => _autoSave(field, c),
      );

  Widget _readonlyBox(String text) => Container(
        width: double.infinity,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: Colors.grey.shade100,
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: Colors.grey.shade400),
        ),
        child: SelectableText(text.isEmpty ? '（空）' : text, style: const TextStyle(fontSize: 17, height: 1.6)),
      );

  Widget _collapsed(String title, String text) => Card(
        child: ExpansionTile(
          title: Text(title, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
          childrenPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
          children: [_readonlyBox(text)],
        ),
      );

  /// 正在生成 / 半截内容 的显示区
  Widget _streamArea() {
    final waiting = _busy && _streamText.isEmpty;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (_busy) ...[
        Row(children: [
          const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 3)),
          const SizedBox(width: 12),
          Expanded(
            child: Text(waiting ? '请求中…已等待 $_waited 秒（推理型模型可能要等一两分钟）' : 'AI 正在写…（已等待 $_waited 秒）',
                style: const TextStyle(fontSize: 16)),
          ),
        ]),
        const SizedBox(height: 10),
      ],
      if (_streamText.isNotEmpty) ...[
        if (_partial && !_busy)
          _hint('下面是出错前已经收到的内容，还没有保存。'),
        _readonlyBox(_streamText),
      ],
      if (_busy) ...[
        const SizedBox(height: 10),
        BigButton('停止', _stop, outlined: true, icon: Icons.stop_circle_outlined),
      ],
      if (_partial && !_busy) ...[
        const SizedBox(height: 10),
        BigButton('保留这段内容', _keepPartial, icon: Icons.save_alt),
      ],
    ]);
  }

  bool get _showStream => _busy || _partial;

  List<Widget> _stepBody() {
    final disabled = _busy;
    switch (_step) {
      case 1:
        return [
          _label('本章大意'),
          _hint('用大白话写：这一章要发生什么。'),
          TextField(
            controller: _summaryC,
            minLines: 5,
            maxLines: null,
            style: const TextStyle(fontSize: 18, height: 1.6),
            decoration: const InputDecoration(border: OutlineInputBorder()),
            onChanged: (_) => _autoSave('summary', _summaryC),
          ),
          const SizedBox(height: 16),
          _label('本章相关的人物与设定'),
          _hint('勾选的条目会连同本章大意一起发给 AI。不勾选就不发。'),
          if (_entries.isEmpty) _hint('（这本书还没有人物和设定。可以先去书里的「人物」「关系」「世界」添加。）'),
          for (final kind in ['character', 'relation', 'world'])
            ..._entries.where((e) => e['kind'] == kind).isEmpty
                ? <Widget>[]
                : [
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Text(kKindLabels[kind]!, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w600)),
                    ),
                    for (final e in _entries.where((e) => e['kind'] == kind))
                      CheckboxListTile(
                        contentPadding: EdgeInsets.zero,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _selected.contains(e['id'] as int),
                        title: Text('${e['content']}',
                            maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16, height: 1.4)),
                        onChanged: (v) async {
                          setState(() {
                            if (v == true) {
                              _selected.add(e['id'] as int);
                            } else {
                              _selected.remove(e['id'] as int);
                            }
                          });
                          try {
                            await _save({'selected': _selected.join(',')});
                          } catch (err) {
                            _fail('保存勾选失败：$err');
                          }
                        },
                      ),
                  ],
          const SizedBox(height: 16),
          BigButton('下一步：出方案', _step1Next),
        ];
      case 2:
        return [
          _collapsed('本章大意', _summaryC.text),
          const SizedBox(height: 8),
          _hint('点「出方案」，AI 用 5 行以内说明核心场景、主角要做的选择、组织方式，不写正文。'),
          if (_showStream) _streamArea(),
          if (!_showStream && _planC.text.trim().isNotEmpty) ...[
            _label('现有方案'),
            _readonlyBox(_planC.text),
            const SizedBox(height: 12),
          ],
          const SizedBox(height: 8),
          _attach(),
          BigButton(_busy ? '请求中…' : (_planC.text.trim().isEmpty ? '出方案' : '重新出方案'), disabled ? null : _makePlan),
          if (!_busy && _planC.text.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            BigButton('不重出，去审方案', () => _goStep(3), outlined: true),
          ],
        ];
      case 3:
        return [
          _label('本次方案'),
          if (_showStream) _streamArea() else _editor(_planC, 'plan', minLines: 5),
          const SizedBox(height: 16),
          if (!_showStream) ...[
            BigButton('通过', disabled ? null : _approvePlan, icon: Icons.check),
            const SizedBox(height: 16),
            _label('不满意？换一种'),
            _hint('可以写一句理由（也可以不写）。程序会把上一版方案和理由一起发给 AI。'),
            TextField(
              controller: _reasonC,
              enabled: !_busy,
              minLines: 2,
              maxLines: null,
              style: const TextStyle(fontSize: 18),
              decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '例如：太平淡，想要更激烈的冲突'),
            ),
            const SizedBox(height: 10),
          ],
          _attach(),
          BigButton(_busy ? '请求中…' : '换一种', disabled ? null : _changePlan, outlined: true, icon: Icons.refresh),
        ];
      case 4:
        return [
          _collapsed('已通过的方案', _planC.text),
          const SizedBox(height: 8),
          _hint('点「写前半」，AI 只写本章的前半部分。'),
          if (_showStream) _streamArea(),
          if (!_showStream && _firstC.text.trim().isNotEmpty) ...[
            _label('现有前半'),
            _readonlyBox(_firstC.text),
            const SizedBox(height: 12),
          ],
          const SizedBox(height: 8),
          _attach(),
          BigButton(_busy ? '请求中…' : (_firstC.text.trim().isEmpty ? '写前半' : '重新写前半'), disabled ? null : _writeFirst),
          if (!_busy && _firstC.text.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            BigButton('不重写，去审前半', () => _goStep(5), outlined: true),
          ],
        ];
      case 5:
        return [
          _collapsed('已通过的方案', _planC.text),
          _label('前半正文'),
          _hint('可以直接在下面手动修改。'),
          if (_showStream) _streamArea() else _editor(_firstC, 'first_half', minLines: 12),
          const SizedBox(height: 16),
          if (!_showStream) ...[
            BigButton('通过', disabled ? null : _approveFirst, icon: Icons.check),
            const SizedBox(height: 16),
            _label('不满意？写修改意见'),
            TextField(
              controller: _feedbackC,
              enabled: !_busy,
              minLines: 3,
              maxLines: null,
              style: const TextStyle(fontSize: 18),
              decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '例如：开头太慢，直接从冲突写起'),
            ),
            const SizedBox(height: 10),
          ],
          _attach(),
          BigButton(_busy ? '请求中…' : '按意见重写', disabled ? null : _rewriteFirst, outlined: true, icon: Icons.edit_note),
        ];
      case 6:
        final hasSecond = _secondC.text.trim().isNotEmpty;
        return [
          _collapsed('已通过的方案', _planC.text),
          _collapsed('已通过的前半', _firstC.text),
          if (!hasSecond && !_showStream) ...[
            _hint('点「写后半」，AI 接着前半写到本章结束。'),
            const SizedBox(height: 8),
            _attach(),
          BigButton(_busy ? '请求中…' : '写后半', disabled ? null : _writeSecond),
          ] else ...[
            _label('后半正文'),
            _hint('可以直接在下面手动修改。'),
            if (_showStream) _streamArea() else _editor(_secondC, 'second_half', minLines: 12),
            const SizedBox(height: 16),
            if (!_showStream) ...[
              BigButton('通过', disabled ? null : _approveSecond, icon: Icons.check),
              const SizedBox(height: 16),
              _label('不满意？写修改意见'),
              TextField(
                controller: _feedbackC,
                enabled: !_busy,
                minLines: 3,
                maxLines: null,
                style: const TextStyle(fontSize: 18),
                decoration: const InputDecoration(border: OutlineInputBorder(), hintText: '例如：结尾要留个悬念'),
              ),
              const SizedBox(height: 10),
            ],
            _attach(),
          BigButton(_busy ? '请求中…' : '按意见重写', disabled ? null : _rewriteSecond, outlined: true, icon: Icons.edit_note),
          ],
        ];
      default: // 7
        return [
          _label('整章正文'),
          _hint('这是前半和后半合在一起的整章。可以最后手动改一改，然后点「接受并存档」。'),
          _editor(_bodyC, 'body', minLines: 16),
          const SizedBox(height: 16),
          BigButton('接受并存档', _acceptAndArchive, icon: Icons.archive),
        ];
    }
  }

  List<Widget> _acceptedBody() => [
        const OkBanner('本章已接受并存档。你仍然可以在下面手动修改正文。'),
        _label('本章正文'),
        TextField(
          controller: _bodyC,
          minLines: 16,
          maxLines: null,
          style: const TextStyle(fontSize: 18, height: 1.6),
          decoration: const InputDecoration(border: OutlineInputBorder()),
        ),
        const SizedBox(height: 16),
        BigButton('保存修改', _saveAcceptedBody),
        const SizedBox(height: 10),
        BigButton('编辑停点记录', () => _editCheckpoint(), outlined: true, icon: Icons.bookmark),
        const SizedBox(height: 10),
        BigButton('导出本章', _export, outlined: true, icon: Icons.ios_share),
      ];

  @override
  Widget build(BuildContext context) {
    final title = _loaded && _ch.isNotEmpty ? chapterHeading(_ch['idx'] as int, '${_ch['title']}') : '章节';
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop && _busy) {
          toast('AI 正在写，请先点「停止」或等它写完再返回。', error: true);
        }
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(title),
          actions: [
            if (!_accepted)
              IconButton(tooltip: '查看将发给 AI 的内容', icon: const Icon(Icons.fact_check_outlined), onPressed: _showPreview),
            if (!_accepted)
              IconButton(tooltip: '导出本章', icon: const Icon(Icons.ios_share), onPressed: _export),
            IconButton(
              tooltip: '设置',
              icon: const Icon(Icons.settings),
              onPressed: _busy
                  ? null
                  : () => Navigator.push(context, MaterialPageRoute(builder: (_) => const SettingsPage())),
            ),
          ],
        ),
        body: !_loaded
            ? const Center(child: CircularProgressIndicator())
            : ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_error != null) ErrorBanner(_error!, () => setState(() => _error = null)),
                  if (!_accepted) ...[
                    Text('第 $_step/7 步：${kStepNames[(_step - 1).clamp(0, 6)]}',
                        style: const TextStyle(fontSize: 22, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    LinearProgressIndicator(value: _step / 7, minHeight: 8),
                    if (_step > 1 && !_busy)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton.icon(
                          onPressed: () => _goStep(_step - 1),
                          icon: const Icon(Icons.arrow_back),
                          label: const Text('回到上一步', style: TextStyle(fontSize: 16)),
                        ),
                      )
                    else
                      const SizedBox(height: 12),
                    ..._stepBody(),
                  ] else
                    ..._acceptedBody(),
                  const SizedBox(height: 40),
                ],
              ),
      ),
    );
  }
}
