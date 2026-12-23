// Generates the component lists in THIRD-PARTY-NOTICES.md and THIRD-PARTY-LICENSES.txt.
//
// Run in the repository root after `flutter pub get` and `flutter build apk --config-only --release`
// (which creates the Gradle wrapper); needs cargo, the Android SDK and network access.
// See BUILDING.md. Fails if a component has no known license.
import 'dart:convert';
import 'dart:io';

/// Rust targets of release builds.
const rustTargets = [
  'aarch64-linux-android',
  'x86_64-linux-android',
  'aarch64-apple-ios',
];

/// CocoaPods from the public spec repo. Podspecs are not available on Linux, so
/// the licenses are kept here; a new pod fails the run until it is added.
const podLicenses = {
  'Firebase': 'Apache-2.0',
  'FirebaseCore': 'Apache-2.0',
  'FirebaseCoreInternal': 'Apache-2.0',
  'FirebaseInstallations': 'Apache-2.0',
  'FirebaseMessaging': 'Apache-2.0',
  'FMDB': 'MIT',
  'GoogleDataTransport': 'Apache-2.0',
  'GoogleUtilities': 'Apache-2.0 AND MIT',
  'nanopb': 'Zlib',
  'PromisesObjC': 'Apache-2.0',
  'SQLCipher': 'BSD-3-Clause',
};

/// Texts for native libraries: neither POMs nor Podfile.lock carry them.
/// Also for libraries with third-party code or a NOTICE inside. Everything else must be
/// Apache-2.0.
const nativeTexts = {
  'FMDB': ['fmdb.txt'],
  'GoogleUtilities': ['google-utilities.txt'],
  'nanopb': ['nanopb.txt'],
  'SQLCipher': ['sqlcipher.txt'],
  'net.zetetic:sqlcipher-android': ['sqlcipher.txt'],
  'androidx.camera:camera-core': ['apache-2.0.txt', 'libyuv.txt'],
  'androidx.datastore:datastore-preferences-external-protobuf': [
    'protobuf.txt',
  ],
  'com.google.android.datatransport:transport-runtime': [
    'apache-2.0.txt',
    'dagger.txt',
  ],
  'com.google.crypto.tink:tink-android': ['apache-2.0.txt', 'protobuf.txt'],
  'jakarta.inject:jakarta.inject-api': [
    'apache-2.0.txt',
    'jakarta-inject-notice.txt',
  ],
};

/// Components whose metadata does not name a license (checked by hand).
const knownLicenses = {
  'net.zetetic:sqlcipher-android': 'BSD-3-Clause',
  'allo-isolate': 'Apache-2.0',
};

/// License texts for crates that ship without one, from the upstream repositories
/// (tool/licenses/). libcrux-* and dart-sys are handled in [crate].
const crateTexts = {
  'flutter_rust_bridge': 'flutter_rust_bridge.txt',
  'flutter_rust_bridge_macros': 'flutter_rust_bridge.txt',
  'hax-lib': 'hax.txt',
  'hax-lib-macros': 'hax.txt',
  'hpke-rs': 'mpl-2.0.txt',
  'hpke-rs-crypto': 'mpl-2.0.txt',
};

/// Licenses accepted as free software. Anything else must be in [nonFreeLicenses].
const freeLicenses = {
  '0BSD',
  'AGPL-3.0-only',
  'Apache 2.0',
  'Apache License, Version 2.0',
  'Apache-2.0',
  'Apache-2.0 WITH LLVM-exception',
  'BSD-2-Clause',
  'BSD-3-Clause',
  'MIT',
  'MPL-2.0',
  'The Apache License, Version 2.0',
  'The Apache Software License, Version 2.0',
  'Unicode-3.0',
  'Unlicense',
  'Zlib',
};

const nonFreeLicenses = {
  'Android Software Development Kit License',
  'ML Kit Terms of Service',
};

class Component {
  Component(this.name, this.version, this.license, [this.texts = const []]);
  final String name;
  final String version;
  final String license;
  final List<String> texts;
}

final problems = <String>[];

Future<void> main() async {
  final dart = await dartPackages();
  final rust = await rustCrates();
  final android = await androidLibraries();
  final pods = iosPods();
  final inside = bundled(android);
  [...dart, ...rust, ...android, ...pods, ...inside].forEach(checkLicense);
  if (problems.isNotEmpty) {
    stderr.writeln('Cannot generate notices:\n  ${problems.join('\n  ')}');
    exit(1);
  }

  bool nonFree(Component c) => isNonFree(c.license);
  final out = StringBuffer()
    ..write(table('Rust crates (Android and iOS)', rust))
    ..write(table('Dart and Flutter packages', dart))
    ..write(table('Android: non-free', android.where(nonFree)))
    ..write(table('Android: open source', android.where((c) => !nonFree(c))))
    ..write(table('iOS: CocoaPods', pods))
    ..write(table('Bundled inside the components above', inside));

  const begin = '<!-- BEGIN GENERATED -->\n';
  const end = '<!-- END GENERATED -->';
  final notices = File('THIRD-PARTY-NOTICES.md');
  final old = notices.readAsStringSync();
  final from = old.indexOf(begin) + begin.length;
  final to = old.indexOf(end);
  if (from < begin.length || to < from) {
    throw StateError('markers not found in ${notices.path}');
  }
  notices.writeAsStringSync(
    '${old.substring(0, from)}\n$out${old.substring(to)}',
  );
  File('THIRD-PARTY-LICENSES.txt').writeAsStringSync(
    licenseTexts({
      'Rust': rust,
      'Dart': dart,
      'Bundled': inside,
      'Android': android,
      'iOS': pods,
    }),
  );
  stdout.writeln(
    'rust ${rust.length}, dart ${dart.length}, android ${android.length} '
    '(${android.where(nonFree).length} non-free), pods ${pods.length}',
  );
}

bool isNonFree(String license) => nonFreeLicenses.any(license.contains);

Iterable<String> licenseParts(String license) => license
    .replaceAll(RegExp('[()]'), '')
    .split(RegExp(r' OR | AND | and |/|, (?!Version)'))
    .map((p) => p.trim());

/// Every license named in the expression must be known.
void checkLicense(Component c) {
  for (final part in licenseParts(c.license)) {
    if (!freeLicenses.contains(part) && !nonFreeLicenses.contains(part)) {
      problems.add('${c.name}: unknown license "$part"');
    }
  }
}

String savedText(String file) =>
    File('tool/licenses/$file').readAsStringSync().trim();

/// Code inside the binaries that no package manager reports.
List<Component> bundled(List<Component> android) {
  final rust = RegExp(
    r'^channel *= *"(.*)"',
    multiLine: true,
  ).firstMatch(File('native/rust-toolchain.toml').readAsStringSync())![1]!;
  final sqlcipher = android
      .firstWhere((c) => c.name == 'net.zetetic:sqlcipher-android')
      .version;
  // After an update: strings libsqlcipher.so | grep OpenSSL
  if (sqlcipher != '4.10.0') {
    problems.add('sqlcipher-android $sqlcipher: check its OpenSSL version');
  }
  return [
    Component('OpenSSL (in sqlcipher-android)', '3.0.17', 'Apache-2.0', [
      savedText('openssl.txt'),
    ]),
    Component('Rust standard library', rust, 'MIT OR Apache-2.0', [
      savedText('rust-copyright.txt'),
      savedText('rust-mit.txt'),
      savedText('rust-apache.txt'),
    ]),
    Component('SQLCipher (Android and iOS)', sqlcipher, 'BSD-3-Clause', [
      savedText('sqlcipher.txt'),
    ]),
  ];
}

List<String> nativeLicenseTexts(String name, String license) {
  // The Flutter engine notices are in every Flutter app; the terms of the
  // non-free libraries are on Google's site.
  if (name.startsWith('io.flutter:') || isNonFree(license)) return const [];
  final files = nativeTexts[name];
  if (files != null) return [for (final f in files) savedText(f)];
  if (!licenseParts(license).every((p) => p.contains('Apache'))) {
    problems.add('$name: add its license text to nativeTexts');
    return const [];
  }
  return [savedText('apache-2.0.txt')];
}

String table(String title, Iterable<Component> components) {
  final b = StringBuffer('### $title\n\n| Component | Version | License |\n')
    ..write('| --- | --- | --- |\n');
  for (final c in components) {
    b.write('| `${c.name}` | ${c.version} | ${c.license} |\n');
  }
  return (b..write('\n')).toString();
}

/// Identical texts are printed once, with all components that use them.
String licenseTexts(Map<String, List<Component>> groups) {
  final users = <String, List<String>>{};
  groups.forEach((kind, components) {
    for (final c in components) {
      for (final text in c.texts) {
        users.putIfAbsent(text, () => []).add('$kind: ${c.name} ${c.version}');
      }
    }
  });
  final b = StringBuffer(
    'License texts and notices of third-party components of the TwoTins client.\n'
    'Generated by tool/gen_notices.dart; see THIRD-PARTY-NOTICES.md.\n'
    'The Flutter engine notices (package sky_engine) are not repeated here: the\n'
    'Flutter build puts them into every app (assets/flutter_assets/NOTICES.Z).\n',
  );
  users.forEach((text, names) {
    b.write('\n${'=' * 80}\n${names.join('\n')}\n${'-' * 80}\n\n$text\n');
  });
  return b.toString();
}

Future<String> run(String exe, List<String> args, {String? dir}) async {
  final r = await Process.run(
    exe,
    args,
    workingDirectory: dir,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  if (r.exitCode != 0) {
    throw ProcessException(exe, args, '${r.stderr}', r.exitCode);
  }
  return r.stdout as String;
}

List<Component> sorted(Iterable<Component> c) => c.toList()
  ..sort((a, b) {
    final byName = a.name.compareTo(b.name);
    return byName != 0 ? byName : a.version.compareTo(b.version);
  });

final _licenseFile = RegExp(
  r'^(licen[sc]e|copying|copyright|notice|unlicense)',
  caseSensitive: false,
);

List<String> textsIn(Directory dir) {
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => _licenseFile.hasMatch(f.uri.pathSegments.last))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
  return [
    for (final f in files)
      utf8
          .decode(f.readAsBytesSync(), allowMalformed: true)
          .replaceAll('\r\n', '\n')
          .trim(),
  ];
}

// --- Dart ---

Future<List<Component>> dartPackages() async {
  final deps = jsonDecode(await run('dart', ['pub', 'deps', '--json'])) as Map;
  final packages = {
    for (final p in deps['packages'] as List) p['name'] as String: p as Map,
  };
  final config = File('.dart_tool/package_config.json').absolute;
  final roots = {
    for (final p in (jsonDecode(config.readAsStringSync()) as Map)['packages'])
      p['name'] as String: config.uri.resolve(p['rootUri'] as String),
  };

  // Everything reachable from the app without its dev_dependencies.
  final seen = <String>{};
  final queue = [...packages[deps['root']]!['directDependencies'] as List]
      .cast<String>();
  while (queue.isNotEmpty) {
    final name = queue.removeLast();
    if (seen.add(name)) {
      queue.addAll((packages[name]!['dependencies'] as List).cast<String>());
    }
  }

  final result = <Component>[];
  for (final name in seen) {
    final package = packages[name]!;
    // Our own plugin; the SDK packages share the Flutter license.
    if (package['source'] == 'path') continue;
    if (name == 'sky_engine') {
      result.add(Component(name, 'Flutter SDK', 'BSD-3-Clause'));
      continue;
    }
    var dir = Directory.fromUri(roots[name]!);
    var texts = textsIn(dir);
    if (package['source'] == 'sdk') {
      while (texts.isEmpty && dir.parent.path != dir.path) {
        dir = dir.parent;
        texts = textsIn(dir);
      }
    }
    if (texts.isEmpty) problems.add('Dart package $name: no license text');
    final license = knownLicenses[name] ?? detectLicense(texts.join('\n'));
    if (license == null) {
      problems.add('Dart package $name: license not recognized');
      continue;
    }
    result.add(
      Component(
        name,
        package['source'] == 'sdk'
            ? 'Flutter SDK'
            : package['version'] as String,
        license,
        texts,
      ),
    );
  }
  return sorted(result);
}

/// pub packages carry only the text of the license.
String? detectLicense(String text) {
  final t = text.replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  // The MPL text itself mentions the GPL family (secondary licenses).
  if (t.startsWith('mozilla public license')) return 'MPL-2.0';
  final found = [
    if (t.contains('gnu affero general public license')) 'AGPL-3.0',
    if (t.contains('gnu lesser general public license')) 'LGPL',
    if (t.contains('gnu general public license') &&
        !t.contains('affero') &&
        !t.contains('mozilla public license'))
      'GPL',
    if (t.contains('mozilla public license')) 'MPL-2.0',
    if (t.contains('apache license') && t.contains('version 2.0')) 'Apache-2.0',
    if (t.contains('permission is hereby granted, free of charge')) 'MIT',
    if (t.contains('redistribution and use in source and binary forms'))
      t.contains('neither the name') || t.contains('names of its contributors')
          ? 'BSD-3-Clause'
          : 'BSD-2-Clause',
  ];
  return found.isEmpty ? null : found.join(' and ');
}

// --- Rust ---

Future<List<Component>> rustCrates() async {
  final result = <String, Component>{};
  for (final target in rustTargets) {
    final meta = jsonDecode(
      await run('cargo', [
        'metadata',
        '--locked',
        '--format-version',
        '1',
        '--filter-platform',
        target,
      ], dir: 'native'),
    ) as Map;
    final packages = {
      for (final p in meta['packages'] as List) p['id'] as String: p as Map,
    };
    final resolve = meta['resolve'] as Map;
    final nodes = {
      for (final n in resolve['nodes'] as List) n['id'] as String: n as Map,
    };
    final root = resolve['root'] as String;
    final seen = <String>{};
    final queue = [root];
    while (queue.isNotEmpty) {
      final id = queue.removeLast();
      if (!seen.add(id)) continue;
      for (final dep in nodes[id]!['deps'] as List) {
        // kind null: normal dependency (not a build or dev one).
        if ((dep['dep_kinds'] as List).any((k) => k['kind'] == null)) {
          queue.add(dep['pkg'] as String);
        }
      }
    }
    for (final id in seen.where((id) => id != root)) {
      result[id] ??= crate(packages[id]!);
    }
  }
  return sorted(result.values);
}

Component crate(Map package) {
  final name = package['name'] as String;
  final license = package['license'] as String? ?? knownLicenses[name];
  if (license == null) problems.add('Rust crate $name: no license');
  var dir = File(package['manifest_path'] as String).parent;
  var texts = textsIn(dir);
  // A crate of a git workspace: the license is at the root of the checkout.
  final isGit = '${package['source']}'.startsWith('git+');
  while (isGit &&
      texts.isEmpty &&
      !FileSystemEntity.isDirectorySync('${dir.path}/.git') &&
      dir.parent.path != dir.path) {
    dir = dir.parent;
    texts = textsIn(dir);
  }
  if (texts.isEmpty && name == 'dart-sys') {
    texts = textsIn(Directory('${dir.path}/dart-sdk'));
  }
  final saved = name.startsWith('libcrux-') ? 'libcrux.txt' : crateTexts[name];
  if (texts.isEmpty && saved != null) texts = [savedText(saved)];
  if (texts.isEmpty) problems.add('Rust crate $name: no license text');
  return Component(name, package['version'] as String, '$license', texts);
}

// --- Android ---

Future<List<Component>> androidLibraries() async {
  final out = await run('./gradlew', [
    '-q',
    ':app:dependencies',
    '--configuration',
    'releaseRuntimeClasspath',
  ], dir: 'android');
  final coordinates = <String>{};
  final line = RegExp(
    r'--- ([\w.\-]+):([\w.\-]+)(?::(\{[^}]*\}|[^\s:]+))?(?: -> ([^\s:]+))?(.*)$',
  );
  for (final l in const LineSplitter().convert(out)) {
    final m = line.firstMatch(l);
    // (c): a version constraint, not a dependency.
    if (m == null || m[5]!.contains('(c)')) continue;
    if (m[5]!.contains('FAILED')) throw StateError('unresolved: $l');
    final version = m[4] ?? m[3];
    if (version != null) coordinates.add('${m[1]}:${m[2]}:$version');
  }
  if (coordinates.isEmpty) throw StateError('no Android dependencies found');
  final result = <Component>[];
  for (final c in coordinates) {
    final [group, artifact, version] = c.split(':');
    // Flutter engine artifacts, covered by the Flutter license.
    final license = group == 'io.flutter'
        ? 'BSD-3-Clause'
        : knownLicenses['$group:$artifact'] ??
              pomLicense(group, artifact, version);
    if (license == null) {
      problems.add('Android library $c: no license in its POM');
    } else {
      final name = '$group:$artifact';
      result.add(
        Component(name, version, license, nativeLicenseTexts(name, license)),
      );
    }
  }
  return sorted(result);
}

String? pomLicense(String group, String artifact, String version) {
  final home =
      Platform.environment['GRADLE_USER_HOME'] ??
      '${Platform.environment['HOME']}/.gradle';
  final dir = Directory(
    '$home/caches/modules-2/files-2.1/$group/$artifact/$version',
  );
  if (!dir.existsSync()) return null;
  final pom = dir
      .listSync(recursive: true)
      .whereType<File>()
      .where((f) => f.path.endsWith('.pom'))
      .firstOrNull
      ?.readAsStringSync();
  if (pom == null) return null;
  final names = {
    for (final m in RegExp(
      r'<license>.*?<name>(.*?)</name>',
      dotAll: true,
    ).allMatches(pom))
      m[1]!.trim(),
  };
  if (names.isNotEmpty) return names.join(', ');
  final parent = RegExp(
    r'<parent>(.*?)</parent>',
    dotAll: true,
  ).firstMatch(pom)?[1];
  if (parent == null) return null;
  String tag(String t) =>
      RegExp('<$t>(.*?)</$t>', dotAll: true).firstMatch(parent)![1]!.trim();
  return pomLicense(tag('groupId'), tag('artifactId'), tag('version'));
}

// --- iOS ---

List<Component> iosPods() {
  final lock = File('ios/Podfile.lock').readAsStringSync();
  final versions = {
    for (final m in RegExp(
      r'^  - "?([^\s/"]+)(?:/[^\s"]+)? \(([^)]+)\)',
      multiLine: true,
    ).allMatches(lock.split('\nDEPENDENCIES:').first))
      m[1]!: m[2]!,
  };
  final trunk = lock.split('\nSPEC REPOS:').last.split('\n\n').first;
  final result = <Component>[];
  for (final m in RegExp(r'^    - (\S+)$', multiLine: true).allMatches(trunk)) {
    final name = m[1]!;
    final license = podLicenses[name];
    if (license == null) {
      problems.add('pod $name: add its license to podLicenses');
    } else {
      result.add(
        Component(
          name,
          versions[name]!,
          license,
          nativeLicenseTexts(name, license),
        ),
      );
    }
  }
  return sorted(result);
}
