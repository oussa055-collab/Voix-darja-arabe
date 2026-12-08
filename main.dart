import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() => runApp(const DarijaApp());

const kModel = 'gemini-2.5-flash';

class Lang {
  final String label;
  final String promptName;
  final bool rtl;
  const Lang(this.label, this.promptName, this.rtl);
}

const langs = [
  Lang('فصحى', 'Modern Standard Arabic (Fusha)', true),
  Lang('Français', 'French', false),
  Lang('English', 'English', false),
];

class Entry {
  final String original;
  final String translation;
  final int langIndex;
  final int ts;
  Entry(this.original, this.translation, this.langIndex, this.ts);

  Map<String, dynamic> toJson() => {
        'o': original,
        't': translation,
        'l': langIndex,
        'ts': ts,
      };

  factory Entry.fromJson(Map<String, dynamic> j) =>
      Entry(j['o'], j['t'], j['l'], j['ts']);
}

class DarijaApp extends StatelessWidget {
  const DarijaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Darija Translator',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorSchemeSeed: const Color(0xFF0E7C66),
        brightness: Brightness.dark,
      ),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _recorder = AudioRecorder();
  SharedPreferences? _prefs;
  String _apiKey = '';
  int _langIndex = 0;
  bool _recording = false;
  bool _busy = false;
  String _original = '';
  String _translation = '';
  List<Entry> _history = [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _recorder.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final p = await SharedPreferences.getInstance();
    final raw = p.getString('history');
    setState(() {
      _prefs = p;
      _apiKey = p.getString('apiKey') ?? '';
      _langIndex = p.getInt('lang') ?? 0;
      if (raw != null) {
        _history = (jsonDecode(raw) as List)
            .map((e) => Entry.fromJson(e as Map<String, dynamic>))
            .toList();
      }
    });
    if (_apiKey.isEmpty && mounted) _askKey();
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _askKey() async {
    final c = TextEditingController(text: _apiKey);
    await showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Gemini API Key'),
        content: TextField(
          controller: c,
          decoration: const InputDecoration(hintText: 'AIza...'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Annuler'),
          ),
          FilledButton(
            onPressed: () {
              _apiKey = c.text.trim();
              _prefs?.setString('apiKey', _apiKey);
              Navigator.pop(ctx);
            },
            child: const Text('Enregistrer'),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleRecord() async {
    if (_busy) return;
    if (_apiKey.isEmpty) {
      await _askKey();
      if (_apiKey.isEmpty) return;
    }
    if (_recording) {
      final path = await _recorder.stop();
      setState(() => _recording = false);
      if (path != null) await _translate(path);
      return;
    }
    if (!await _recorder.hasPermission()) {
      _snack('Permission micro refusée');
      return;
    }
    final dir = await getTemporaryDirectory();
    final path = '${dir.path}/rec_${DateTime.now().millisecondsSinceEpoch}.wav';
    await _recorder.start(
      const RecordConfig(
        encoder: AudioEncoder.wav,
        sampleRate: 16000,
        numChannels: 1,
      ),
      path: path,
    );
    setState(() {
      _recording = true;
      _original = '';
      _translation = '';
    });
  }

  Future<void> _translate(String path) async {
    setState(() => _busy = true);
    try {
      final bytes = await File(path).readAsBytes();
      final lang = langs[_langIndex];
      final prompt =
          'Listen to this audio. The speaker may use Tunisian Arabic (Darija), '
          'Modern Standard Arabic, French, English, or a mix of them. '
          '1) "original": transcribe exactly what was said (Arabic dialect in Arabic script). '
          '2) "translation": translate the meaning into ${lang.promptName}. '
          'Natural, fluent, faithful. Output only the translation, no comments. '
          'If there is no speech, return empty strings.';

      final res = await http
          .post(
            Uri.parse(
              'https://generativelanguage.googleapis.com/v1beta/models/$kModel:generateContent?key=$_apiKey',
            ),
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode({
              'contents': [
                {
                  'parts': [
                    {'text': prompt},
                    {
                      'inline_data': {
                        'mime_type': 'audio/wav',
                        'data': base64Encode(bytes),
                      },
                    },
                  ],
                },
              ],
              'generationConfig': {
                'responseMimeType': 'application/json',
                'responseSchema': {
                  'type': 'OBJECT',
                  'properties': {
                    'original': {'type': 'STRING'},
                    'translation': {'type': 'STRING'},
                  },
                  'required': ['original', 'translation'],
                },
              },
            }),
          )
          .timeout(const Duration(seconds: 90));

      if (res.statusCode != 200) {
        throw 'Erreur ${res.statusCode}: ${res.body}';
      }
      final data = jsonDecode(utf8.decode(res.bodyBytes));
      final text = data['candidates'][0]['content']['parts'][0]['text'];
      final j = jsonDecode(text) as Map<String, dynamic>;
      final o = (j['original'] ?? '').toString().trim();
      final t = (j['translation'] ?? '').toString().trim();
      if (t.isEmpty) {
        _snack('Aucune parole détectée');
      } else {
        final e = Entry(o, t, _langIndex, DateTime.now().millisecondsSinceEpoch);
        _history.insert(0, e);
        if (_history.length > 50) _history = _history.sublist(0, 50);
        await _prefs?.setString(
          'history',
          jsonEncode(_history.map((e) => e.toJson()).toList()),
        );
      }
      setState(() {
        _original = o;
        _translation = t;
      });
    } catch (e) {
      _snack('$e');
    } finally {
      try {
        await File(path).delete();
      } catch (_) {}
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copy(String text) async {
    if (text.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: text));
    _snack('Copié ✓');
  }

  bool _isArabic(String s) => RegExp(r'[\u0600-\u06FF]').hasMatch(s);

  Widget _card(String title, String text, {bool big = false}) {
    if (text.isEmpty) return const SizedBox.shrink();
    final rtl = _isArabic(text);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(title,
                      style: Theme.of(context).textTheme.labelLarge),
                ),
                IconButton(
                  tooltip: 'Copier',
                  icon: const Icon(Icons.copy_rounded),
                  onPressed: () => _copy(text),
                ),
              ],
            ),
            Directionality(
              textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
              child: SizedBox(
                width: double.infinity,
                child: SelectableText(
                  text,
                  style: TextStyle(fontSize: big ? 22 : 17, height: 1.4),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _openHistory() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.8,
        builder: (_, sc) => _history.isEmpty
            ? const Center(child: Text('Historique vide'))
            : ListView.builder(
                controller: sc,
                itemCount: _history.length,
                itemBuilder: (_, i) {
                  final e = _history[i];
                  return ListTile(
                    title: Text(e.translation,
                        maxLines: 2, overflow: TextOverflow.ellipsis),
                    subtitle: Text(
                      '${langs[e.langIndex].label} • ${e.original}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.copy_rounded),
                      onPressed: () => _copy(e.translation),
                    ),
                    onTap: () {
                      setState(() {
                        _original = e.original;
                        _translation = e.translation;
                        _langIndex = e.langIndex;
                      });
                      Navigator.pop(ctx);
                    },
                  );
                },
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Darija → Translate'),
        actions: [
          IconButton(
            icon: const Icon(Icons.history),
            onPressed: _openHistory,
          ),
          IconButton(
            icon: const Icon(Icons.key),
            onPressed: _askKey,
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.all(12),
              child: SegmentedButton<int>(
                segments: [
                  for (var i = 0; i < langs.length; i++)
                    ButtonSegment(value: i, label: Text(langs[i].label)),
                ],
                selected: {_langIndex},
                onSelectionChanged: _recording || _busy
                    ? null
                    : (s) {
                        setState(() => _langIndex = s.first);
                        _prefs?.setInt('lang', _langIndex);
                      },
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                children: [
                  _card('Traduction • ${langs[_langIndex].label}', _translation,
                      big: true),
                  _card('Texte original', _original),
                  if (_translation.isEmpty && !_busy && !_recording)
                    const Padding(
                      padding: EdgeInsets.only(top: 60),
                      child: Center(
                        child: Text(
                          'Choisis la langue, appuie sur le micro et parle.',
                          textAlign: TextAlign.center,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(bottom: 24, top: 8),
              child: _busy
                  ? const SizedBox(
                      height: 88,
                      child: Center(child: CircularProgressIndicator()),
                    )
                  : GestureDetector(
                      onTap: _toggleRecord,
                      child: AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: _recording ? 96 : 88,
                        height: _recording ? 96 : 88,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _recording ? Colors.redAccent : cs.primary,
                        ),
                        child: Icon(
                          _recording ? Icons.stop_rounded : Icons.mic_rounded,
                          size: 44,
                          color: Colors.white,
                        ),
                      ),
                    ),
            ),
          ],
        ),
      ),
    );
  }
}
