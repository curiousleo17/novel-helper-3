import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';

final GlobalKey<ScaffoldMessengerState> messengerKey = GlobalKey<ScaffoldMessengerState>();

/// 全局提示条（兜底：任何没被页面接住的错误都会在这里显示）。
void toast(String msg, {bool error = false}) {
  final m = messengerKey.currentState;
  if (m == null) return;
  m.hideCurrentSnackBar();
  m.showSnackBar(SnackBar(
    content: Text(msg, style: const TextStyle(fontSize: 16)),
    backgroundColor: error ? Colors.red.shade800 : null,
    duration: Duration(seconds: error ? 8 : 3),
    showCloseIcon: error,
  ));
}

final ButtonStyle bigStyle = FilledButton.styleFrom(
  minimumSize: const Size.fromHeight(48),
  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
  textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
);

final ButtonStyle bigOutlineStyle = OutlinedButton.styleFrom(
  minimumSize: const Size.fromHeight(46),
  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
  textStyle: const TextStyle(fontSize: 16),
);

class BigButton extends StatelessWidget {
  final String label;
  final VoidCallback? onPressed;
  final bool outlined;
  final IconData? icon;
  const BigButton(this.label, this.onPressed, {super.key, this.outlined = false, this.icon});

  @override
  Widget build(BuildContext context) {
    final child = Text(label);
    if (outlined) {
      return icon == null
          ? OutlinedButton(style: bigOutlineStyle, onPressed: onPressed, child: child)
          : OutlinedButton.icon(style: bigOutlineStyle, onPressed: onPressed, icon: Icon(icon), label: child);
    }
    return icon == null
        ? FilledButton(style: bigStyle, onPressed: onPressed, child: child)
        : FilledButton.icon(style: bigStyle, onPressed: onPressed, icon: Icon(icon), label: child);
  }
}

/// 醒目的红色错误条，显示明确的中文原因。
class ErrorBanner extends StatelessWidget {
  final String message;
  final VoidCallback onClose;
  const ErrorBanner(this.message, this.onClose, {super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
      decoration: BoxDecoration(
        color: Colors.red.shade50,
        border: Border.all(color: Colors.red.shade700, width: 1.5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.error_outline, color: Colors.red.shade800),
          const SizedBox(width: 8),
          Expanded(
            child: SelectableText(
              message,
              style: TextStyle(color: Colors.red.shade900, fontSize: 16, height: 1.4),
            ),
          ),
          IconButton(
            tooltip: '关闭',
            icon: const Icon(Icons.close),
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}

class OkBanner extends StatelessWidget {
  final String message;
  const OkBanner(this.message, {super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: Colors.green.shade50,
        border: Border.all(color: Colors.green.shade700, width: 1.5),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(children: [
        Icon(Icons.check_circle_outline, color: Colors.green.shade800),
        const SizedBox(width: 8),
        Expanded(
          child: SelectableText(message, style: TextStyle(color: Colors.green.shade900, fontSize: 16, height: 1.4)),
        ),
      ]),
    );
  }
}

Future<bool> confirmDialog(BuildContext context, String message, {String ok = '确定'}) async {
  final r = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      content: Text(message, style: const TextStyle(fontSize: 17)),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: const Text('取消')),
        TextButton(onPressed: () => Navigator.pop(c, true), child: Text(ok)),
      ],
    ),
  );
  return r == true;
}

Future<String?> inputDialog(BuildContext context, String title,
    {String initial = '', String hint = '', int maxLines = 1}) async {
  final c = TextEditingController(text: initial);
  final r = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        maxLines: maxLines,
        minLines: maxLines > 1 ? 3 : 1,
        style: const TextStyle(fontSize: 18),
        decoration: InputDecoration(hintText: hint, border: const OutlineInputBorder()),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('取消')),
        TextButton(onPressed: () => Navigator.pop(ctx, c.text), child: const Text('确定')),
      ],
    ),
  );
  return r;
}

String _safeName(String s) {
  final t = s.replaceAll(RegExp(r'[\\/:*?"<>|\r\n]'), '_').trim();
  return t.isEmpty ? '导出' : t;
}

/// 把文字存成 .txt 并调起系统分享面板（可选「保存到文件」、微信、邮件等）。
Future<void> shareTextFile(String title, String text) async {
  try {
    final dir = await getTemporaryDirectory();
    final f = File('${dir.path}/${_safeName(title)}.txt');
    await f.writeAsString(text, flush: true);
    await Share.shareXFiles([XFile(f.path, mimeType: 'text/plain')], subject: title);
  } catch (e) {
    toast('导出失败：$e', error: true);
  }
}

Future<void> copyText(String text) async {
  await Clipboard.setData(ClipboardData(text: text));
  toast('已复制');
}
