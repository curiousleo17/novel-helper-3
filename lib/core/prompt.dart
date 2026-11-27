// 资料拼装：每次调用 AI 都是全新请求，由这里把所有资料拼成一条消息。
// 纯 Dart，无第三方依赖。

/// 占位的默认写作指令。正式版本发来后会替换这里；也可以随时在「设置」里改。
const String kDefaultWritingGuide = '你是长篇小说作者的写作助手，只负责写作。\n'
    '严格依据下面提供的人物、设定、停点记录和本章大意来写，不要擅自改动设定，不要让人物拥有停点记录之外的东西。\n'
    '用中文写作，文风自然克制，不要写总结、点评或解释，只输出被要求的内容。';

class EntryRef {
  final String kind; // character / relation / world
  final String text;
  const EntryRef(this.kind, this.text);
}

const Map<String, String> kKindLabels = {
  'character': '人物',
  'relation': '关系与家族',
  'world': '世界规则',
};

/// 取正文的最后 n 段（按换行分段，忽略空行）。
String lastParagraphs(String body, [int n = 3]) {
  final ps = body
      .split(RegExp(r'\r?\n'))
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList();
  if (ps.isEmpty) return '';
  final start = ps.length > n ? ps.length - n : 0;
  return ps.sublist(start).join('\n');
}

String buildPrompt({
  required String guide,
  required List<EntryRef> entries,
  required String prevTail,
  required String checkpoint,
  required String summary,
  required String instruction,
}) {
  final b = StringBuffer();
  b.writeln('【写作指令】');
  b.writeln(guide.trim());
  b.writeln();

  if (entries.isNotEmpty) {
    b.writeln('【本章相关的人物与设定】');
    for (final kind in ['character', 'relation', 'world']) {
      final items = entries.where((e) => e.kind == kind).toList();
      if (items.isEmpty) continue;
      b.writeln('〔${kKindLabels[kind]}〕');
      for (final e in items) {
        b.writeln(e.text.trim());
        b.writeln();
      }
    }
  }

  b.writeln('【上一章结尾（最后三段）】');
  b.writeln(prevTail.trim().isEmpty ? '（本章之前还没有已接受的章节）' : prevTail.trim());
  b.writeln();

  if (checkpoint.trim().isNotEmpty) {
    b.writeln('【停点记录（已接受到哪、各人手里有什么）】');
    b.writeln(checkpoint.trim());
    b.writeln();
  }

  b.writeln('【本章大意】');
  b.writeln(summary.trim());
  b.writeln();

  b.writeln('【当前任务】');
  b.write(instruction.trim());
  return b.toString();
}

// ---------- 各步骤的指令 ----------

String outlineInstruction({String? prevPlan, String? reason}) {
  const base =
      '请给出本章的写作方案，5 行以内，依次说明：核心场景、主角要做的选择、组织方式（这一章怎么展开）。只写方案，不要写正文。';
  if (prevPlan == null || prevPlan.trim().isEmpty) return base;
  final r = (reason == null || reason.trim().isEmpty)
      ? '（没有写理由，请换一个明显不同的思路）'
      : reason.trim();
  return '上一版方案：\n${prevPlan.trim()}\n\n我不要这一版，理由：$r\n\n'
      '请换一种，重新给出本章方案。$base';
}

String firstHalfInstruction({
  required String plan,
  String? current,
  String? feedback,
}) {
  const base = '请只写本章的前半部分正文，写到章节中段自然停住，不要写后半，不要写总结或说明，只输出正文。';
  if (current == null || current.trim().isEmpty) {
    return '本章已通过的方案：\n${plan.trim()}\n\n$base';
  }
  return '本章已通过的方案：\n${plan.trim()}\n\n当前的前半稿：\n${current.trim()}\n\n'
      '我的修改意见：${(feedback ?? '').trim()}\n\n请按意见重写前半部分。$base';
}

String secondHalfInstruction({
  required String plan,
  required String firstHalf,
  String? current,
  String? feedback,
}) {
  const base = '请接着前半写本章的后半部分，直到本章结束。只输出后半正文，不要重复前半，不要写总结或说明。';
  if (current == null || current.trim().isEmpty) {
    return '本章已通过的方案：\n${plan.trim()}\n\n已通过的前半：\n${firstHalf.trim()}\n\n$base';
  }
  return '本章已通过的方案：\n${plan.trim()}\n\n已通过的前半：\n${firstHalf.trim()}\n\n'
      '当前的后半稿：\n${current.trim()}\n\n我的修改意见：${(feedback ?? '').trim()}\n\n'
      '请按意见重写后半部分。$base';
}

// ---------- 导出 ----------

String chapterHeading(int idx, String title) {
  final t = title.trim();
  return t.isEmpty ? '第$idx章' : '第$idx章 $t';
}

String buildChapterText(int idx, String title, String body) =>
    '${chapterHeading(idx, title)}\n\n${body.trim()}\n';

class ChapterText {
  final int idx;
  final String title;
  final String body;
  const ChapterText(this.idx, this.title, this.body);
}

String buildBookText(String bookTitle, List<ChapterText> chapters) {
  final b = StringBuffer();
  b.writeln(bookTitle.trim());
  b.writeln();
  for (final c in chapters) {
    b.writeln(chapterHeading(c.idx, c.title));
    b.writeln();
    b.writeln(c.body.trim());
    b.writeln();
  }
  return b.toString();
}

String joinHalves(String first, String second) {
  final a = first.trimRight();
  final c = second.trimLeft();
  if (a.isEmpty) return c;
  if (c.isEmpty) return a;
  return '$a\n\n$c';
}
