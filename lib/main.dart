import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:speech_to_text/speech_to_text.dart';
import 'package:shared_preferences/shared_preferences.dart';

late SharedPreferences prefs;
final dark = ValueNotifier(true);

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  prefs = await SharedPreferences.getInstance();
  dark.value = prefs.getBool('dark') ?? true;
  runApp(ValueListenableBuilder(
    valueListenable: dark,
    builder: (_, d, __) => MaterialApp(
      debugShowCheckedModeBanner: false,
      locale: const Locale('ar'),
      supportedLocales: const [Locale('ar')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: ThemeData(colorSchemeSeed: Colors.red, brightness: d ? Brightness.dark : Brightness.light),
      builder: (_, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const Home(),
    ),
  ));
}

Uint8List clickWav() {
  const n = 240;
  final b = ByteData(44 + n);
  void s(int o, String v) { for (var i = 0; i < v.length; i++) { b.setUint8(o + i, v.codeUnitAt(i)); } }
  s(0, 'RIFF'); b.setUint32(4, 36 + n, Endian.little); s(8, 'WAVEfmt ');
  b.setUint32(16, 16, Endian.little); b.setUint16(20, 1, Endian.little); b.setUint16(22, 1, Endian.little);
  b.setUint32(24, 8000, Endian.little); b.setUint32(28, 8000, Endian.little);
  b.setUint16(32, 1, Endian.little); b.setUint16(34, 8, Endian.little);
  s(36, 'data'); b.setUint32(40, n, Endian.little);
  for (var i = 0; i < n; i++) { b.setUint8(44 + i, (128 + 60 * sin(i * 1.2) * (1 - i / n)).round()); }
  return b.buffer.asUint8List();
}

/// بحث SSDP عن تلفزيونات Roku (ومنها TCL Roku TV)
Future<List<String>> discover() async {
  final found = <String>{};
  final sock = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
  sock.listen((e) {
    if (e != RawSocketEvent.read) return;
    final d = sock.receive();
    if (d != null && utf8.decode(d.data, allowMalformed: true).contains('roku')) found.add(d.address.address);
  });
  const q = 'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\nMAN: "ssdp:discover"\r\nST: roku:ecp\r\nMX: 2\r\n\r\n';
  sock.send(utf8.encode(q), InternetAddress('239.255.255.250'), 1900);
  await Future.delayed(const Duration(seconds: 4));
  sock.close();
  return found.toList();
}

Future<int> request(String ip, String method, String path) async {
  final c = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final r = await c.openUrl(method, Uri.parse('http://$ip:8060/$path'));
    r.contentLength = 0;
    final res = await r.close().timeout(const Duration(seconds: 3));
    await res.drain();
    return res.statusCode;
  } finally {
    c.close();
  }
}

class Home extends StatefulWidget {
  const Home({super.key});
  @override
  State<Home> createState() => _HomeState();
}

class _HomeState extends State<Home> {
  final player = AudioPlayer();
  final wav = clickWav();
  String? ip = prefs.getString('ip');
  String status = 'غير متصل';
  bool sound = prefs.getBool('sound') ?? true, vibrate = prefs.getBool('vib') ?? true;
  bool searching = false, arabic = true;
  int tab = 0;
  Offset drag = Offset.zero;
  final speech = SpeechToText();
  bool listening = false;

  /// كتابة صوتية بالعربية: تُرسل الكلام كنص إلى خانة البحث في التلفاز
  Future<void> voice() async {
    if (listening) {
      await speech.stop();
      if (mounted) setState(() => listening = false);
      return;
    }
    if (ip == null) return say('اتصل بالتلفاز أولاً');
    final ready = await speech.initialize(
      onStatus: (s) { if (mounted && s != 'listening') setState(() => listening = false); },
      onError: (_) { if (mounted) setState(() => listening = false); say('لم أسمع، حاول مرة أخرى'); });
    if (!mounted) return;
    if (!ready) return say('الميكروفون أو التعرف على الصوت غير متاح');
    setState(() => listening = true);
    await speech.listen(localeId: 'ar_SA', onResult: (r) {
      if (!r.finalResult) return;
      final key = command(r.recognizedWords);
      key == null ? typeText(r.recognizedWords) : send(key);
    });
  }

  /// يحول الجملة المنطوقة إلى زر، وإلا تُكتب كنص
  String? command(String words) {
    final t = words.trim().replaceAll(RegExp('[أإآ]'), 'ا').replaceAll('ة', 'ه');
    const commands = {
      'ارفع الصوت': 'VolumeUp', 'علي الصوت': 'VolumeUp',
      'اخفض الصوت': 'VolumeDown', 'وطي الصوت': 'VolumeDown', 'قصر الصوت': 'VolumeDown',
      'كتم': 'VolumeMute', 'اكتم الصوت': 'VolumeMute',
      'القناه التاليه': 'ChannelUp', 'القناه السابقه': 'ChannelDown',
      'شغل التلفاز': 'PowerOn', 'طفي التلفاز': 'PowerOff', 'اطفئ التلفاز': 'PowerOff',
      'الرئيسيه': 'Home', 'رجوع': 'Back', 'موافق': 'Select',
      'فوق': 'Up', 'تحت': 'Down', 'يمين': 'Right', 'يسار': 'Left',
    };
    return commands[t];
  }

  /// تغيير المصدر عبر launch/tvinput (أوثق من keypress في أغلب أجهزة Roku)
  void inputMenu() {
    const inputs = {'HDMI 1': 'tvinput.hdmi1', 'HDMI 2': 'tvinput.hdmi2', 'HDMI 3': 'tvinput.hdmi3',
      'HDMI 4': 'tvinput.hdmi4', 'AV': 'tvinput.cvbs', 'هوائي / دش (للقنوات)': 'tvinput.dtv'};
    showModalBottomSheet(context: context, builder: (c) => SafeArea(child: Column(mainAxisSize: MainAxisSize.min, children: [
      for (final e in inputs.entries) ListTile(title: Text(e.key), onTap: () { Navigator.pop(c); launchInput(e.value); }),
    ])));
  }

  Future<void> launchInput(String id) async {
    if (vibrate) HapticFeedback.mediumImpact();
    if (ip == null) return say('اتصل بالتلفاز أولاً');
    if (ip == 'demo') return say('تجربة: $id');
    try {
      final code = await request(ip!, 'POST', 'launch/$id');
      if (code >= 300) say('التلفاز رفض تغيير المصدر ($code)');
    } catch (_) {
      say('لم يصل الأمر، تأكد من الشبكة');
    }
  }

  Future<void> typeText(String text) async {
    say('النص: $text');
    final target = ip;
    if (target == null || target == 'demo') return;
    try {
      for (final r in text.runes) {
        await request(target, 'POST', 'keypress/Lit_${Uri.encodeComponent(String.fromCharCode(r))}');
      }
    } catch (_) {
      say('انقطع الإرسال، تأكد من الشبكة');
    }
  }

  /// لوحة لمس: السحب يحرك المؤشر، النقر OK، الضغط المطول رجوع
  Widget touchpad() => Padding(padding: const EdgeInsets.all(16), child: Column(children: [
    Expanded(child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => send('Select'),
      onLongPress: () => send('Back'),
      onPanStart: (_) => drag = Offset.zero,
      onPanUpdate: (d) {
        drag += d.delta;
        if (drag.distance < 20) return;
        send(drag.dx.abs() > drag.dy.abs() ? (drag.dx > 0 ? 'Right' : 'Left') : (drag.dy > 0 ? 'Down' : 'Up'));
        drag = Offset.zero;
      },
      child: Container(width: double.infinity, alignment: Alignment.center,
        decoration: BoxDecoration(color: Theme.of(context).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(32)),
        child: const Text('اسحب للتنقل\nانقر للاختيار\nاضغط مطولاً للرجوع', textAlign: TextAlign.center)))),
    Directionality(textDirection: TextDirection.ltr, child: row([btn(Icons.arrow_back, 'Back'), btn(Icons.home, 'Home'), btn(Icons.volume_down, 'VolumeDown'), btn(Icons.volume_up, 'VolumeUp')])),
  ]));

  @override
  void initState() {
    super.initState();
    if (ip != null) connect(ip!);
  }

  @override
  void dispose() { speech.cancel(); player.dispose(); super.dispose(); }

  void say(String m) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)..hideCurrentSnackBar()..showSnackBar(SnackBar(content: Text(m)));
  }

  Future<void> connect(String target) async {
    setState(() { ip = target; status = 'جارٍ الاتصال…'; });
    var ok = target == 'demo';
    if (!ok) {
      try { ok = await request(target, 'GET', 'query/device-info') == 200; } catch (_) {}
    }
    if (ok) await prefs.setString('ip', target);
    if (mounted) setState(() => status = !ok ? 'تعذر الاتصال' : target == 'demo' ? 'وضع التجربة' : 'متصل: $target');
  }

  Future<void> send(String key) async {
    if (vibrate) HapticFeedback.mediumImpact();
    if (sound) player.play(BytesSource(wav, mimeType: 'audio/wav'));
    if (ip == null) return say('اتصل بالتلفاز أولاً');
    if (ip == 'demo') return say('تجربة: $key');
    try {
      final code = await request(ip!, 'POST', 'keypress/$key');
      if (code == 403) {
        say('فعّل «التحكم من تطبيقات الجوال» في إعدادات التلفاز');
      } else if (code >= 300) {
        say('التلفاز رفض الأمر ($code)');
      }
    } catch (_) {
      say('لم يصل الأمر، تأكد من الشبكة');
    }
  }

  Future<void> search() async {
    setState(() => searching = true);
    var list = <String>[];
    try { list = await discover(); } catch (_) {}
    if (!mounted) return;
    setState(() => searching = false);
    if (list.isEmpty) return say('لم يُعثر على تلفاز، أدخل عنوان IP يدوياً');
    if (list.length == 1) return connect(list.first);
    final pick = await showDialog<String>(context: context, builder: (c) => SimpleDialog(
      title: const Text('اختر التلفاز'),
      children: [for (final a in list) SimpleDialogOption(onPressed: () => Navigator.pop(c, a), child: Text(a))]));
    if (pick != null) connect(pick);
  }

  Widget btn(IconData i, String key, {Color? color}) => Padding(
    padding: const EdgeInsets.all(6),
    child: IconButton.filledTonal(iconSize: 30, color: color, onPressed: () => send(key), icon: Icon(i)));

  Widget row(List<Widget> c) => Row(mainAxisAlignment: MainAxisAlignment.spaceEvenly, children: c);

  Widget remote() => Directionality(textDirection: TextDirection.ltr, child: ListView(padding: const EdgeInsets.all(16), children: [
    row([btn(Icons.power_settings_new, 'Power', color: Colors.red), Padding(padding: const EdgeInsets.all(6), child: IconButton.filledTonal(iconSize: 30, onPressed: inputMenu, icon: const Icon(Icons.input))), btn(Icons.settings, 'Info')]),
    row([btn(Icons.arrow_back, 'Back'), btn(Icons.home, 'Home'), btn(Icons.volume_off, 'VolumeMute')]),
    const SizedBox(height: 12),
    Center(child: Container(width: 250, height: 250,
      decoration: BoxDecoration(shape: BoxShape.circle, color: Theme.of(context).colorScheme.surfaceContainerHighest),
      child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
    btn(Icons.keyboard_arrow_up, 'Up'),
    Row(mainAxisAlignment: MainAxisAlignment.center, children: [
      btn(Icons.keyboard_arrow_left, 'Left'),
      FilledButton(style: FilledButton.styleFrom(shape: const CircleBorder(), padding: const EdgeInsets.all(28)),
        onPressed: () => send('Select'), child: const Text('OK')),
      btn(Icons.keyboard_arrow_right, 'Right'),
    ]),
    btn(Icons.keyboard_arrow_down, 'Down'),
      ]))),
    const SizedBox(height: 12),
    row([
      Column(children: [btn(Icons.add, 'VolumeUp'), const Text('VOL'), btn(Icons.remove, 'VolumeDown')]),
      Column(children: [btn(Icons.expand_less, 'ChannelUp'), const Text('CH'), btn(Icons.expand_more, 'ChannelDown')]),
    ]),
  ]));

  Widget keyboard() {
    final rows = arabic
      ? ['١٢٣٤٥٦٧٨٩٠', 'ضصثقفغعهخحجد', 'شسيبلاتنمكط', 'ئءؤرىةوزظذ', 'أإآ']
      : ['1234567890', 'qwertyuiop', 'asdfghjkl', 'zxcvbnm', '.@-_'];
    return ListView(padding: const EdgeInsets.all(4), children: [
      Center(child: OutlinedButton(onPressed: () => setState(() => arabic = !arabic), child: Text(arabic ? 'English' : 'عربي'))),
      for (final r in rows) Directionality(
        textDirection: arabic ? TextDirection.rtl : TextDirection.ltr,
        child: Row(children: [for (final ch in r.split('')) Expanded(child: InkWell(
          onTap: () => send('Lit_${Uri.encodeComponent(ch)}'),
          child: Container(height: 52, alignment: Alignment.center, child: Text(ch, style: const TextStyle(fontSize: 20)))))])),
      row([
        FilledButton.tonal(onPressed: () => send('Lit_%20'), child: const Text('مسافة')),
        FilledButton.tonal(onPressed: () => send('Backspace'), child: const Text('حذف')),
        FilledButton(onPressed: () => send('Enter'), child: const Text('إدخال')),
      ]),
    ]);
  }

  Widget settings() => ListView(padding: const EdgeInsets.all(16), children: [
    FilledButton.icon(onPressed: searching ? null : search, icon: const Icon(Icons.search), label: const Text('البحث عن التلفاز')),
    TextField(textDirection: TextDirection.ltr, decoration: const InputDecoration(labelText: 'أو أدخل IP ثم اضغط تم'),
      onSubmitted: (v) { if (v.trim().isNotEmpty) connect(v.trim()); }),
    TextButton(onPressed: () => connect('demo'), child: const Text('وضع التجربة (بدون تلفاز)')),
    SwitchListTile(title: const Text('الوضع الداكن'), value: dark.value, onChanged: (v) { setState(() => dark.value = v); prefs.setBool('dark', v); }),
    SwitchListTile(title: const Text('الصوت'), value: sound, onChanged: (v) { setState(() => sound = v); prefs.setBool('sound', v); }),
    SwitchListTile(title: const Text('الاهتزاز'), value: vibrate, onChanged: (v) { setState(() => vibrate = v); prefs.setBool('vib', v); }),
  ]);

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('ريموت TCL'), centerTitle: true,
      actions: [IconButton(tooltip: 'تحدث', onPressed: voice, icon: Icon(listening ? Icons.stop_circle : Icons.mic))],
      bottom: PreferredSize(preferredSize: const Size.fromHeight(24), child: Text(status))),
    body: SafeArea(child: Column(children: [
      if (searching) const LinearProgressIndicator(),
      Expanded(child: [remote, touchpad, keyboard, settings][tab]()),
    ])),
    bottomNavigationBar: NavigationBar(selectedIndex: tab, onDestinationSelected: (i) => setState(() => tab = i), destinations: const [
      NavigationDestination(icon: Icon(Icons.settings_remote), label: 'الريموت'),
      NavigationDestination(icon: Icon(Icons.mouse), label: 'الماوس'),
      NavigationDestination(icon: Icon(Icons.keyboard), label: 'لوحة المفاتيح'),
      NavigationDestination(icon: Icon(Icons.tune), label: 'الإعدادات'),
    ]),
  );
}
