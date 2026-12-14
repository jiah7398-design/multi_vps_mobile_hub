import 'package:flutter/material.dart';

import '../../models/protocol.dart';

/// Native Android (ColorOS / Material You) dual-theme design system for realme GT6:
/// - Porcelain Light (default): bright, airy `#F6F7FB` canvas + `#FFFFFF` squircle cards.
/// - AMOLED Dark: pure `#000000` / `#151922` surfaces tailored for LTPO OLED screens.
class AccountPalette {
  const AccountPalette._();

  static const List<Color> _fallbackSwatches = <Color>[
    Color(0xFF6366F1), // Indigo
    Color(0xFF10B981), // Emerald
    Color(0xFFF59E0B), // Amber
    Color(0xFF0EA5E9), // Sky
    Color(0xFFEC4899), // Pink
    Color(0xFF8B5CF6), // Violet
    Color(0xFF14B8A6), // Teal
    Color(0xFFF97316), // Orange
  ];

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
        return const Color(0xFF0EA5E9);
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

  static Color healthColor(AccountHealthState state) {
    switch (state) {
      case AccountHealthState.active:
        return const Color(0xFF22C55E);
      case AccountHealthState.checking:
      case AccountHealthState.verifying:
        return const Color(0xFF0EA5E9);
      case AccountHealthState.challengeDetected:
        return const Color(0xFFF59E0B);
      case AccountHealthState.pausedAwaitingHuman:
      case AccountHealthState.humanTakeover:
        return const Color(0xFFF43F5E);
      case AccountHealthState.offline:
        return const Color(0xFF94A3B8);
    }
  }

  static String friendlyHealthLabel(AccountHealthState state, bool online) {
    if (!online && state == AccountHealthState.offline) {
      return '离线';
    }
    switch (state) {
      case AccountHealthState.active:
        return '在线';
      case AccountHealthState.checking:
      case AccountHealthState.verifying:
        return '同步中';
      case AccountHealthState.challengeDetected:
      case AccountHealthState.pausedAwaitingHuman:
      case AccountHealthState.humanTakeover:
        return '需手动登录';
      case AccountHealthState.offline:
        return '离线';
    }
  }

  static IconData platformIcon(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return Icons.auto_awesome_rounded;
      case PlatformType.gemini:
        return Icons.diamond_rounded;
      case PlatformType.webApp:
        return Icons.language_rounded;
      case PlatformType.androidApp:
        return Icons.smartphone_rounded;
    }
  }

  static String platformShortLetter(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return 'M';
      case PlatformType.gemini:
        return 'G';
      case PlatformType.webApp:
        return 'W';
      case PlatformType.androidApp:
        return 'A';
    }
  }

  static String platformShortBadge(PlatformType platform) {
    switch (platform) {
      case PlatformType.muse:
        return 'Muse';
      case PlatformType.gemini:
        return 'Gemini';
      case PlatformType.webApp:
        return '网页';
      case PlatformType.androidApp:
        return '云安卓';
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

  static String ipTail(String masked) {
    final String cleaned = masked.trim();
    if (cleaned.isEmpty) return '';
    final List<String> parts = cleaned.split('.');
    if (parts.isEmpty) return cleaned;
    return '.${parts.last}';
  }

  /// Surface card background matching current Light/Dark theme.
  static Color cardSurface(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF151922)
        : Colors.white;
  }

  /// Soft elevated pill background (inputs, secondary buttons, inactive chips).
  static Color softPillSurface(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF1E2430)
        : const Color(0xFFEDF1F7);
  }

  /// Subtle hairline divider color.
  static Color subtleBorder(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF232A38)
        : const Color(0xFFE5EAF2);
  }

  static Color primaryText(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFFF8FAFC)
        : const Color(0xFF111827);
  }

  static Color secondaryText(BuildContext context) {
    return Theme.of(context).brightness == Brightness.dark
        ? const Color(0xFF94A3B8)
        : const Color(0xFF64748B);
  }

  /// Builds modern Material 3 Porcelain Light or AMOLED Dark theme tinted with [accentColor].
  static ThemeData buildTheme(
    Color accentColor, {
    Brightness brightness = Brightness.light,
  }) {
    final bool isDark = brightness == Brightness.dark;
    final Color scaffoldBg =
        isDark ? const Color(0xFF000000) : const Color(0xFFF6F7FB);
    final Color surfaceBg =
        isDark ? const Color(0xFF151922) : const Color(0xFFFFFFFF);
    final Color inputFill =
        isDark ? const Color(0xFF1C212D) : const Color(0xFFF1F5F9);
    final Color borderClr =
        isDark ? const Color(0xFF242B3A) : const Color(0xFFE2E8F0);

    final ColorScheme scheme = ColorScheme.fromSeed(
      seedColor: accentColor,
      brightness: brightness,
      primary: accentColor,
      surface: surfaceBg,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: scheme,
      scaffoldBackgroundColor: scaffoldBg,
      appBarTheme: AppBarTheme(
        backgroundColor: scaffoldBg,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        iconTheme: IconThemeData(
          color: isDark ? const Color(0xFFE2E8F0) : const Color(0xFF1E293B),
        ),
        titleTextStyle: TextStyle(
          color: isDark ? const Color(0xFFF8FAFC) : const Color(0xFF0F172A),
          fontSize: 16,
          fontWeight: FontWeight.w700,
        ),
      ),
      cardTheme: CardTheme(
        color: surfaceBg,
        elevation: isDark ? 0 : 0.6,
        shadowColor: Colors.black.withAlpha(16),
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(22),
          side: isDark
              ? BorderSide(color: borderClr, width: 0.8)
              : BorderSide.none,
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: surfaceBg,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
      ),
      navigationBarTheme: NavigationBarThemeData(
        backgroundColor: isDark ? const Color(0xFF0A0D14) : Colors.white,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        height: 60,
        indicatorColor: accentColor.withAlpha(isDark ? 55 : 32),
        labelTextStyle: WidgetStateProperty.resolveWith<TextStyle>(
          (Set<WidgetState> states) {
            final bool selected = states.contains(WidgetState.selected);
            return TextStyle(
              fontSize: 11.5,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
              color: selected
                  ? accentColor
                  : (isDark
                      ? const Color(0xFF94A3B8)
                      : const Color(0xFF64748B)),
            );
          },
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: inputFill,
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 16,
          vertical: 12,
        ),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(20),
          borderSide: BorderSide.none,
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(20),
          borderSide: BorderSide.none,
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(20),
          borderSide: BorderSide(color: accentColor, width: 1.4),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }
}
