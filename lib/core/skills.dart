// 写作技能库：把一份带小标题的长文拆成一条条技能，每条可单独开关。
// 纯 Dart，无第三方依赖。
import 'dart:convert';

class Skill {
  String title;
  String kind; // craft（写法规则）/ taste（我的口味）
  String content;
  bool enabled;
  Skill(this.title, this.kind, this.content, this.enabled);

  Map<String, Object?> toJson() => {'t': title, 'k': kind, 'c': content, 'on': enabled};

  static Skill fromJson(Map j) => Skill(
        '${j['t'] ?? ''}',
        '${j['k'] ?? 'craft'}',
        '${j['c'] ?? ''}',
        j['on'] != false,
      );
}

const String kSettingSkills = 'skills_v1';

String skillsToJson(List<Skill> list) => jsonEncode(list.map((e) => e.toJson()).toList());

List<Skill> skillsFromJson(String? s) {
  if (s == null || s.trim().isEmpty) return [];
  try {
    final j = jsonDecode(s);
    if (j is List) {
      return j.whereType<Map>().map(Skill.fromJson).toList();
    }
  } catch (_) {}
  return [];
}

/// 技能总字数（只算开着的）。
int enabledChars(List<Skill> list) =>
    list.where((e) => e.enabled).fold(0, (n, e) => n + e.title.length + e.content.length);

/// 偏向"和 AI 聊天时怎么配合"的条目：在这个 App 里每次调用都是全新请求，
/// 它们起不了作用，导入时默认关闭（可手动打开）。
bool _looksLikeChatMeta(String title) =>
    title.contains('理解我的语言') || title.contains('协作与资料管理') || title.contains('写作协作');

class ParseResult {
  final List<Skill> skills;
  final int disabledCount;
  const ParseResult(this.skills, this.disabledCount);
}

String _stripMarks(String line) {
  var t = line.trim();
  t = t.replaceFirst(RegExp(r'^[#>\s]+'), '');
  t = t.replaceAll('**', '').replaceAll('__', '');
  return t.trim();
}

final RegExp _groupRe = RegExp(r'^[一二三四五六七八九十]+\s*[、.．]\s*(.+)$');
final RegExp _headRe = RegExp(r'^(\d{1,2})\s*[.、．]\s*(.+)$');
final RegExp _bulletRe = RegExp(r'^[\-\*\u2022\u00B7•·]+\s*');

String _groupKind(String groupTitle, String current) {
  if (groupTitle.contains('口味') || groupTitle.contains('喜好') || groupTitle.contains('偏好')) {
    return 'taste';
  }
  if (groupTitle.contains('写法') || groupTitle.contains('规则') || groupTitle.contains('技巧')) {
    return 'craft';
  }
  return current;
}

/// 解析规则：
/// - 「一、xxx」「二、xxx」这样的大标题决定分组（含"口味/喜好/偏好"的算"我的口味"，其余算"写法规则"）。
/// - 「1. xxx」这样的短行（≤30 字）是一条技能的标题，后面的行是它的内容，直到下一个标题。
/// - 如果整份文字里没有「1. xxx」小标题，就按大标题各拆成一条技能。
ParseResult parseSkills(String text) {
  final lines = text.replaceAll('\r', '').split('\n');
  var kind = 'craft';
  final out = <Skill>[];
  Skill? cur;
  final buf = <String>[];

  // 没有小标题时的兜底：按大标题拆
  final groupSkills = <Skill>[];
  Skill? curGroup;
  final gbuf = <String>[];

  void flush() {
    if (cur != null) {
      cur!.content = buf.join('\n').trim();
      if (cur!.content.isNotEmpty) out.add(cur!);
    }
    cur = null;
    buf.clear();
  }

  void flushGroup() {
    if (curGroup != null) {
      curGroup!.content = gbuf.join('\n').trim();
      if (curGroup!.content.isNotEmpty) groupSkills.add(curGroup!);
    }
    curGroup = null;
    gbuf.clear();
  }

  String bullet(String raw) {
    final t = raw.trim().replaceAll('**', '');
    if (t.isEmpty) return '';
    if (_bulletRe.hasMatch(t)) {
      return '- ${t.replaceFirst(_bulletRe, '').trim()}';
    }
    return t;
  }

  for (final raw in lines) {
    final s = _stripMarks(raw);
    if (s.isEmpty || RegExp(r'^[-_=*]{3,}$').hasMatch(s)) continue;

    final g = _groupRe.firstMatch(s);
    if (g != null && s.length <= 40) {
      flush();
      flushGroup();
      kind = _groupKind(g.group(1)!, kind);
      curGroup = Skill(g.group(1)!.trim(), kind, '', true);
      continue;
    }

    final h = _headRe.firstMatch(s);
    if (h != null && h.group(2)!.length <= 30 && !_bulletRe.hasMatch(raw.trim())) {
      flush();
      cur = Skill(h.group(2)!.trim(), kind, '', !_looksLikeChatMeta(h.group(2)!));
      continue;
    }

    final b = bullet(raw);
    if (b.isEmpty) continue;
    if (cur != null) buf.add(b);
    if (curGroup != null) gbuf.add(b);
  }
  flush();
  flushGroup();

  final result = out.isNotEmpty ? out : groupSkills;
  final disabled = result.where((e) => !e.enabled).length;
  return ParseResult(result, disabled);
}
