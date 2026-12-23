import 'package:material_ui/material_ui.dart';

/// Brand primary: dark muted green.
const brandGreen = Color(0xFF3E4A34);

/// Brand secondary: dark muted orange (ochre).
const brandOchre = Color(0xFF8C5A2B);

/// Light theme primary container (own chat bubble): light muted green.
const _lightPrimaryContainer = Color(0xFFDCE3D2);
const _lightOnPrimaryContainer = Color(0xFF28331F);

/// Light app theme.
ThemeData lightTheme() => _theme(Brightness.light);

/// Dark app theme.
ThemeData darkTheme() => _theme(Brightness.dark);

/// Material 3 scheme from the green seed; the secondary roles come from the
/// primary roles of an ochre-seeded scheme, so both colors adapt to the
/// brightness. The `fidelity` variant keeps the tones close to the seeds;
/// in the light theme the container roles are set separately (light).
ColorScheme brandColorScheme(Brightness brightness) {
  final base = ColorScheme.fromSeed(
    seedColor: brandGreen,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  final ochre = ColorScheme.fromSeed(
    seedColor: brandOchre,
    brightness: brightness,
    dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
  );
  final scheme = base.copyWith(
    secondary: ochre.primary,
    onSecondary: ochre.onPrimary,
    secondaryContainer: ochre.primaryContainer,
    onSecondaryContainer: ochre.onPrimaryContainer,
  );
  if (brightness == Brightness.dark) return scheme;
  // In the light scheme `fidelity` makes the containers dark (about tone 30),
  // so primary and error are hard to see on them (own chat bubble). Use a
  // light muted green for the primary container and take the secondary
  // container roles from the default (tonalSpot) ochre scheme.
  final ochreTonal =
      ColorScheme.fromSeed(seedColor: brandOchre, brightness: brightness);
  return scheme.copyWith(
    primaryContainer: _lightPrimaryContainer,
    onPrimaryContainer: _lightOnPrimaryContainer,
    secondaryContainer: ochreTonal.primaryContainer,
    onSecondaryContainer: ochreTonal.onPrimaryContainer,
  );
}

ThemeData _theme(Brightness brightness) {
  final scheme = brandColorScheme(brightness);
  return ThemeData(
    colorScheme: scheme,
    floatingActionButtonTheme: FloatingActionButtonThemeData(
      backgroundColor: scheme.secondary,
      foregroundColor: scheme.onSecondary,
    ),
  );
}
