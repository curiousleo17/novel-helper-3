// 纯 Dart（只用 dart:io / dart:convert），不依赖任何第三方包，便于单独测试。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

class AiConfig {
  final String name;
  final String format; // 'openai' 或 'anthropic'
  final String baseUrl;
  final String apiKey;
  final String model;
  const AiConfig({
    required this.name,
    required this.format,
    required this.baseUrl,
    required this.apiKey,
    required this.model,
  });
}

/// 临时附带给 AI 的图片（只用于这一次请求，不存档）。
class AiImage {
  final String mime; // image/jpeg、image/png ...
  final String base64Data;
  const AiImage(this.mime, this.base64Data);
}

/// 所有可预期的错误都包装成它，message 直接显示给用户（中文）。
class AiException implements Exception {
  final String message;
  AiException(this.message);
  @override
  String toString() => message;
}

String? validateConfig(AiConfig c) {
  final base = c.baseUrl.trim();
  if (base.isEmpty) {
    return '接口地址是空的。请到「设置」里填写，例如 https://api.deepseek.com';
  }
  final u = Uri.tryParse(base);
  if (u == null ||
      !(u.scheme == 'http' || u.scheme == 'https') ||
      u.host.isEmpty) {
    return '接口地址格式不对：必须以 http:// 或 https:// 开头，例如 https://api.deepseek.com';
  }
  if (c.apiKey.trim().isEmpty) {
    return 'API Key 是空的。请到「设置」里填写。';
  }
  if (c.model.trim().isEmpty) {
    return '模型名是空的。请到「设置」里填写，例如 deepseek-chat。';
  }
  return null;
}

Uri buildEndpoint(AiConfig c) {
  var base = c.baseUrl.trim();
  while (base.endsWith('/')) {
    base = base.substring(0, base.length - 1);
  }
  if (c.format == 'anthropic') {
    if (base.endsWith('/v1/messages')) return Uri.parse(base);
    if (base.endsWith('/v1')) return Uri.parse('$base/messages');
    return Uri.parse('$base/v1/messages');
  }
  if (base.endsWith('/chat/completions')) return Uri.parse(base);
  return Uri.parse('$base/chat/completions');
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

/// 从错误响应里尽量取出服务器的原话。
String extractErrorMessage(String body) {
  final t = body.trim();
  if (t.isEmpty) return '';
  if (t.startsWith('<')) {
    return '（服务器返回的是一个网页，不是接口数据，接口地址很可能填错了）';
  }
  try {
    final j = jsonDecode(t);
    if (j is Map) {
      final e = j['error'];
      if (e is Map && e['message'] != null) return _clip('${e['message']}', 300);
      if (e is String) return _clip(e, 300);
      if (j['message'] != null) return _clip('${j['message']}', 300);
    }
  } catch (_) {}
  return _clip(t, 200);
}

String describeHttpError(int status, String body, {bool hasImages = false}) {
  final detail = extractErrorMessage(body);
  String head;
  if (status == 400) {
    head = hasImages
        ? '服务器拒绝了请求（400）：这次带了图片，该模型可能不支持看图，或图片太大。先把图片去掉再试，或换一个支持看图的模型。'
        : '服务器拒绝了请求（400）：多半是模型名写错了，或发送的内容太长。';
  } else if (status == 401) {
    head = '密钥无效或已过期（401）：请检查 API Key 是否填对、是否多了空格，以及是否和接口地址属于同一家服务。';
  } else if (status == 402) {
    head = '账户余额不足（402）：请到服务商网站充值。';
  } else if (status == 403) {
    head = '没有权限（403）：密钥无权使用这个模型，或账号被限制、余额不足、所在地区不被允许。';
  } else if (status == 404) {
    head = '找不到接口（404）：请检查「接口地址」和「模型名」是否正确，以及选的格式（OpenAI 兼容 / Anthropic）是否对。';
  } else if (status == 408 || status == 504) {
    head = '服务器响应超时（$status）：请稍后重试。';
  } else if (status == 413) {
    head = '发送的内容太长（413）：请减少勾选的设定条目，或去掉图片。';
  } else if (status == 429) {
    head = '请求太频繁或额度已用完（429）：请等一会儿再试，或检查账户额度。';
  } else if (status >= 500) {
    head = 'AI 服务器出故障了（$status）：不是你的问题，请稍后重试。';
  } else {
    head = '服务器返回了异常状态（$status）。';
  }
  return detail.isEmpty ? head : '$head\n服务器原话：$detail';
}

AiException translateError(Object e, bool emitted) {
  if (e is AiException) return e;
  final kept = emitted ? '（已收到的内容已保留）' : '';
  if (e is SocketException) {
    final m = '${e.message} ${e.osError?.message ?? ''}'.toLowerCase();
    if (m.contains('failed host lookup') ||
        m.contains('nodename') ||
        m.contains('no address')) {
      return AiException('找不到服务器（域名解析失败）：请检查手机是否联网，以及接口地址有没有拼错。');
    }
    if (m.contains('refused')) {
      return AiException('连接被拒绝：服务器没有开放这个地址或端口，请检查接口地址。');
    }
    return AiException(
        '网络连接失败：请检查手机网络（或是否需要开代理）。$kept\n详细：${_clip(e.message, 120)}');
  }
  if (e is HandshakeException || e is TlsException) {
    return AiException(
        '安全连接（HTTPS）失败：可能是证书有问题、手机时间不对，或该地址应该用 http:// 而不是 https://。');
  }
  if (e is TimeoutException) {
    return AiException(emitted
        ? '等了很久没有新内容，连接已中断。$kept'
        : '连接超时：服务器长时间没有响应，请检查网络或稍后重试。');
  }
  if (e is HttpException) {
    return AiException('连接中途被断开。$kept 请重试。\n详细：${_clip(e.message, 120)}');
  }
  return AiException('出现未知错误：${_clip('$e', 200)}$kept');
}

String _errText(dynamic e) {
  if (e is Map) return '${e['message'] ?? e}';
  return '$e';
}

String _extractDelta(String format, Map j) {
  if (j['error'] != null) {
    throw AiException('AI 在生成过程中报错：${_clip(_errText(j['error']), 300)}');
  }
  if (format == 'anthropic') {
    final type = j['type'];
    if (type == 'content_block_delta') {
      final d = j['delta'];
      if (d is Map && d['text'] is String) return d['text'] as String;
    }
    return '';
  }
  final choices = j['choices'];
  if (choices is List && choices.isNotEmpty && choices.first is Map) {
    final c0 = choices.first as Map;
    final d = c0['delta'];
    if (d is Map && d['content'] is String) return d['content'] as String;
    if (c0['text'] is String) return c0['text'] as String;
  }
  return '';
}

/// 服务器没按流式返回、而是一次性返回完整 JSON 时的解析。
String _extractWhole(String format, Map j) {
  if (j['error'] != null) {
    throw AiException('AI 返回了错误：${_clip(_errText(j['error']), 300)}');
  }
  if (format == 'anthropic') {
    final c = j['content'];
    if (c is List) {
      return c
          .map((x) => (x is Map && x['text'] is String) ? x['text'] as String : '')
          .join();
    }
    return '';
  }
  final choices = j['choices'];
  if (choices is List && choices.isNotEmpty && choices.first is Map) {
    final c0 = choices.first as Map;
    final m = c0['message'];
    if (m is Map && m['content'] is String) return m['content'] as String;
    if (c0['text'] is String) return c0['text'] as String;
  }
  return '';
}

const _emptyMsg = 'AI 返回了空内容：连接是通的，但没有收到任何文字。'
    '可能是模型名不对、该模型不支持这种调用方式，或接口格式选错了。';

/// 流式调用：每次发出一段新文字。出错时抛 AiException（已收到的片段由调用方自己保留）。
Stream<String> streamChat(
  AiConfig c,
  String prompt, {
  int? maxTokens,
  List<AiImage> images = const [],
  Duration idleTimeout = const Duration(seconds: 120),
  Duration connectTimeout = const Duration(seconds: 20),
}) async* {
  final bad = validateConfig(c);
  if (bad != null) throw AiException(bad);
  final uri = buildEndpoint(c);
  final client = HttpClient()..connectionTimeout = connectTimeout;
  var emitted = false;
  try {
    Map<String, dynamic> body;
    if (c.format == 'anthropic') {
      final Object content = images.isEmpty
          ? prompt
          : [
              for (final im in images)
                {
                  'type': 'image',
                  'source': {'type': 'base64', 'media_type': im.mime, 'data': im.base64Data}
                },
              {'type': 'text', 'text': prompt},
            ];
      body = {
        'model': c.model.trim(),
        'max_tokens': maxTokens ?? 8192,
        'stream': true,
        'messages': [
          {'role': 'user', 'content': content}
        ],
      };
    } else {
      final Object content = images.isEmpty
          ? prompt
          : [
              {'type': 'text', 'text': prompt},
              for (final im in images)
                {
                  'type': 'image_url',
                  'image_url': {'url': 'data:${im.mime};base64,${im.base64Data}'}
                },
            ];
      body = {
        'model': c.model.trim(),
        'stream': true,
        'messages': [
          {'role': 'user', 'content': content}
        ],
      };
      if (maxTokens != null) body['max_tokens'] = maxTokens;
    }
    final req = await client.postUrl(uri);
    req.headers.set('content-type', 'application/json; charset=utf-8');
    req.headers.set('accept', 'text/event-stream, application/json');
    if (c.format == 'anthropic') {
      req.headers.set('x-api-key', c.apiKey.trim());
      req.headers.set('anthropic-version', '2023-06-01');
    } else {
      req.headers.set('authorization', 'Bearer ${c.apiKey.trim()}');
    }
    req.add(utf8.encode(jsonEncode(body)));
    final resp = await req.close().timeout(idleTimeout);

    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      var text = '';
      try {
        text = await resp
            .transform(const Utf8Decoder(allowMalformed: true))
            .join()
            .timeout(const Duration(seconds: 15));
      } catch (_) {}
      throw AiException(describeHttpError(resp.statusCode, text, hasImages: images.isNotEmpty));
    }

    final mime = resp.headers.contentType?.mimeType ?? '';
    if (mime == 'application/json') {
      final text = await resp
          .transform(const Utf8Decoder(allowMalformed: true))
          .join()
          .timeout(idleTimeout);
      dynamic j;
      try {
        j = jsonDecode(text);
      } catch (_) {
        throw AiException('AI 返回的内容无法解析：${extractErrorMessage(text)}');
      }
      final out = j is Map ? _extractWhole(c.format, j) : '';
      if (out.isEmpty) throw AiException(_emptyMsg);
      emitted = true;
      yield out;
      return;
    }

    final lines = resp
        .timeout(idleTimeout)
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter());
    final raw = StringBuffer();
    await for (final line in lines) {
      if (!line.startsWith('data:')) {
        final t = line.trim();
        if (t.isNotEmpty && !t.startsWith(':') && !t.startsWith('event:')) {
          raw.writeln(line);
        }
        continue;
      }
      final data = line.substring(5).trim();
      if (data.isEmpty) continue;
      if (data == '[DONE]') break;
      dynamic j;
      try {
        j = jsonDecode(data);
      } catch (_) {
        continue;
      }
      if (j is! Map) continue;
      final piece = _extractDelta(c.format, j);
      if (piece.isNotEmpty) {
        emitted = true;
        yield piece;
      }
      if (c.format == 'anthropic' && j['type'] == 'message_stop') break;
    }
    if (!emitted) {
      final r = raw.toString().trim();
      if (r.isNotEmpty) {
        try {
          final j = jsonDecode(r);
          if (j is Map) {
            final out = _extractWhole(c.format, j);
            if (out.isNotEmpty) {
              emitted = true;
              yield out;
              return;
            }
          }
        } on AiException {
          rethrow;
        } catch (_) {}
        throw AiException('AI 返回的内容格式不认识：${extractErrorMessage(r)}');
      }
      throw AiException(_emptyMsg);
    }
  } catch (e) {
    throw translateError(e, emitted);
  } finally {
    client.close(force: true);
  }
}

/// 一次性取完整回复（用于「测试连接」）。
Future<String> chatOnce(AiConfig c, String prompt, {int? maxTokens}) async {
  final buf = StringBuffer();
  await for (final s in streamChat(c, prompt, maxTokens: maxTokens)) {
    buf.write(s);
  }
  return buf.toString();
}
