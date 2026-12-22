/// One timed line of a sidecar subtitle file.
typedef SubtitleCue = ({Duration start, Duration end, String text});

final _timing = RegExp(r'((?:\d+:)?\d{1,2}:\d{2}[,.]\d{1,3})\s*-->\s*((?:\d+:)?\d{1,2}:\d{2}[,.]\d{1,3})');
final _markup = RegExp(r'<[^>]*>|\{[^}]*\}');

Duration? _timestamp(String value) {
  final parts = value.trim().split(':');
  if (parts.length < 2) return null;
  final seconds = double.tryParse(parts.last.replaceAll(',', '.'));
  final minutes = int.tryParse(parts[parts.length - 2]);
  final hours = parts.length > 2 ? int.tryParse(parts[parts.length - 3]) : 0;
  if (seconds == null || minutes == null || hours == null) return null;
  return Duration(hours: hours, minutes: minutes, milliseconds: (seconds * 1000).round());
}

/// Plain-text cues from SRT, WebVTT or ASS/SSA [content], ordered by start.
///
/// For players with no subtitle renderer of their own: styling and positioning
/// are dropped.
List<SubtitleCue> parseSubtitleCues(String content) {
  final lines = content.replaceFirst('\uFEFF', '').split(RegExp(r'\r\n?|\n'));
  final cues = <SubtitleCue>[];
  void add(Duration? start, Duration? end, String raw) {
    final text = raw.replaceAll(_markup, '').trim();
    if (start != null && end != null && end > start && text.isNotEmpty) {
      cues.add((start: start, end: end, text: text));
    }
  }

  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    if (line.startsWith('Dialogue:')) {
      // Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
      final fields = line.substring('Dialogue:'.length).split(',');
      if (fields.length < 10) continue;
      final text = fields.sublist(9).join(',').replaceAll(r'\N', '\n').replaceAll(r'\n', '\n').replaceAll(r'\h', ' ');
      add(_timestamp(fields[1]), _timestamp(fields[2]), text);
      continue;
    }
    final match = _timing.firstMatch(line);
    if (match == null) continue;
    final text = <String>[];
    while (i + 1 < lines.length && lines[i + 1].trim().isNotEmpty) {
      text.add(lines[++i]);
    }
    add(_timestamp(match.group(1)!), _timestamp(match.group(2)!), text.join('\n'));
  }
  return cues..sort((a, b) => a.start.compareTo(b.start));
}

/// Every cue showing at [position], one per line.
String subtitleTextAt(List<SubtitleCue> cues, Duration position) => [
  for (final cue in cues)
    if (cue.start <= position && position < cue.end) cue.text,
].join('\n');
