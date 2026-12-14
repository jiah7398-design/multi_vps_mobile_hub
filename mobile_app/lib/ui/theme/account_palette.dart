import 'package:flutter/material.dart';

import '../../models/protocol.dart';

/// Deterministic per-account visual guardrails (accent colors, platform badges,
/// region flags, and health LEDs) to prevent cross-account mis-sends.
class AccountPalette {
  const AccountPalette._();

  static const List<Color> _fallbackSwatches = <Color>[
    Color(0xFF6366F1), // Indigo
    Color(0xFF10B981), // Emerald
    Color(0xFFF59E0B), // Amber
    Color(0xFF06B6D4), // Cyan
    Color(0xFFEC4899), // Pink
    Color(0xFF8B5CF6), // Violet
    Color(0xFF14B8A6), // Teal
    Color(0xFFF97316), // Orange
  ];

  /// Resolves the deterministic accent color for [account].
  /// Uses [account.accentHex] when valid, otherwise hashes [account.accountId].
  static Color accentFor(AccountNodeSummary account) {
    final Color? parsed = tryParseHex(account.accentHex);
    if (parsed != null) {
      return parsed;
    }
    return deterministicColorForId(account.accountId, account.platform);
  }

  static Color deterministicColorForId(
    String accountId,
    PlatformType platform,
  ) {
    if (accountId.trim().isEmpty) {
      return defaultPlatformColor(platform);
    }
    int hash = 2166136261;
    for (final int unit in accountId.codeUnits) {
      hash ^= unit;
      hash = (hash * 16777619) & 0x7FFFFFFF;
    }
    return _fallbackSwatches[hash % _fallbackSwatches.length];
  }

  static Color defaultPlatformColor(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return const Color(0xFF6366F1);
      case PlatformType.gemini:
        return const Color(0xFF10B981);
      case PlatformType.webApp:
        return const Color(0xFF06B6D4);
      case PlatformType.androidApp:
        return const Color(0xFFF59E0B);
    }
  }

  static Color? tryParseHex(String rawHex) {
    String cleaned = rawHex.trim();
    if (cleaned.isEmpty) {
      return null;
    }
    if (cleaned.startsWith('#')) {
      cleaned = cleaned.substring(1);
    }
    if (cleaned.length == 6) {
      cleaned = 'FF$cleaned';
    }
    if (cleaned.length != 8) {
      return null;
    }
    final int? argb = int.tryParse(cleaned, radix: 16);
    if (argb == null) {
      return null;
    }
    return Color(argb);
  }

  /// LED status color for each watchdog health state.
  static Color healthColor(AccountHealthState state) {
    switch (state) {
      case AccountHealthState.active:
        return const Color(0xFF22C55E);
      case AccountHealthState.checking:
      case AccountHealthState.verifying:
        return const Color(0xFF38BDF8);
      case AccountHealthState.challengeDetected:
        return const Color(0xFFF59E0B);
      case AccountHealthState.pausedAwaitingHuman:
      case AccountHealthState.humanTakeover:
        return const Color(0xFFEF4444);
      case AccountHealthState.offline:
        return const Color(0xFF64748B);
    }
  }

  static IconData platformIcon(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return Icons.auto_awesome;
      case PlatformType.gemini:
        return Icons.diamond_outlined;
      case PlatformType.webApp:
        return Icons.public;
      case PlatformType.androidApp:
        return Icons.android;
    }
  }

  static String platformShortBadge(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return 'MUSE';
      case PlatformType.gemini:
        return 'GEMINI';
      case PlatformType.webApp:
        return 'WEB';
      case PlatformType.androidApp:
        return 'APK';
    }
  }

  static String regionFlag(String region) {
    final String upper = region.trim().toUpperCase();
    if (upper.startsWith('US')) return '🇺🇸';
    if (upper.startsWith('JP')) return '🇯🇵';
    if (upper.startsWith('SG')) return '🇸🇬';
    if (upper.startsWith('DE') || upper.startsWith('EU')) return '🇩🇪';
    if (upper.startsWith('GB') || upper.startsWith('UK')) return '🇬🇧';
    if (upper.startsWith('KR')) return '🇰🇷';
    if (upper.startsWith('HK')) return '🇭🇰';
    return '🌐';
  }

  /// Builds the app theme dynamically tinted with the active account's accent color.
  static ThemeData buildTheme(Color accentColor) {
    final ColorScheme scheme = ColorScheme.fromSeed(
      seedColor: accentColor,
      brightness: Brightness.dark,
      surface: const Color(0xFF0F172A),
    );
    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.dark,
      colorScheme: scheme,
      scaffoldBackgroundColor: const Color(0xFF0B1120),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF0F172A),
        elevation: 0,
        centerTitle: false,
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: const Color(0xFF1E293B),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: accentColor.withAlpha(110)),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: Color(0xFF334155)),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: accentColor, width: 1.6),
        ),
      ),
    );
  }
}
