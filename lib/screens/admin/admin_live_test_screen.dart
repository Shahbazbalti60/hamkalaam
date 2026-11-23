import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../../data/psl_words_ur.dart';
import '../../services/auth_service.dart';
import '../../services/live_test_service.dart';
import 'live_test_record_screen.dart';

/// Live Accuracy Test (admin): all model words, how many test clips each has,
/// and the measured live accuracy (overall, per word, most common mistakes).
/// TEST ONLY - these clips are never used for training.
class AdminLiveTestScreen extends StatefulWidget {
  const AdminLiveTestScreen({super.key});

  @override
  State<AdminLiveTestScreen> createState() => _AdminLiveTestScreenState();
}

class _AdminLiveTestScreenState extends State<AdminLiveTestScreen> {
  static const Color _navy = Color(0xFF1F3864);
  final LiveTestService _service = LiveTestService();

  bool _loading = true;
  String? _error;
  Map<String, dynamic>? _data;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final token = Provider.of<AuthService>(context, listen: false).accessToken;
    if (token == null) {
      setState(() {
        _loading = false;
        _error = 'Please log in again.';
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    final res = await _service.getSummary(token);
    if (!mounted) return;
    setState(() {
      _loading = false;
      if (res['success'] == true) {
        _data = res['data'] as Map<String, dynamic>;
      } else {
        _error = (res['message'] as String?) ?? 'Could not load the results.';
      }
    });
  }

  List<Map<String, dynamic>> get _perWord =>
      ((_data?['per_word'] as List?) ?? []).whereType<Map>().map((e) => Map<String, dynamic>.from(e)).toList();

  String _pct(dynamic v) => v == null ? '-' : '${((v as num) * 100).toStringAsFixed(1)}%';

  Future<void> _open(int index) async {
    final words = _perWord.map((p) => p['word'] as String).toList();
    final counts = {for (final p in _perWord) p['word'] as String: (p['clips'] as num?)?.toInt() ?? 0};
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => LiveTestRecordScreen(words: words, startIndex: index, clipsPerWord: counts),
      ),
    );
    if (mounted) _load(); // show the new results
  }

  int get _firstUnfinished {
    final i = _perWord.indexWhere((p) => ((p['clips'] as num?)?.toInt() ?? 0) < 3);
    return i < 0 ? 0 : i;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF4F6FA),
      appBar: AppBar(
        backgroundColor: _navy,
        foregroundColor: Colors.white,
        title: const Text('Live Accuracy Test'),
        actions: [IconButton(onPressed: _loading ? null : _load, icon: const Icon(Icons.refresh))],
      ),
      floatingActionButton: _data == null
          ? null
          : FloatingActionButton.extended(
              backgroundColor: _navy,
              foregroundColor: Colors.white,
              onPressed: () => _open(_firstUnfinished),
              icon: const Icon(Icons.fiber_manual_record),
              label: const Text('Record next'),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : _error != null
              ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text(_error!, textAlign: TextAlign.center)))
              : RefreshIndicator(
                  onRefresh: _load,
                  child: ListView(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 90),
                    children: [
                      _summaryCard(),
                      const SizedBox(height: 12),
                      _mistakesCard(),
                      const SizedBox(height: 12),
                      const Text('Words (tap to record)',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: _navy)),
                      const SizedBox(height: 6),
                      ..._perWord.asMap().entries.map((e) => _wordTile(e.key, e.value)),
                    ],
                  ),
                ),
    );
  }

  Widget _card({required Widget child}) => Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(12),
          boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))],
        ),
        child: child,
      );

  Widget _stat(String label, String value) => Expanded(
        child: Column(
          children: [
            Text(value, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: _navy)),
            const SizedBox(height: 2),
            Text(label, textAlign: TextAlign.center, style: TextStyle(fontSize: 12, color: Colors.grey.shade700)),
          ],
        ),
      );

  Widget _summaryCard() {
    final d = _data!;
    final cams = (d['by_camera'] as Map?) ?? {};
    final front = (cams['front'] as Map?) ?? {};
    final back = (cams['back'] as Map?) ?? {};
    final thr = ((d['threshold'] as num?)?.toDouble() ?? 0) * 100;
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('${d['clips']} clips · ${d['words_tested']}/${d['words_total']} words tested',
              style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Row(children: [
            _stat('Correct\n(1st guess)', _pct(d['accuracy'])),
            _stat('Right word\nin top 3', _pct(d['top3_accuracy'])),
            _stat('Confident\nand correct', _pct(d['confident_accuracy'])),
          ]),
          const SizedBox(height: 12),
          Text(
            'Confident (≥ ${thr.round()}%): ${_pct(d['confident_share'])} of signs.  '
            'Front: ${front['clips'] ?? 0} clips, ${_pct(front['accuracy'])}.  '
            'Back: ${back['clips'] ?? 0} clips, ${_pct(back['accuracy'])}.',
            style: TextStyle(fontSize: 12, color: Colors.grey.shade800),
          ),
          const SizedBox(height: 4),
          Text('Model: ${d['model_version']}   ·   TEST ONLY, never used for training',
              style: TextStyle(fontSize: 11, color: Colors.grey.shade600)),
        ],
      ),
    );
  }

  Widget _mistakesCard() {
    final list = ((_data?['mistakes'] as List?) ?? []).whereType<Map>().toList();
    return _card(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Most common mistakes', style: TextStyle(fontWeight: FontWeight.bold, color: _navy)),
          const SizedBox(height: 6),
          if (list.isEmpty) Text('None yet.', style: TextStyle(color: Colors.grey.shade600)),
          ...list.map((m) => Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Text('${m['true_word']}  →  ${m['guess']}   × ${m['count']}'),
              )),
        ],
      ),
    );
  }

  Widget _wordTile(int index, Map<String, dynamic> p) {
    final w = p['word'] as String;
    final n = (p['clips'] as num?)?.toInt() ?? 0;
    final c = (p['correct'] as num?)?.toInt() ?? 0;
    final wrong = ((p['wrong_guesses'] as List?) ?? []).whereType<Map>().map((g) => g['word']).join(', ');
    Color color = Colors.grey.shade400;
    if (n > 0) {
      final a = c / n;
      color = a >= 0.8 ? Colors.green : (a >= 0.5 ? Colors.orange : Colors.red);
    }
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 3),
      child: ListTile(
        dense: true,
        leading: CircleAvatar(
          radius: 16,
          backgroundColor: color,
          child: Text('$n', style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
        ),
        title: Text('$w   ${pslUrdu[w] ?? ''}'),
        subtitle: Text(n == 0
            ? 'not recorded yet'
            : '$c/$n correct (${_pct(p['accuracy'])})${wrong.isEmpty ? '' : ' · said: $wrong'}'),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => _open(index),
      ),
    );
  }
}
