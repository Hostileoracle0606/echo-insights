import 'package:flutter/material.dart';
import 'package:lumen/theme/lumen_colors.dart';
import 'package:lumen/theme/lumen_text.dart';

/// Non-color surface tokens: the radius scale and the warm, ink-tinted shadows.
@immutable
class LumenSurface extends ThemeExtension<LumenSurface> {
  final double radiusSm;
  final double radiusMd;
  final double radiusLg;
  final double radiusXl;
  final double radius2xl;

  /// Flat context tiles (LM-09): between radiusXl and radius2xl.
  final double radiusTile;
  final List<BoxShadow> shadowPaper;
  final List<BoxShadow> shadowInk;

  const LumenSurface({
    required this.radiusSm,
    required this.radiusMd,
    required this.radiusLg,
    required this.radiusXl,
    required this.radius2xl,
    required this.radiusTile,
    required this.shadowPaper,
    required this.shadowInk,
  });

  static final light = LumenSurface(
    radiusSm: 4,
    radiusMd: 6,
    radiusLg: 8,
    radiusXl: 12,
    radius2xl: 24,
    radiusTile: 22,
    // One hard edge, as if cut from card.
    shadowPaper: const [
      BoxShadow(color: Color(0xFFE6E0D6), offset: Offset(0, 7)),
    ],
    shadowInk: [
      BoxShadow(
        color: LumenColors.light.ink.withValues(alpha: 0.9),
        blurRadius: 0,
        offset: const Offset(0, 2),
      ),
    ],
  );

  @override
  LumenSurface copyWith({
    double? radiusSm,
    double? radiusMd,
    double? radiusLg,
    double? radiusXl,
    double? radius2xl,
    double? radiusTile,
    List<BoxShadow>? shadowPaper,
    List<BoxShadow>? shadowInk,
  }) {
    return LumenSurface(
      radiusSm: radiusSm ?? this.radiusSm,
      radiusMd: radiusMd ?? this.radiusMd,
      radiusLg: radiusLg ?? this.radiusLg,
      radiusXl: radiusXl ?? this.radiusXl,
      radius2xl: radius2xl ?? this.radius2xl,
      radiusTile: radiusTile ?? this.radiusTile,
      shadowPaper: shadowPaper ?? this.shadowPaper,
      shadowInk: shadowInk ?? this.shadowInk,
    );
  }

  @override
  LumenSurface lerp(ThemeExtension<LumenSurface>? other, double t) {
    if (other is! LumenSurface) return this;
    return LumenSurface(
      radiusSm: radiusSm + (other.radiusSm - radiusSm) * t,
      radiusMd: radiusMd + (other.radiusMd - radiusMd) * t,
      radiusLg: radiusLg + (other.radiusLg - radiusLg) * t,
      radiusXl: radiusXl + (other.radiusXl - radiusXl) * t,
      radius2xl: radius2xl + (other.radius2xl - radius2xl) * t,
      radiusTile: radiusTile + (other.radiusTile - radiusTile) * t,
      shadowPaper:
          BoxShadow.lerpList(shadowPaper, other.shadowPaper, t) ?? shadowPaper,
      shadowInk: BoxShadow.lerpList(shadowInk, other.shadowInk, t) ?? shadowInk,
    );
  }
}

/// Assembles Lumen's light [ThemeData] without Material's default purple seed.
class LumenTheme {
  LumenTheme._();

  static ThemeData light() {
    const colors = LumenColors.light;

    final colorScheme = ColorScheme(
      brightness: Brightness.light,
      primary: colors.ink,
      onPrimary: colors.paper,
      primaryContainer: colors.secondary,
      onPrimaryContainer: colors.ink,
      primaryFixed: colors.secondary,
      primaryFixedDim: colors.secondary,
      onPrimaryFixed: colors.ink,
      onPrimaryFixedVariant: colors.mutedForeground,
      secondary: colors.sage,
      onSecondary: colors.paper,
      secondaryContainer: colors.muted,
      onSecondaryContainer: colors.ink,
      secondaryFixed: colors.muted,
      secondaryFixedDim: colors.muted,
      onSecondaryFixed: colors.ink,
      onSecondaryFixedVariant: colors.mutedForeground,
      tertiary: colors.amber,
      onTertiary: colors.ink,
      tertiaryContainer: colors.amberSoft,
      onTertiaryContainer: colors.ink,
      tertiaryFixed: colors.amberSoft,
      tertiaryFixedDim: colors.amberSoft,
      onTertiaryFixed: colors.ink,
      onTertiaryFixedVariant: colors.mutedForeground,
      error: colors.destructive,
      onError: colors.destructiveForeground,
      errorContainer: Color.lerp(colors.destructive, colors.paper, 0.85)!,
      onErrorContainer: colors.destructive,
      surface: colors.paper,
      onSurface: colors.ink,
      surfaceDim: colors.muted,
      surfaceBright: colors.card,
      surfaceContainerLowest: colors.paper,
      surfaceContainerLow: colors.card,
      surfaceContainer: colors.card,
      surfaceContainerHigh: colors.card,
      surfaceContainerHighest: colors.card,
      onSurfaceVariant: colors.mutedForeground,
      outline: colors.border,
      outlineVariant: Color.lerp(colors.border, colors.paper, 0.5)!,
      shadow: colors.ink,
      scrim: colors.ink,
      inverseSurface: colors.ink,
      onInverseSurface: colors.paper,
      inversePrimary: colors.amberSoft,
      surfaceTint: colors.ink,
    );

    const pill = StadiumBorder();
    const label = TextStyle(
      fontFamily: LumenText.sansFontFamily,
      fontSize: 16,
      height: 1.3,
      fontWeight: FontWeight.w500,
      letterSpacing: 0,
    );
    const buttonPadding = EdgeInsets.symmetric(horizontal: 22, vertical: 12);
    OutlineInputBorder field(Color color, [double width = 1]) =>
        OutlineInputBorder(
          borderRadius: BorderRadius.circular(20),
          borderSide: BorderSide(color: color, width: width),
        );

    return ThemeData(
      useMaterial3: true,
      brightness: Brightness.light,
      scaffoldBackgroundColor: colors.paper,
      colorScheme: colorScheme,
      textTheme: LumenText.textTheme(
        foreground: colors.ink,
        mutedForeground: colors.mutedForeground,
      ),
      splashFactory: NoSplash.splashFactory,
      appBarTheme: AppBarTheme(
        backgroundColor: colors.paper,
        foregroundColor: colors.ink,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: LumenText.display(size: 22, color: colors.ink),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 48),
          padding: buttonPadding,
          shape: pill,
          textStyle: label,
        ),
      ),
      elevatedButtonTheme: ElevatedButtonThemeData(
        style: ElevatedButton.styleFrom(
          backgroundColor: colors.ink,
          foregroundColor: colors.paper,
          minimumSize: const Size(48, 48),
          padding: buttonPadding,
          elevation: 0,
          shape: pill,
          textStyle: label,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          backgroundColor: colors.card,
          foregroundColor: colors.ink,
          minimumSize: const Size(48, 48),
          padding: buttonPadding,
          side: BorderSide(color: colors.border),
          shape: pill,
          textStyle: label,
        ),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          foregroundColor: colors.mutedForeground,
          minimumSize: const Size(44, 44),
          shape: pill,
          textStyle: label.copyWith(fontSize: 15),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: colors.card,
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 17),
        labelStyle: TextStyle(color: colors.mutedForeground),
        floatingLabelStyle: TextStyle(color: colors.youLabel),
        border: field(colors.border),
        enabledBorder: field(colors.border),
        focusedBorder: field(colors.ink, 2),
        errorBorder: field(colors.destructive),
        focusedErrorBorder: field(colors.destructive, 2),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: colors.paper,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        barrierColor: const Color(0x7317100C),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
        titleTextStyle:
            LumenText.display(size: 26, height: 1.1, color: colors.ink)
                .copyWith(letterSpacing: -.4),
        contentTextStyle: TextStyle(
          fontFamily: LumenText.sansFontFamily,
          fontSize: 16,
          height: 1.5,
          color: colors.mutedForeground,
        ),
      ),
      bottomSheetTheme: const BottomSheetThemeData(
        backgroundColor: Color(0xFFF9F5EC),
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        modalElevation: 0,
        modalBarrierColor: Color(0x7317100C),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
        ),
      ),
      cardTheme: CardThemeData(
        color: colors.card,
        elevation: 0,
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: colors.border),
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: colors.card,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(20),
          side: BorderSide(color: colors.border),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: colors.ink,
        contentTextStyle: TextStyle(
          fontFamily: LumenText.sansFontFamily,
          fontSize: 15,
          height: 1.4,
          color: colors.paper,
        ),
        actionTextColor: colors.amberSoft,
        elevation: 0,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      ),
      // The light rests in the switch; on, the track is ink.
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? colors.card : colors.amber),
        trackColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? colors.ink : colors.secondary),
        trackOutlineColor: WidgetStateProperty.resolveWith((s) =>
            s.contains(WidgetState.selected) ? colors.ink : colors.border),
        trackOutlineWidth: const WidgetStatePropertyAll(1),
      ),
      listTileTheme: ListTileThemeData(
        titleTextStyle: TextStyle(
          fontFamily: LumenText.sansFontFamily,
          fontSize: 17,
          height: 1.3,
          fontWeight: FontWeight.w500,
          color: colors.ink,
        ),
        minVerticalPadding: 12,
      ),
      dividerTheme: DividerThemeData(color: colors.border, space: 1),
      progressIndicatorTheme: ProgressIndicatorThemeData(color: colors.amber),
      extensions: [colors, LumenSurface.light],
    );
  }
}
