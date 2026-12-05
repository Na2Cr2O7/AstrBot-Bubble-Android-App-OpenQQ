import 'package:flutter/material.dart';
import 'package:settings/settings.dart';

/// 外观设置：Material 3 主题色 + 是否跟随系统强调色。
///
/// 只保留两项：自定义主题色、使用系统强调色（Android 12+ 动态取色，
/// 低版本自动回落到主题色）。改动通过 [revision] 通知 MaterialApp 重建主题。
class ThemePreferences {
  ThemePreferences._();

  static const Color defaultSeed = Color(0xFF4C6FFF);

  /// 预设色板：覆盖常用色相，直接点选即可。
  static const List<Color> palette = <Color>[
    Color(0xFF4C6FFF),
    Color(0xFF6750A4),
    Color(0xFF7D5260),
    Color(0xFF9C4146),
    Color(0xFFB3261E),
    Color(0xFFC86400),
    Color(0xFF8B6A00),
    Color(0xFF3F6C1E),
    Color(0xFF006C4C),
    Color(0xFF00639B),
    Color(0xFF006A6A),
    Color(0xFF4A5A7A),
    Color(0xFF5B5D72),
    Color(0xFF3D3D3D),
  ];

  static SettingNode get _seedNode => 'appearance_seed_color'.setting;
  static SettingNode get _followSystemNode =>
      'appearance_follow_system_accent'.setting;

  /// 主题变更计数，MaterialApp 监听它重建。
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static Color get seedColor {
    final raw = _seedNode.get();
    final argb = raw is int ? raw : int.tryParse('${raw ?? ''}');
    if (argb == null || argb == 0) return defaultSeed;
    return Color(argb);
  }

  static void setSeedColor(Color color) {
    _seedNode.set(color.toARGB32());
    _bump();
  }

  static bool get followSystemAccent {
    final raw = _followSystemNode.get();
    if (raw is bool) return raw;
    return '${raw ?? ''}' == 'true';
  }

  static void setFollowSystemAccent(bool value) {
    _followSystemNode.set(value);
    _bump();
  }

  static void _bump() => revision.value++;
}
