// 自测：用本地模拟服务器验证「测试连接」「出方案」在各种情况下的行为与中文提示。
// 运行：dart run tool/selftest.dart   （无需任何第三方包）
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../lib/core/ai_client.dart';
import '../lib/core/prompt.dart';
import '../lib/core/skills.dart';

int passed = 0;
int failed = 0;

void check(String name, bool ok, [String detail = '']) {
  if (ok) {
    passed++;
    stdout.writeln('  通过  $name');
  } else {
    failed++;
    stdout.writeln('  失败  $name   $detail');
  }
}

AiConfig cfg(int port, {String format = 'openai', String key = 'sk-test', String model = 'm1', String? base}) =>
    AiConfig(name: 't', format: format, baseUrl: base ?? 'http://127.0.0.1:$port', apiKey: key, model: model);

/// 返回 (收到的全部文字, 错误提示或 null)
Future<(String, String?)> run(AiConfig c, String prompt, {Duration? idle}) async {
  final buf = StringBuffer();
  String? err;
  try {
    await for (final s in streamChat(c, prompt, idleTimeout: idle ?? const Duration(seconds: 10), connectTimeout: const Duration(seconds: 3))) {
      buf.write(s);
    }
  } on AiException catch (e) {
    err = e.message;
  } catch (e) {
    err = '【未被包装的异常】$e';
  }
  return (buf.toString(), err);
}

String sse(List<String> datas) => datas.map((d) => 'data: $d\n\n').join();

Future<void> main() async {
  String lastBody = '';
  Map<String, String> lastHeaders = {};
  String lastPath = '';
  var mode = 'openai_ok';

  final server = await HttpServer.bind('127.0.0.1', 0);
  final port = server.port;
  server.listen((req) async {
    lastBody = await utf8.decoder.bind(req).join();
    lastPath = req.uri.path;
    lastHeaders = {};
    req.headers.forEach((k, v) => lastHeaders[k] = v.join(','));
    final res = req.response;
    Future<void> status(int code, String body, {String type = 'application/json'}) async {
      res.statusCode = code;
      res.headers.set('content-type', '$type; charset=utf-8');
      res.write(body);
      await res.close();
    }

    switch (mode) {
      case 'openai_ok':
        res.headers.set('content-type', 'text/event-stream; charset=utf-8');
        res.write(sse([
          jsonEncode({'choices': [{'delta': {'role': 'assistant'}}]}),
          jsonEncode({'choices': [{'delta': {'content': '你好，'}}]}),
          jsonEncode({'choices': [{'delta': {'reasoning_content': '想一想'}}]}),
          jsonEncode({'choices': [{'delta': {'content': '世界'}}]}),
          '[DONE]',
        ]));
        await res.close();
        break;
      case 'anthropic_ok':
        res.headers.set('content-type', 'text/event-stream; charset=utf-8');
        res.write('event: message_start\n${sse([jsonEncode({'type': 'message_start'})])}');
        res.write('event: content_block_delta\n${sse([jsonEncode({'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': '克劳德'}})])}');
        res.write('event: content_block_delta\n${sse([jsonEncode({'type': 'content_block_delta', 'delta': {'type': 'text_delta', 'text': '说你好'}})])}');
        res.write('event: message_stop\n${sse([jsonEncode({'type': 'message_stop'})])}');
        await res.close();
        break;
      case 'split_utf8':
        // 一个汉字的三个字节被拆在两个网络包里
        res.headers.set('content-type', 'text/event-stream; charset=utf-8');
        final bytes = utf8.encode(sse([jsonEncode({'choices': [{'delta': {'content': '汉字完整'}}]}), '[DONE]']));
        final cut = bytes.indexOf(utf8.encode('汉')[0]) + 1;
        res.add(bytes.sublist(0, cut));
        await res.flush();
        await Future.delayed(const Duration(milliseconds: 80));
        res.add(bytes.sublist(cut));
        await res.close();
        break;
      case 'whole_json_openai':
        await status(200, jsonEncode({'choices': [{'message': {'content': '一次性返回'}}]}));
        break;
      case 'whole_json_anthropic':
        await status(200, jsonEncode({'content': [{'type': 'text', 'text': '整段克劳德'}]}));
        break;
      case '401':
        await status(401, jsonEncode({'error': {'message': 'Incorrect API key provided'}}));
        break;
      case '403':
        await status(403, jsonEncode({'error': {'message': 'forbidden'}}));
        break;
      case '404_html':
        await status(404, '<html><body>Not Found</body></html>', type: 'text/html');
        break;
      case '400_model':
        await status(400, jsonEncode({'error': {'message': 'Model Not Exist'}}));
        break;
      case '429':
        await status(429, jsonEncode({'error': {'message': 'rate limit'}}));
        break;
      case '500':
        await status(500, 'Internal Server Error', type: 'text/plain');
        break;
      case 'empty_stream':
        res.headers.set('content-type', 'text/event-stream; charset=utf-8');
        res.write(sse(['[DONE]']));
        await res.close();
        break;
      case 'html_200':
        await status(200, '<html>登录页</html>', type: 'text/html');
        break;
      case 'error_in_stream':
        res.headers.set('content-type', 'text/event-stream; charset=utf-8');
        res.write(sse([
          jsonEncode({'choices': [{'delta': {'content': '前面写了一点'}}]}),
          jsonEncode({'error': {'message': 'upstream overloaded'}}),
        ]));
        await res.close();
        break;
      case 'cut_midway':
        final sock = await res.detachSocket(writeHeaders: false);
        final payload = utf8.encode(sse([jsonEncode({'choices': [{'delta': {'content': '写到一半'}}]})]));
        sock.add(utf8.encode('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n${payload.length.toRadixString(16)}\r\n'));
        sock.add(payload);
        sock.add(utf8.encode('\r\n'));
        await sock.flush();
        await Future.delayed(const Duration(milliseconds: 150));
        sock.destroy();
        break;
      case 'stall':
        final sk = await res.detachSocket(writeHeaders: false);
        final pl = utf8.encode(sse([jsonEncode({'choices': [{'delta': {'content': '然后卡住'}}]})]));
        sk.add(utf8.encode('HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n${pl.length.toRadixString(16)}\r\n'));
        sk.add(pl);
        sk.add(utf8.encode('\r\n'));
        await sk.flush();
        await Future.delayed(const Duration(seconds: 4));
        sk.destroy();
        break;
      default:
        await status(200, '{}');
    }
  });

  stdout.writeln('\n【一、配置检查（没发请求就能提示）】');
  var r = await run(cfg(port, base: ''), 'hi');
  check('地址为空有提示', r.$2 != null && r.$2!.contains('接口地址是空的'), '${r.$2}');
  r = await run(cfg(port, base: 'api.deepseek.com'), 'hi');
  check('地址没写 https:// 有提示', r.$2 != null && r.$2!.contains('格式不对'), '${r.$2}');
  r = await run(cfg(port, key: '  '), 'hi');
  check('密钥为空有提示', r.$2 != null && r.$2!.contains('API Key 是空的'), '${r.$2}');
  r = await run(cfg(port, model: ''), 'hi');
  check('模型名为空有提示', r.$2 != null && r.$2!.contains('模型名是空的'), '${r.$2}');

  stdout.writeln('\n【二、正常流式】');
  mode = 'openai_ok';
  r = await run(cfg(port), '你好');
  check('OpenAI 流式拼出正文，且不混入思考内容', r.$1 == '你好，世界' && r.$2 == null, '${r.$1} / ${r.$2}');
  check('OpenAI 请求路径是 /chat/completions', lastPath == '/chat/completions', lastPath);
  check('OpenAI 带 Bearer 密钥', lastHeaders['authorization'] == 'Bearer sk-test', '${lastHeaders['authorization']}');
  final sent = jsonDecode(lastBody);
  check('请求只有一条 user 消息（不带聊天历史）', (sent['messages'] as List).length == 1 && sent['stream'] == true && sent['model'] == 'm1');

  mode = 'anthropic_ok';
  r = await run(cfg(port, format: 'anthropic'), '你好');
  check('Anthropic 流式拼出正文', r.$1 == '克劳德说你好' && r.$2 == null, '${r.$1} / ${r.$2}');
  check('Anthropic 请求路径是 /v1/messages', lastPath == '/v1/messages', lastPath);
  check('Anthropic 带 x-api-key 和版本头', lastHeaders['x-api-key'] == 'sk-test' && lastHeaders['anthropic-version'] == '2023-06-01', '$lastHeaders');
  final sentA = jsonDecode(lastBody);
  check('Anthropic 请求带 max_tokens 和 stream', sentA['max_tokens'] != null && sentA['stream'] == true);

  r = await run(cfg(port, format: 'anthropic', base: 'http://127.0.0.1:$port/v1'), 'x');
  check('Anthropic 地址已带 /v1 时不重复拼', lastPath == '/v1/messages', lastPath);
  r = await run(cfg(port, base: 'http://127.0.0.1:$port/v1/'), 'x');
  check('OpenAI 地址带 /v1/ 也能正确拼接', lastPath == '/v1/chat/completions', lastPath);

  mode = 'split_utf8';
  r = await run(cfg(port), 'x');
  check('汉字被拆在两个网络包里也不乱码', r.$1 == '汉字完整' && r.$2 == null, '${r.$1} / ${r.$2}');

  mode = 'whole_json_openai';
  r = await run(cfg(port), 'x');
  check('服务器不走流式、一次性返回（OpenAI）也能显示', r.$1 == '一次性返回' && r.$2 == null, '${r.$1} / ${r.$2}');
  mode = 'whole_json_anthropic';
  r = await run(cfg(port, format: 'anthropic'), 'x');
  check('服务器不走流式、一次性返回（Anthropic）也能显示', r.$1 == '整段克劳德' && r.$2 == null, '${r.$1} / ${r.$2}');

  stdout.writeln('\n【三、出错时的中文提示】');
  Future<void> expectErr(String m, String mustContain, String label, {AiConfig? c}) async {
    mode = m;
    final res = await run(c ?? cfg(port), 'x');
    check(label, res.$2 != null && res.$2!.contains(mustContain), '得到：${res.$2}');
  }

  await expectErr('401', '密钥无效', '401 → 密钥无效，并带服务器原话');
  mode = '401';
  r = await run(cfg(port), 'x');
  check('401 提示里包含服务器原话', r.$2!.contains('Incorrect API key provided'), '${r.$2}');
  await expectErr('403', '没有权限', '403 → 没有权限');
  await expectErr('404_html', '找不到接口', '404 → 地址或模型名错');
  mode = '404_html';
  r = await run(cfg(port), 'x');
  check('返回网页时提示"地址很可能填错"', r.$2!.contains('网页'), '${r.$2}');
  await expectErr('400_model', '模型名', '400 → 提示模型名可能错');
  await expectErr('429', '太频繁', '429 → 频率或额度');
  await expectErr('500', '服务器出故障', '500 → 服务器故障');
  await expectErr('empty_stream', '空内容', '流式但没有任何文字 → 空内容提示');
  await expectErr('html_200', '格式不认识', '200 但返回网页 → 提示格式不认识');
  mode = 'error_in_stream';
  r = await run(cfg(port), 'x');
  check('生成中途服务器报错 → 有提示且保留已收到内容', r.$2 != null && r.$2!.contains('upstream overloaded') && r.$1 == '前面写了一点', '${r.$1} / ${r.$2}');
  mode = 'cut_midway';
  r = await run(cfg(port), 'x');
  check('流式中途断开 → 有提示且保留已收到内容', r.$2 != null && r.$2!.contains('中途被断开') && r.$1 == '写到一半', '${r.$1} / ${r.$2}');
  mode = 'stall';
  r = await run(cfg(port), 'x', idle: const Duration(seconds: 1));
  check('中途卡住不动 → 超时提示且保留已收到内容', r.$2 != null && r.$2!.contains('连接已中断') && r.$1 == '然后卡住', '${r.$1} / ${r.$2}');

  stdout.writeln('\n【四、网络问题】');
  final closed = await HttpServer.bind('127.0.0.1', 0);
  final closedPort = closed.port;
  await closed.close(force: true);
  r = await run(cfg(closedPort), 'x');
  check('端口没开（连接被拒绝）→ 有提示', r.$2 != null && r.$2!.contains('拒绝'), '${r.$2}');
  r = await run(cfg(port, base: 'https://no-such-host-abc123.invalid'), 'x');
  check('域名不存在 / 断网 → 有提示', r.$2 != null && (r.$2!.contains('找不到服务器') || r.$2!.contains('网络连接失败')), '${r.$2}');
  r = await run(cfg(port, base: 'https://127.0.0.1:$port'), 'x');
  check('明文服务器却用了 https:// → 有提示', r.$2 != null && !r.$2!.startsWith('【未被包装'), '${r.$2}');

  stdout.writeln('\n【四·附图】');
  mode = 'openai_ok';
  final img = [const AiImage('image/png', 'QUJD')];
  var buf2 = StringBuffer();
  await for (final c in streamChat(cfg(port), '看图', images: img)) {
    buf2.write(c);
  }
  var js = jsonDecode(lastBody);
  var content = js['messages'][0]['content'];
  check('OpenAI 附图：content 是数组，含文字和 data URI 图片',
      content is List && content[0]['type'] == 'text' && content[1]['image_url']['url'] == 'data:image/png;base64,QUJD' && buf2.toString() == '你好，世界');
  mode = 'anthropic_ok';
  buf2 = StringBuffer();
  await for (final c in streamChat(cfg(port, format: 'anthropic'), '看图', images: img)) {
    buf2.write(c);
  }
  js = jsonDecode(lastBody);
  content = js['messages'][0]['content'];
  check('Anthropic 附图：image 块在前，base64 格式正确',
      content is List && content[0]['type'] == 'image' && content[0]['source']['media_type'] == 'image/png' && content[0]['source']['data'] == 'QUJD' && content[1]['type'] == 'text');
  mode = 'openai_ok';
  await for (final _ in streamChat(cfg(port), '没图')) {}
  check('不附图时 content 仍是普通字符串', jsonDecode(lastBody)['messages'][0]['content'] is String);
  mode = '400_model';
  r = await run(cfg(port), 'x');
  final r400 = r.$2 ?? '';
  var imgErr = '';
  try {
    await for (final _ in streamChat(cfg(port), 'x', images: img)) {}
  } on AiException catch (e) {
    imgErr = e.message;
  }
  check('带图片遇到 400 → 提示可能不支持看图', imgErr.contains('不支持看图') && !r400.contains('不支持看图'), imgErr);

  stdout.writeln('\n【五、测试连接（chatOnce）】');
  mode = 'openai_ok';
  try {
    final t = await chatOnce(cfg(port), '请回复"成功"', maxTokens: 100);
    check('测试连接成功时返回 AI 的回复', t == '你好，世界');
  } catch (e) {
    check('测试连接成功时返回 AI 的回复', false, '$e');
  }
  mode = '401';
  try {
    await chatOnce(cfg(port), 'x');
    check('测试连接失败时抛出中文原因', false, '没抛异常');
  } on AiException catch (e) {
    check('测试连接失败时抛出中文原因', e.message.contains('密钥无效'), e.message);
  }

  await server.close(force: true);

  stdout.writeln('\n【六、资料拼装】');
  final p = buildPrompt(
    guide: 'GUIDE',
    entries: const [EntryRef('world', 'WORLD1'), EntryRef('character', 'CHAR1'), EntryRef('relation', 'REL1')],
    prevTail: 'TAIL',
    checkpoint: 'CHECKPOINT',
    summary: 'SUMMARY',
    instruction: 'INSTR',
  );
  final order = ['GUIDE', 'CHAR1', 'REL1', 'WORLD1', 'TAIL', 'CHECKPOINT', 'SUMMARY', 'INSTR'].map(p.indexOf).toList();
  var sorted = true;
  for (var i = 1; i < order.length; i++) {
    if (order[i - 1] < 0 || order[i] <= order[i - 1]) sorted = false;
  }
  check('顺序：写作指令→人物与设定→上一章结尾→停点→大意→任务', sorted, '$order');
  final pp = buildPrompt(guide: 'GUIDE', prefs: 'MYPREFS', entries: const [], prevTail: 'TAIL', checkpoint: '', summary: 'S', instruction: 'I');
  check('我的写作喜好紧跟写作指令之后', pp.indexOf('GUIDE') < pp.indexOf('MYPREFS') && pp.indexOf('MYPREFS') < pp.indexOf('TAIL'));
  check('没写喜好时不出现该标题', !buildPrompt(guide: 'g', entries: const [], prevTail: '', checkpoint: '', summary: 's', instruction: 'i').contains('我的写作喜好'));
  check('内置写作指令不再是占位版（含写法与去AI味规则）', kDefaultWritingGuide.length > 400 && kDefaultWritingGuide.contains('忠于资料') && kDefaultWritingGuide.contains('避免 AI 味'));
  check('第一章没有上一章时有说明', buildPrompt(guide: 'g', entries: const [], prevTail: '', checkpoint: '', summary: 's', instruction: 'i').contains('还没有已接受的章节'));
  check('没勾选设定、没有停点时不出现空标题', !buildPrompt(guide: 'g', entries: const [], prevTail: '', checkpoint: '', summary: 's', instruction: 'i').contains('【停点记录') );
  check('取最后三段（忽略空行）', lastParagraphs('一\n\n二\n三\r\n\r\n四\n五') == '三\n四\n五');
  check('不足三段时全取', lastParagraphs('甲\n\n乙') == '甲\n乙');
  check('空正文返回空', lastParagraphs('  \n ') == '');
  final o2 = outlineInstruction(prevPlan: 'OLDPLAN', reason: '太平淡');
  check('"换一种"带上上一版方案和理由', o2.contains('OLDPLAN') && o2.contains('太平淡') && o2.contains('5 行以内'));
  check('第一次出方案不带旧方案', !outlineInstruction().contains('上一版'));
  check('"换一种"不写理由也能发', outlineInstruction(prevPlan: 'P').contains('没有写理由'));
  check('写前半带方案', firstHalfInstruction(plan: 'PLAN').contains('PLAN') && firstHalfInstruction(plan: 'PLAN').contains('前半'));
  final f2 = firstHalfInstruction(plan: 'PLAN', current: 'CUR', feedback: 'FB');
  check('按意见重写前半带当前稿和意见', f2.contains('CUR') && f2.contains('FB'));
  final s1 = secondHalfInstruction(plan: 'PLAN', firstHalf: 'FIRST');
  check('写后半带已通过的前半', s1.contains('FIRST') && s1.contains('后半'));
  final s2 = secondHalfInstruction(plan: 'PLAN', firstHalf: 'FIRST', current: 'CUR2', feedback: 'FB2');
  check('按意见重写后半带前半、当前稿、意见', s2.contains('FIRST') && s2.contains('CUR2') && s2.contains('FB2'));
  check('合并前后半', joinHalves('前半\n', '\n后半') == '前半\n\n后半');
  check('导出单章格式', buildChapterText(3, '雨夜', '正文') == '第3章 雨夜\n\n正文\n');
  final bt = buildBookText('我的书', const [ChapterText(1, '开端', 'A'), ChapterText(2, '', 'B')]);
  check('导出整本格式', bt.startsWith('我的书\n') && bt.contains('第1章 开端') && bt.contains('第2章\n'));

  stdout.writeln('\n【七、写作技能库（导入 / 开关 / 拼装）】');
  const longDoc = """我的小说创作偏好｜完整整理版

适用范围：跨小说通用。

一、写法规则

1. 作者定位与创作责任

- AI必须以真正的小说主创身份工作。
- 作者必须有自己的判断。

2. 理解我的语言和真实意图

- 我说"没有感觉"，AI必须主动分析。

3. 人物塑造

- 人物首先必须像真实生活的人。
- 每个重要人物都应拥有自己的目标。

14. 写作协作与资料管理

- 每本小说应有独立的设定。

---

二、我个人的口味

1. 整体文学审美

- 我喜欢读起来像真正小说的作品。

2. 特别不喜欢的写法

- 不喜欢人物没有自己的目标。
""";
  final pr = parseSkills(longDoc);
  check('长文拆成 6 条技能', pr.skills.length == 6, '${pr.skills.map((e) => e.title).toList()}');
  check('小标题识别正确', pr.skills[0].title == '作者定位与创作责任' && pr.skills[2].title == '人物塑造');
  check('分组：一、写法规则 → craft，二、我个人的口味 → taste',
      pr.skills[0].kind == 'craft' && pr.skills[3].kind == 'craft' && pr.skills[4].kind == 'taste' && pr.skills[5].kind == 'taste');
  check('偏聊天协作的 2 条默认关闭，其余开启',
      pr.disabledCount == 2 && !pr.skills[1].enabled && !pr.skills[3].enabled && pr.skills[0].enabled && pr.skills[4].enabled);
  check('内容保留原话并按条分行', pr.skills[2].content == '- 人物首先必须像真实生活的人。\n- 每个重要人物都应拥有自己的目标。', pr.skills[2].content);
  check('开头的说明文字和分隔线不会混进技能', !pr.skills.any((e) => e.content.contains('适用范围') || e.content.contains('---')));

  const shortDoc = """### 一、写法规则

* AI必须承担真正的小说主创责任。
* 每章都要有明确的故事价值。

### 二、我个人的口味

* 喜欢成熟、自然、细腻的小说。
""";
  final ps = parseSkills(shortDoc);
  check('没有小标题的短版文档：按大标题各拆成一条', ps.skills.length == 2 && ps.skills[0].kind == 'craft' && ps.skills[1].kind == 'taste', '${ps.skills.length}');
  check('星号列表被规整成短横线', ps.skills[0].content.startsWith('- AI必须承担'));
  check('空文本/无结构文本识别不出内容', parseSkills('随便写一句话').skills.isEmpty && parseSkills('').skills.isEmpty);

  final back = skillsFromJson(skillsToJson(pr.skills));
  check('技能存取（JSON）往返不丢内容和开关', back.length == 6 && back[1].enabled == false && back[2].content == pr.skills[2].content && back[4].kind == 'taste');
  check('坏数据读成空列表，不崩', skillsFromJson('not json').isEmpty && skillsFromJson(null).isEmpty);
  check('字数只统计开着的', enabledChars(pr.skills) < enabledChars(pr.skills.map((e) => Skill(e.title, e.kind, e.content, true)).toList()));

  final sp = buildPrompt(guide: 'GUIDE', prefs: 'MYPREFS', skills: pr.skills, entries: const [EntryRef('character', 'CHAR1')], prevTail: 'TAIL', checkpoint: 'CP', summary: 'SUM', instruction: 'INSTR');
  final order2 = ['GUIDE', '人物首先必须像真实生活的人', '我喜欢读起来像真正小说的作品', 'MYPREFS', 'CHAR1', 'TAIL', 'CP', 'SUM', 'INSTR'].map(sp.indexOf).toList();
  var sorted2 = true;
  for (var i = 1; i < order2.length; i++) {
    if (order2[i - 1] < 0 || order2[i] <= order2[i - 1]) sorted2 = false;
  }
  check('顺序：写作指令→写法技能→我的口味→个人喜好栏→人物设定→上一章→停点→大意→任务', sorted2, '$order2');
  check('关闭的技能不会发给 AI', !sp.contains('我说"没有感觉"') && !sp.contains('每本小说应有独立的设定'));
  check('开着的技能按分组加标题', sp.contains('【写作技能（写法规则）】') && sp.contains('【我的口味（长期审美偏好）】'));
  check('没有技能时不出现技能标题', !buildPrompt(guide: 'g', entries: const [], prevTail: '', checkpoint: '', summary: 's', instruction: 'i').contains('写作技能'));
  check('按意见重写时带"只改点到的问题"', firstHalfInstruction(plan: 'P', current: 'C', feedback: 'F').contains('只修改意见点到的问题') && secondHalfInstruction(plan: 'P', firstHalf: 'A', current: 'C', feedback: 'F').contains('只修改意见点到的问题'));

  stdout.writeln('\n结果：通过 $passed 项，失败 $failed 项');
  exit(failed == 0 ? 0 : 1);
}
