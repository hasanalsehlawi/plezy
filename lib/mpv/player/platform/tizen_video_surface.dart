import 'package:flutter/material.dart';
import 'package:video_player_videohole/video_player.dart' as tizen;

import '../../../services/settings_service.dart';
import 'player_tizen.dart';

/// The hole the TV's video plane shows through, with the subtitle text the
/// platform player leaves to the app.
class TizenVideoSurface extends StatelessWidget {
  const TizenVideoSurface({super.key, required this.player});

  final PlayerTizen player;

  @override
  Widget build(BuildContext context) {
    return Stack(
      fit: StackFit.expand,
      children: [
        ValueListenableBuilder(
          valueListenable: player.controller,
          builder: (context, controller, _) {
            if (controller == null) return const SizedBox.expand();
            return ValueListenableBuilder(
              valueListenable: controller,
              builder: (context, value, _) => ValueListenableBuilder(
                valueListenable: player.boxFitMode,
                builder: (context, mode, _) {
                  // The plugin places the video over this widget's bounds.
                  final video = tizen.VideoPlayer(controller, key: ObjectKey(controller));
                  if (mode != 0 || !value.isInitialized || value.size.isEmpty) return video;
                  return Center(
                    child: AspectRatio(aspectRatio: value.size.aspectRatio, child: video),
                  );
                },
              ),
            );
          },
        ),
        IgnorePointer(
          child: ValueListenableBuilder(
            valueListenable: player.subtitleText,
            builder: (context, text, _) => text.isEmpty ? const SizedBox.shrink() : _Subtitle(text: text),
          ),
        ),
      ],
    );
  }
}

class _Subtitle extends StatelessWidget {
  const _Subtitle({required this.text});

  final String text;

  static Color _color(String hex, Color fallback) {
    final value = int.tryParse(hex.replaceFirst('#', ''), radix: 16);
    return value == null ? fallback : Color(0xFF000000 | value);
  }

  @override
  Widget build(BuildContext context) {
    final settings = SettingsService.instance;
    // Sizes follow mpv's convention of a 720-line canvas.
    final scale = MediaQuery.sizeOf(context).height / 720;
    final border = settings.read(SettingsService.subtitleBorderSize) * scale;
    final opacity = settings.read(SettingsService.subtitleBackgroundOpacity) / 100;
    return Align(
      alignment: Alignment(0, (settings.read(SettingsService.subtitlePosition) / 50 - 1).clamp(-1.0, 1.0)),
      child: Padding(
        padding: EdgeInsets.symmetric(horizontal: 48 * scale, vertical: 32 * scale),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(
            fontSize: settings.read(SettingsService.subtitleFontSize) * scale,
            color: _color(settings.read(SettingsService.subtitleTextColor), Colors.white),
            backgroundColor: opacity <= 0
                ? null
                : _color(
                    settings.read(SettingsService.subtitleBackgroundColor),
                    Colors.black,
                  ).withValues(alpha: opacity),
            fontWeight: settings.read(SettingsService.subtitleBold) ? FontWeight.bold : null,
            fontStyle: settings.read(SettingsService.subtitleItalic) ? FontStyle.italic : null,
            shadows: border <= 0
                ? null
                : [
                    for (final offset in const [Offset(-1, -1), Offset(1, -1), Offset(-1, 1), Offset(1, 1)])
                      Shadow(
                        color: _color(settings.read(SettingsService.subtitleBorderColor), Colors.black),
                        offset: offset * (border / 2),
                      ),
                  ],
          ),
        ),
      ),
    );
  }
}
