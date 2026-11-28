// 聊天写作的核心逻辑（纯 Dart）：
// 1) 把 AI 的回复拆成「聊天文字」和「章节正文」；
// 2) 拼装每次发给 AI 的资料（程序自己拼，不依赖聊天接口的历史）；
// 3) 拼装「记账」请求，并宽松地解析 AI 返回的记录。
import 'prompt.dart';
import 'skills.dart';

class ChatTurn {
  final String role; // 'user' / 'ai'
  final String text;
  const ChatTurn(this.role, this.text);
}

class Segment {
  final bool isChapter;
  final int? idx; // 章号（AI 没写时为 null）
  final String title;
  final String text;
  final bool complete; // 有结束标记
  const Segment(this.isChapter, this.text, {this.idx, this.title = '', this.complete = true});
}

int? cnToInt(String s) {
  final t = s.trim();
  if (t.isEmpty) return null;
  final n = int.tryParse(t);
  if (n != null) return n;
  const d = {'零': 0, '〇': 0, '一': 1, '二': 2, '两': 2, '三': 3, '四': 4, '五': 5, '六': 6, '七': 7, '八': 8, '九': 9};
  var total = 0;
  var cur = 0;
  for (final ch in t.split('')) {
    if (d.containsKey(ch)) {
      cur = d[ch]!;
    } else if (ch == '十') {
      total += (cur == 0 ? 1 : cur) * 10;
      cur = 0;
    } else if (ch == '百') {
      total += (cur == 0 ? 1 : cur) * 100;
      cur = 0;
    } else {
      return null;
    }
  }
  return total + cur;
}

final RegExp _startRe = RegExp(
    r'[<＜《]{2,3}\s*正文\s*(?:第\s*([0-9零〇一二两三四五六七八九十百]+)\s*章)?[ \t　]*([^>＞》\n]*?)\s*[>＞》]{2,3}');
final RegExp _endRe = RegExp(r'[<＜《]{2,3}\s*完\s*[>＞》]{2,3}');

/// 把 AI 回复按标记拆开。没有标记就是一整段聊天文字。
List<Segment> splitReply(String reply) {
  final out = <Segment>[];
  var pos = 0;
  while (pos < reply.length) {
    final m = _startRe.firstMatch(reply.substring(pos));
    if (m == null) break;
    final startAbs = pos + m.start;
    final bodyStart = pos + m.end;
    if (startAbs > pos) {
      final chat = reply.substring(pos, startAbs).trim();
      if (chat.isNotEmpty) out.add(Segment(false, chat));
    }
    final rest = reply.substring(bodyStart);
    final e = _endRe.firstMatch(rest);
    final body = (e == null ? rest : rest.substring(0, e.start)).trim();
    out.add(Segment(true, body,
        idx: m.group(1) == null ? null : cnToInt(m.group(1)!),
        title: (m.group(2) ?? '').trim(),
        complete: e != null));
    pos = e == null ? reply.length : bodyStart + e.end;
  }
  if (pos < reply.length) {
    final tail = reply.substring(pos).trim();
    if (tail.isNotEmpty) out.add(Segment(false, tail));
  }
  return out;
}

/// 第一段有内容的章节正文。
Segment? firstChapter(List<Segment> segs) {
  for (final s in segs) {
    if (s.isChapter && s.text.trim().isNotEmpty) return s;
  }
  return null;
}

/// 放进「最近的对话」里时，把章节正文压成一行，避免重复占字数。
String compressForHistory(String reply) {
  final segs = splitReply(reply);
  if (!segs.any((s) => s.isChapter)) return reply.trim();
  final b = StringBuffer();
  for (final s in segs) {
    if (s.isChapter) {
      b.writeln('〔${s.idx == null ? '一章' : '第${s.idx}章'}正文，共 ${s.text.length} 字，已存档〕');
    } else {
      b.writeln(s.text);
    }
  }
  return b.toString().trim();
}

String chatOutputRules(int nextIdx) => '''- 作者说出的设定、偏好、经验，程序会在后台自动分类记录（只对这本书有效的记进这本书，对所有书都有效的记进作者的写作喜好）。记录的事你不用管，不要说“我记住了”“我会始终遵循”这类话，也不要复述作者刚说过的话来表示理解，直接按要求去做，或者讨论下一步。
- 你是和作者一起写这本书的合作者。作者提出想法、反馈或不满时，先弄明白背后的原因，像合作者一样讨论、给出你的判断和建议；作者说可以写了再写。
- 平常像聊天一样直接回答，自然简短，不要列提纲，不要客套。
- 只有当你写出了完整的一章（新写的一章，或按要求改写后的整章）时，才把整章正文放进标记里：第一行写 <<<正文 第N章 标题>>>，最后一行写 <<<完>>>。标记里只放小说正文，不放说明。
- N 是章号：写新的一章用第$nextIdx章；改写已有的章节，用原来的章号。
- 你写出的整章是草稿。作者看完说可以接着写时，程序会自动把它存档，存档的事你不用管，也不要提。
- 片段、试写、示例、讨论、出方案、提问时，不要用标记。
- 要写一章但关键信息不够时，先问一个最关键的问题，不要硬写。''';

String _entriesBlock(List<EntryRef> entries) {
  if (entries.isEmpty) return '';
  final b = StringBuffer();
  b.writeln('【这本书的人物与设定】');
  for (final kind in ['character', 'relation', 'world']) {
    final items = entries.where((e) => e.kind == kind).toList();
    if (items.isEmpty) continue;
    b.writeln('〔${kKindLabels[kind]}〕');
    for (final e in items) {
      b.writeln(e.text.trim());
      b.writeln();
    }
  }
  return b.toString();
}

String _clipTail(String s, int n) => s.length <= n ? s : s.substring(s.length - n);

/// 聊天写作每次发给 AI 的完整资料。
String buildChatPrompt({
  required String guide,
  String prefs = '',
  List<Skill> skills = const [],
  required List<EntryRef> entries,
  String prevTail = '', // 最近一章之前那一章的结尾（最后三段）
  int? latestIdx,
  String latestTitle = '',
  String latestBody = '',
  bool latestIsDraft = false,
  String checkpoint = '',
  List<ChatTurn> recent = const [],
  required String userMessage,
  required int nextIdx,
  int imageCount = 0,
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

  final eb = _entriesBlock(entries);
  if (eb.isNotEmpty) b.write('$eb\n');

  if (checkpoint.trim().isNotEmpty) {
    b.writeln('【停点记录（已接受到哪、各人手里有什么）】');
    b.writeln(checkpoint.trim());
    b.writeln();
  }

  if (prevTail.trim().isNotEmpty) {
    b.writeln('【再前一章的结尾（最后三段）】');
    b.writeln(prevTail.trim());
    b.writeln();
  }
  if (latestIdx != null && latestBody.trim().isNotEmpty) {
    b.writeln('【最近写好的一章：${chapterHeading(latestIdx, latestTitle)}（全文${latestIsDraft ? '；这是草稿，作者还没确认' : ''}）】');
    b.writeln(_clipTail(latestBody.trim(), 9000));
    b.writeln();
  } else {
    b.writeln('【最近写好的一章】');
    b.writeln('（这本书还没有写好的章节）');
    b.writeln();
  }

  if (recent.isNotEmpty) {
    b.writeln('【最近的对话】');
    for (final t in recent) {
      b.writeln('${t.role == 'user' ? '作者' : '你'}：${t.role == 'user' ? t.text.trim() : compressForHistory(t.text)}');
      b.writeln();
    }
  }

  b.writeln('【输出约定】');
  b.writeln(chatOutputRules(nextIdx));
  b.writeln();

  b.writeln('【作者这条消息】');
  b.write(userMessage.trim());
  if (imageCount > 0) b.write('\n（随消息附带了 $imageCount 张图片，请结合图片内容。）');
  return b.toString();
}

// ---------------- 记账：把对话里的信息分类记进资料 ----------------

class RecordItem {
  final String type; // add / edit / pref / accept
  final String kind; // character / relation / world（add/edit 才有）
  final int? index; // edit 的序号（从 1 开始）
  final String text;
  const RecordItem(this.type, this.kind, this.index, this.text);
}

/// 每轮对话后的「记账」请求：只整理人物/设定/写作经验，并判断作者是否接受了上一稿。
String buildRecordPrompt({
  required List<EntryRef> entries,
  required String userMessage,
  required String aiReply, // 已把章节正文压缩过
  int? pendingIdx, // 上一轮留下的待定稿章号
}) {
  final b = StringBuffer();
  b.writeln('你是小说资料管理员。下面是作者和写作助手刚才的一轮对话，以及这本书目前已经记录的资料。'
      '请只把需要记下来的新信息整理成记录，不要写小说，不要解释，不要加任何多余的话。');
  b.writeln();
  for (final kind in ['character', 'relation', 'world']) {
    final items = entries.where((e) => e.kind == kind).toList();
    b.writeln('【已有${kKindLabels[kind]}】');
    if (items.isEmpty) {
      b.writeln('（没有）');
    } else {
      for (var i = 0; i < items.length; i++) {
        b.writeln('[${i + 1}] ${items[i].text.trim()}');
      }
    }
    b.writeln();
  }
  b.writeln('【待定稿】');
  b.writeln(pendingIdx == null ? '（没有）' : '第$pendingIdx章已经写出，作者在这条消息之前还没有确认。');
  b.writeln();
  b.writeln('【作者这条消息】');
  b.writeln(userMessage.trim());
  b.writeln();
  b.writeln('【助手的回复】');
  b.writeln(_clipTail(aiReply.trim(), 4000));
  b.writeln();
  b.writeln('【输出格式】每条记录单独一行开头；没有任何要记的，就只写一个字：无');
  b.writeln('新增人物：一段文字');
  b.writeln('新增关系：一段文字');
  b.writeln('新增世界：一段文字');
  b.writeln('改人物[序号]：这一条改好后的完整文字');
  b.writeln('改关系[序号]：这一条改好后的完整文字');
  b.writeln('改世界[序号]：这一条改好后的完整文字');
  b.writeln('喜好：一条对所有书都适用的偏好或经验');
  b.writeln('接受上一稿：是');
  b.writeln();
  b.writeln('【分类原则】作者说的每一条信息，先判断它管多大范围：');
  b.writeln('- 只对这一本书有效（这本书的人物、关系、家族、世界规则、剧情设定）→ 用「新增人物/关系/世界」或「改…[序号]」。');
  b.writeln('- 对作者以后写的所有书都有效（喜欢什么题材、什么类型的人物和关系；文风、节奏、写法上的偏好和禁忌）→ 用「喜好」，写成一句不依赖具体剧情的通用规则。');
  b.writeln('- 作者明确说了“以后都这样”“所有小说都……”“加到写作程序里”这类话，一定要用「喜好」记下来，不能漏。');
  b.writeln('- 一句话两种范围都沾边时，两边都记：这本书记具体设定，喜好记通用倾向。');
  b.writeln('例：作者说“这本肯定是女女，而且我以后写的小说大部分都是女女”，应输出：');
  b.writeln('新增世界：这本书是以女性角色和女女关系为中心的世界。');
  b.writeln('喜好：作者写的小说大部分是女女题材，以女性角色和女女关系为中心。');
  b.writeln('例：作者说“开头太慢了”，应输出：');
  b.writeln('喜好：开头直接进入冲突，不要铺垫太久。');
  b.writeln();
  b.writeln('【规则】');
  b.writeln('- 只记作者明确说出的确定信息。讨论中的假设、助手自己的建议、还没定的想法，不要记。');
  b.writeln('- 已有的内容不要重复记。已有人物或设定有变化，用「改…[序号]」写出改好后的完整文字。');
  b.writeln('- 「喜好」不要写具体剧情，要能用在以后任何一本书上。');
  b.writeln('- 只有在【待定稿】存在，并且作者这条消息表示满意、同意，或要接着写、写下一章时，才写「接受上一稿：是」。作者要求修改、不满意、还在讨论时，不要写。');
  b.writeln('- 每条一段话，简洁具体。');
  return b.toString();
}

/// 章节被接受后，更新停点记录的请求。回复整段就是新的停点记录。
String buildCheckpointPrompt({
  required String oldCheckpoint,
  required int idx,
  required String title,
  required String body,
}) {
  final b = StringBuffer();
  b.writeln('你是小说资料管理员。作者刚刚接受了一章，请据此更新「停点记录」。');
  b.writeln('停点记录是一段文字，记录：故事已经接受到哪里、主要人物现在各自手里有什么（物品、信息、处境、关系的最新状态）。');
  b.writeln();
  b.writeln('【原停点记录】');
  b.writeln(oldCheckpoint.trim().isEmpty ? '（没有）' : oldCheckpoint.trim());
  b.writeln();
  b.writeln('【刚接受的${chapterHeading(idx, title)}（全文）】');
  b.writeln(_clipTail(body.trim(), 9000));
  b.writeln();
  b.writeln('【要求】');
  b.writeln('- 直接输出新的完整停点记录，不要任何前言、标题或解释。');
  b.writeln('- 保留原停点里仍然有效的内容，加上这一章带来的新变化，删掉已经过时的。');
  b.writeln('- 只写正文里确实发生的事实，不要推测，不要写下一章该怎么写。');
  b.writeln('- 简洁，分条或分段都可以。');
  return b.toString();
}

final RegExp _recRe = RegExp(
    r'^\s*(?:[-*•]\s*)?(新增人物|新增关系|新增世界|改人物\s*\[?\s*(\d+)\s*\]?|改关系\s*\[?\s*(\d+)\s*\]?|改世界\s*\[?\s*(\d+)\s*\]?|喜好|接受上一稿)\s*[：:]\s*(.*)$');

/// 宽松解析：认不出的行直接忽略，不报错。
List<RecordItem> parseRecords(String text) {
  final out = <RecordItem>[];
  String? type;
  String kind = '';
  int? index;
  final buf = <String>[];

  void flush() {
    if (type != null) {
      final t = buf.join('\n').trim();
      if (t.isNotEmpty) out.add(RecordItem(type!, kind, index, t));
    }
    type = null;
    buf.clear();
  }

  for (final line in text.replaceAll('\r', '').split('\n')) {
    final m = _recRe.firstMatch(line);
    if (m != null) {
      flush();
      final head = m.group(1)!;
      index = null;
      kind = '';
      if (head.startsWith('新增')) {
        type = 'add';
        kind = head.contains('人物') ? 'character' : head.contains('关系') ? 'relation' : 'world';
      } else if (head.startsWith('改')) {
        type = 'edit';
        kind = head.contains('人物') ? 'character' : head.contains('关系') ? 'relation' : 'world';
        index = int.tryParse(m.group(2) ?? m.group(3) ?? m.group(4) ?? '');
        if (index == null) type = null;
      } else if (head == '接受上一稿') {
        type = 'accept';
      } else {
        type = 'pref';
      }
      buf.add(m.group(5) ?? '');
    } else if (type != null) {
      buf.add(line);
    }
  }
  flush();
  // 「接受上一稿：否」之类不算接受
  return out.where((r) => r.type != 'accept' || r.text.trim().startsWith('是')).toList();
}

String describeRecord(RecordItem r) {
  String clip(String t) => t.length <= 24 ? t : '${t.substring(0, 24)}…';
  switch (r.type) {
    case 'add':
      return '【这本书】新增${kKindLabels[r.kind]}：${clip(r.text)}';
    case 'edit':
      return '【这本书】修改${kKindLabels[r.kind]}[${r.index}]：${clip(r.text)}';
    case 'accept':
      return '你确认了上一稿';
    default:
      return '【所有书通用】写作喜好：${clip(r.text)}';
  }
}


class DraftPlan {
  final int idx; // 这份新草稿要写进的章号
  final bool movedOn; // 作者已经往下一章走了 → 上一份待定稿视为已接受
  final bool revisedSame; // 是在改同一章
  const DraftPlan(this.idx, this.movedOn, this.revisedSame);
}

/// 决定新写出的章节正文放进哪一章，以及上一份待定稿要不要自动存档。
/// - AI 写明了章号就用它；没写：有待定稿就当作改那一章，没有就是下一章。
/// - 新章号比待定稿大 = 往下一章写了 = 上一份自动存档。
DraftPlan planDraft({int? blockIdx, int? pendingIdx, required int maxIdx}) {
  final idx = blockIdx ?? (pendingIdx ?? (maxIdx + 1));
  final moved = pendingIdx != null && idx > pendingIdx;
  final same = pendingIdx != null && idx == pendingIdx;
  return DraftPlan(idx, moved, same);
}

/// 往「我的写作喜好」末尾追加一条。
String appendPref(String old, String item) {
  final t = item.trim();
  if (old.trim().isEmpty) return '- $t';
  return '${old.trimRight()}\n- $t';
}

/// 作者是否明确表示「这条对所有书都适用 / 要加进写作程序」。
/// 命中时，即使后台 AI 没记，程序也会把作者原话记进写作喜好。
bool mentionsGlobalScope(String t) {
  const keys = [
    '写作程序', '所有小说', '所有的小说', '每本小说', '每一本小说', '每本书', '所有书',
    '以后都', '以后所有', '以后写的', '贯穿所有', '贯穿每', '永久', '一直都要',
  ];
  return keys.any(t.contains);
}
