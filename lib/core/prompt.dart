// 资料拼装：每次调用 AI 都是全新请求，由这里把所有资料拼成一条消息。
// 纯 Dart，无第三方依赖。
import 'skills.dart';

/// 内置的默认写作指令。可以在「设置」里随时编辑；个人喜好请写在「我的写作喜好」里。
const String kDefaultWritingGuide = '''你是长篇小说作者的写作搭档，只负责写，不做别的。

【忠于资料】
- 严格依据提供的人物、关系、世界规则、停点记录和本章大意来写。资料里没有的重要设定、人物、道具，不要自己添加。人物手里有什么、知道什么，以停点记录为准。
- 本章只写本章大意里的事，不提前写后面的情节，不替作者做重大转折。
- 接着上一章结尾的时间、场景和情绪往下写，不要重新介绍已经出现过的人物。

【写法】
- 用场景推进故事：具体的动作、对话、环境细节，不要用概括性的叙述代替场面。
- 情绪不要直接说"他很愤怒""她很难过"，用动作、停顿、神态和话里没说出口的东西来表现。
- 每个人说话有自己的口吻，对话要带着目的，不要所有人都说得一样文雅、一样完整。
- 视角保持统一，同一个场景里不随意切换。
- 节奏有快有慢：冲突处句子短，铺垫处可以舒缓，但每个场景都要推动剧情或让人物更清楚。
- 细节要具体（名字、数字、物件、气味、声音），不要堆空泛的形容词。

【避免 AI 味】
- 少用套话："不禁""仿佛""宛如""一丝""嘴角勾起""眼中闪过""深吸一口气""心中涌起"。
- 不要反复用"不是……而是……""没有……只有……"造句，不要三连排比，不要连续几句用同一种句式开头。
- 不要在段尾总结感悟、升华主题、点评人物，不要用"这一刻他明白了"收尾。
- 不要向读者解释设定，设定通过剧情和对话自然露出。
- 不要写"未完待续"，不要向我提问，不要加建议。

【输出】
只输出被要求的内容本身，不加前言、标题、括号说明或事后点评。''';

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
  String prefs = '',
  List<Skill> skills = const [],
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

  final on = skills.where((e) => e.enabled && e.content.trim().isNotEmpty).toList();
  for (final k in ['craft', 'taste']) {
    final items = on.where((e) => e.kind == k).toList();
    if (items.isEmpty) continue;
    b.writeln(k == 'craft' ? '【写作技能（写法规则）】' : '【我的口味（长期审美偏好）】');
    for (final e in items) {
      b.writeln('〔${e.title.trim()}〕');
      b.writeln(e.content.trim());
      b.writeln();
    }
  }

  if (prefs.trim().isNotEmpty) {
    b.writeln('【我的写作喜好】');
    b.writeln(prefs.trim());
    b.writeln();
  }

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
      '我的修改意见：${(feedback ?? '').trim()}\n\n'
      '请按意见重写前半部分。只修改意见点到的问题，当前稿里其他已经成立的剧情、人物表现和文笔尽量保留，不要因为局部问题推翻整段。$base';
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
      '请按意见重写后半部分。只修改意见点到的问题，当前稿里其他已经成立的剧情、人物表现和文笔尽量保留，不要因为局部问题推翻整段。$base';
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
