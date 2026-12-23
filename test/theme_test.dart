import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:messenger/ui/theme.dart';

String _hex(Color c) =>
    '#${c.toARGB32().toRadixString(16).padLeft(8, '0').substring(2).toUpperCase()}';

/// WCAG 2 contrast ratio.
double _contrast(Color a, Color b) {
  final la = a.computeLuminance();
  final lb = b.computeLuminance();
  final hi = la > lb ? la : lb;
  final lo = la > lb ? lb : la;
  return (hi + 0.05) / (lo + 0.05);
}

void main() {
  final light = lightTheme().colorScheme;
  final dark = darkTheme().colorScheme;

  test('prints the resulting brand colors', () {
    // ignore: avoid_print
    print('theme light primary=${_hex(light.primary)} '
        'secondary=${_hex(light.secondary)} '
        'primaryContainer=${_hex(light.primaryContainer)} '
        'secondaryContainer=${_hex(light.secondaryContainer)}; '
        'dark primary=${_hex(dark.primary)} secondary=${_hex(dark.secondary)} '
        'primaryContainer=${_hex(dark.primaryContainer)} '
        'secondaryContainer=${_hex(dark.secondaryContainer)}');
  });

  for (final (name, scheme) in [('light', light), ('dark', dark)]) {
    test('$name: content on primaryContainer is readable', () {
      final bg = scheme.primaryContainer;
      final primary = _contrast(scheme.primary, bg);
      final error = _contrast(scheme.error, bg);
      final onContainer = _contrast(scheme.onPrimaryContainer, bg);
      // ignore: avoid_print
      print('theme $name contrast on primaryContainer: '
          'primary=${primary.toStringAsFixed(2)} '
          'error=${error.toStringAsFixed(2)} '
          'onPrimaryContainer=${onContainer.toStringAsFixed(2)}');
      expect(primary, greaterThanOrEqualTo(3));
      expect(error, greaterThanOrEqualTo(3));
      expect(onContainer, greaterThanOrEqualTo(4.5));
    });
  }

  test('light primary stays a dark green', () {
    final p = light.primary;
    expect(p.computeLuminance(), lessThan(0.15));
    expect(p.g, greaterThan(p.r));
    expect(p.g, greaterThan(p.b));
  });

  test('light secondary is orange-brown', () {
    final s = light.secondary;
    expect(s.r, greaterThan(s.b));
    expect(s.r, greaterThan(s.g));
  });

  test('dark theme primary is lighter than light theme primary', () {
    expect(dark.primary.computeLuminance(),
        greaterThan(light.primary.computeLuminance()));
    expect(dark.secondary.computeLuminance(),
        greaterThan(light.secondary.computeLuminance()));
  });

  test('FAB uses the secondary roles', () {
    final fab = lightTheme().floatingActionButtonTheme;
    expect(fab.backgroundColor, light.secondary);
    expect(fab.foregroundColor, light.onSecondary);
  });
}
