import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cbor/cbor.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:messenger/auth/dev_passkey.dart';
import 'package:messenger/auth/passkeys.dart';
import 'package:messenger/config.dart';
import 'package:messenger/providers.dart';
import 'package:messenger/storage/secure_store.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';

void main() {
  group('resolveDevPasskey', () {
    test('returns true only in debug builds when flag is true', () {
      expect(resolveDevPasskey(isDebug: true, flag: true), isTrue);
      expect(resolveDevPasskey(isDebug: true, flag: false), isFalse);
      expect(resolveDevPasskey(isDebug: false, flag: false), isFalse);
    });

    test('throws StateError when flag is true in release or profile builds',
        () {
      expect(
        () => resolveDevPasskey(isDebug: false, flag: true),
        throwsA(isA<StateError>()),
      );
    });
  });

  test('passkeyGatewayProvider defaults to PlatformPasskeyGateway without flag',
      () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    expect(container.read(passkeyGatewayProvider), isA<PlatformPasskeyGateway>());
  });

  group('iOS ATS configuration', () {
    test('shared Info.plist has no ATS exceptions', () {
      final plist = File('ios/Runner/Info.plist').readAsStringSync();
      expect(plist, isNot(contains('NSAppTransportSecurity')));
      expect(plist, isNot(contains('NSAllowsLocalNetworking')));
      expect(plist, isNot(contains('NSAllowsArbitraryLoads')));
    });

    test('Xcode project injects NSAllowsLocalNetworking only in Debug', () {
      final pbxproj =
          File('ios/Runner.xcodeproj/project.pbxproj').readAsStringSync();
      expect(pbxproj, contains('/usr/libexec/PlistBuddy'));
      expect(pbxproj, contains('NSAllowsLocalNetworking'));
      expect(pbxproj, contains(r'\"$CONFIGURATION\" = \"Debug\"'));
      expect(pbxproj, isNot(contains('NSAllowsArbitraryLoads')));
    });
  });

  group('DevPasskeyGateway', () {
    test('persists credential across gateway recreation and signs validly',
        () async {
      final store = MemoryStore();
      final gw1 = DevPasskeyGateway(
        origin: 'http://localhost:8080',
        store: store,
      );

      final userHandle = _b64u(utf8.encode('user-handle-42'));
      final reg = await gw1.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('reg-challenge')),
        userId: userHandle,
      ));

      final pubKey = _extractPublicKeyFromRegistration(reg);

      // Recreate gateway with the same KeyValueStore (simulating app restart).
      final gw2 = DevPasskeyGateway(
        origin: 'http://localhost:8080',
        store: store,
      );
      final auth = await gw2.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('auth-challenge')),
      ));

      expect(auth['id'], reg['id']);
      expect(auth['rawId'], reg['rawId']);
      final authResp = auth['response'] as Map<String, dynamic>;
      expect(authResp['userHandle'], userHandle);
      expect(_verifyAssertionSignature(auth, pubKey), isTrue);
    });

    test('throws PasskeyFailure.noCredentials if get is called before create',
        () async {
      final gw = DevPasskeyGateway(
        origin: 'http://localhost:8080',
        store: MemoryStore(),
      );
      await expectLater(
        gw.get(_authenticateOptions(
          rpId: 'localhost',
          challenge: _b64u(utf8.encode('auth-challenge')),
        )),
        throwsA(isA<PasskeyException>()
            .having((e) => e.failure, 'failure', PasskeyFailure.noCredentials)),
      );
    });

    test('throws PasskeyFailure.noCredentials if stored credentials are corrupt',
        () async {
      final store = MemoryStore();
      await store.write('dev.passkeys', '{not-valid-json');
      final gw = DevPasskeyGateway(
        origin: 'http://localhost:8080',
        store: store,
      );
      await expectLater(
        gw.get(_authenticateOptions(
          rpId: 'localhost',
          challenge: _b64u(utf8.encode('auth-challenge')),
        )),
        throwsA(isA<PasskeyException>()
            .having((e) => e.failure, 'failure', PasskeyFailure.noCredentials)),
      );
    });

    test('uses DEV_PASSKEY_ORIGIN, server RP ID, and valid WebAuthn format',
        () async {
      const standOrigin = 'https://twotins.app';
      const standRpId = 'twotins.app';
      final expectedRpIdHash =
          SHA256Digest().process(Uint8List.fromList(utf8.encode(standRpId)));

      final store = MemoryStore();
      final gw = DevPasskeyGateway(origin: standOrigin, store: store);

      final regChallenge = _b64u(utf8.encode('stand-reg-challenge'));
      final reg = await gw.create(_registerOptions(
        rpId: standRpId,
        challenge: regChallenge,
        userId: _b64u(utf8.encode('stand-user-1')),
      ));
      final regResp = reg['response'] as Map<String, dynamic>;

      final regClientData = jsonDecode(
              utf8.decode(_b64uDecode(regResp['clientDataJSON'] as String)))
          as Map<String, dynamic>;
      expect(regClientData['type'], 'webauthn.create');
      expect(regClientData['origin'], standOrigin);
      expect(regClientData['challenge'], regChallenge);
      expect(regClientData['crossOrigin'], isFalse);

      final attMap = cbor
          .decode(_b64uDecode(regResp['attestationObject'] as String)) as CborMap;
      expect((attMap[CborString('fmt')] as CborString).toString(), 'none');
      final regAuthData =
          Uint8List.fromList((attMap[CborString('authData')] as CborBytes).bytes);
      expect(regAuthData.sublist(0, 32), expectedRpIdHash);
      expect(regAuthData[32], 0x5D);
      final credIdLen = (regAuthData[53] << 8) | regAuthData[54];
      final cose = cbor.decode(regAuthData.sublist(55 + credIdLen)) as CborMap;
      expect((cose[CborSmallInt(3)] as CborSmallInt).value, -7);

      final pubKey = _extractPublicKeyFromRegistration(reg);

      final authChallenge = _b64u(utf8.encode('stand-auth-challenge'));
      final auth = await gw.get(_authenticateOptions(
        rpId: standRpId,
        challenge: authChallenge,
      ));
      final authResp = auth['response'] as Map<String, dynamic>;

      final authClientData = jsonDecode(
              utf8.decode(_b64uDecode(authResp['clientDataJSON'] as String)))
          as Map<String, dynamic>;
      expect(authClientData['type'], 'webauthn.get');
      expect(authClientData['origin'], standOrigin);
      expect(authClientData['challenge'], authChallenge);
      expect(authClientData['crossOrigin'], isFalse);

      final authData = _b64uDecode(authResp['authenticatorData'] as String);
      expect(authData.sublist(0, 32), expectedRpIdHash);
      expect(authData[32], 0x1D);
      expect(_verifyAssertionSignature(auth, pubKey), isTrue);
    });

    test('two registrations on different RPs sign each RP with its own key',
        () async {
      final store = MemoryStore();
      final localGw =
          DevPasskeyGateway(origin: 'http://localhost:8080', store: store);
      final standGw =
          DevPasskeyGateway(origin: 'https://twotins.app', store: store);

      final localUser = _b64u(utf8.encode('alice-local'));
      final standUser = _b64u(utf8.encode('alice-stand'));

      final localReg = await localGw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c1')),
        userId: localUser,
      ));
      final standReg = await standGw.create(_registerOptions(
        rpId: 'twotins.app',
        challenge: _b64u(utf8.encode('c2')),
        userId: standUser,
      ));

      final localPub = _extractPublicKeyFromRegistration(localReg);
      final standPub = _extractPublicKeyFromRegistration(standReg);

      final localAuth = await localGw.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('a1')),
      ));
      expect(localAuth['rawId'], localReg['rawId']);
      expect((localAuth['response'] as Map)['userHandle'], localUser);
      expect(_verifyAssertionSignature(localAuth, localPub), isTrue);
      expect(_verifyAssertionSignature(localAuth, standPub), isFalse);

      final standAuth = await standGw.get(_authenticateOptions(
        rpId: 'twotins.app',
        challenge: _b64u(utf8.encode('a2')),
      ));
      expect(standAuth['rawId'], standReg['rawId']);
      expect((standAuth['response'] as Map)['userHandle'], standUser);
      expect(_verifyAssertionSignature(standAuth, standPub), isTrue);
      expect(_verifyAssertionSignature(standAuth, localPub), isFalse);
    });

    test('two accounts on the same RP coexist and allowCredentials picks one',
        () async {
      final store = MemoryStore();
      final gw =
          DevPasskeyGateway(origin: 'http://localhost:8080', store: store);

      final aliceHandle = _b64u(utf8.encode('alice'));
      final bobHandle = _b64u(utf8.encode('bob'));

      final aliceReg = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c-alice')),
        userId: aliceHandle,
      ));
      final bobReg = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c-bob')),
        userId: bobHandle,
      ));

      final alicePub = _extractPublicKeyFromRegistration(aliceReg);
      final bobPub = _extractPublicKeyFromRegistration(bobReg);

      // Without allowCredentials, returns the most recently created credential.
      final latestAuth = await gw.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('a-latest')),
      ));
      expect(latestAuth['rawId'], bobReg['rawId']);
      expect((latestAuth['response'] as Map)['userHandle'], bobHandle);
      expect(_verifyAssertionSignature(latestAuth, bobPub), isTrue);

      // With allowCredentials pointing to Alice, selects Alice's credential.
      final aliceAuth = await gw.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('a-alice')),
        allowCredentials: [aliceReg['rawId'] as String],
      ));
      expect(aliceAuth['rawId'], aliceReg['rawId']);
      expect((aliceAuth['response'] as Map)['userHandle'], aliceHandle);
      expect(_verifyAssertionSignature(aliceAuth, alicePub), isTrue);
    });

    test('repeated create for the same (rpId, userHandle) replaces only it',
        () async {
      final store = MemoryStore();
      final gw =
          DevPasskeyGateway(origin: 'http://localhost:8080', store: store);
      final aliceHandle = _b64u(utf8.encode('alice'));
      final bobHandle = _b64u(utf8.encode('bob'));

      final firstAlice = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c1')),
        userId: aliceHandle,
      ));
      final bobReg = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c-bob')),
        userId: bobHandle,
      ));
      final secondAlice = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c2')),
        userId: aliceHandle,
      ));

      expect(secondAlice['rawId'], isNot(firstAlice['rawId']));
      final stored =
          jsonDecode((await store.read('dev.passkeys'))!) as List<dynamic>;
      expect(stored, hasLength(2));

      final secondAlicePub = _extractPublicKeyFromRegistration(secondAlice);
      final bobPub = _extractPublicKeyFromRegistration(bobReg);

      final aliceAuth = await gw.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('a1')),
      ));
      expect(aliceAuth['rawId'], secondAlice['rawId']);
      expect(_verifyAssertionSignature(aliceAuth, secondAlicePub), isTrue);

      final bobAuth = await gw.get(_authenticateOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('a-bob')),
        allowCredentials: [bobReg['rawId'] as String],
      ));
      expect(bobAuth['rawId'], bobReg['rawId']);
      expect(_verifyAssertionSignature(bobAuth, bobPub), isTrue);
    });

    test('get for an RP with no credentials throws noCredentials', () async {
      final store = MemoryStore();
      final gw =
          DevPasskeyGateway(origin: 'http://localhost:8080', store: store);
      await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c1')),
        userId: _b64u(utf8.encode('alice')),
      ));

      await expectLater(
        gw.get(_authenticateOptions(
          rpId: 'twotins.app',
          challenge: _b64u(utf8.encode('a1')),
        )),
        throwsA(isA<PasskeyException>()
            .having((e) => e.failure, 'failure', PasskeyFailure.noCredentials)),
      );
    });

    test('create respects excludeCredentials for the same RP', () async {
      final store = MemoryStore();
      final gw =
          DevPasskeyGateway(origin: 'http://localhost:8080', store: store);
      final reg = await gw.create(_registerOptions(
        rpId: 'localhost',
        challenge: _b64u(utf8.encode('c1')),
        userId: _b64u(utf8.encode('alice')),
      ));

      await expectLater(
        gw.create(_registerOptions(
          rpId: 'localhost',
          challenge: _b64u(utf8.encode('c2')),
          userId: _b64u(utf8.encode('alice')),
          excludeCredentials: [reg['rawId'] as String],
        )),
        throwsA(isA<PasskeyException>()
            .having((e) => e.failure, 'failure', PasskeyFailure.other)),
      );
    });
  });
}

Map<String, dynamic> _registerOptions({
  required String rpId,
  required String challenge,
  required String userId,
  List<String>? excludeCredentials,
}) =>
    {
      'challenge': challenge,
      'rp': {'id': rpId, 'name': 'Messenger'},
      'user': {'id': userId, 'name': 'alice@example.com', 'displayName': 'Alice'},
      'pubKeyCredParams': [
        {'type': 'public-key', 'alg': -7},
      ],
      if (excludeCredentials != null)
        'excludeCredentials': [
          for (final id in excludeCredentials)
            {'type': 'public-key', 'id': id, 'transports': ['internal']},
        ],
      'timeout': 60000,
    };

Map<String, dynamic> _authenticateOptions({
  required String rpId,
  required String challenge,
  List<String>? allowCredentials,
}) =>
    {
      'challenge': challenge,
      'rpId': rpId,
      if (allowCredentials != null)
        'allowCredentials': [
          for (final id in allowCredentials)
            {'type': 'public-key', 'id': id, 'transports': ['internal']},
        ],
      'timeout': 60000,
    };

ECPublicKey _extractPublicKeyFromRegistration(Map<String, dynamic> reg) {
  final resp = reg['response'] as Map<String, dynamic>;
  final attMap =
      cbor.decode(_b64uDecode(resp['attestationObject'] as String)) as CborMap;
  final authData =
      Uint8List.fromList((attMap[CborString('authData')] as CborBytes).bytes);
  // 32 (rpIdHash) + 1 (flags) + 4 (signCount) + 16 (aaguid) = 53
  final credIdLen = (authData[53] << 8) | authData[54];
  final coseBytes = authData.sublist(55 + credIdLen);
  final cose = cbor.decode(coseBytes) as CborMap;
  final x = _bytesToBigInt(
      Uint8List.fromList((cose[CborSmallInt(-2)] as CborBytes).bytes));
  final y = _bytesToBigInt(
      Uint8List.fromList((cose[CborSmallInt(-3)] as CborBytes).bytes));
  final curve = ECCurve_secp256r1();
  return ECPublicKey(curve.curve.createPoint(x, y), curve);
}

bool _verifyAssertionSignature(
  Map<String, dynamic> auth,
  ECPublicKey pubKey,
) {
  final resp = auth['response'] as Map<String, dynamic>;
  final authData = _b64uDecode(resp['authenticatorData'] as String);
  final clientData = _b64uDecode(resp['clientDataJSON'] as String);
  final signed = Uint8List.fromList(
      [...authData, ...SHA256Digest().process(clientData)]);
  final der = _b64uDecode(resp['signature'] as String);
  final seq = ASN1Parser(der).nextObject() as ASN1Sequence;
  final r = (seq.elements![0] as ASN1Integer).integer!;
  final s = (seq.elements![1] as ASN1Integer).integer!;
  final verifier = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
    ..init(false, PublicKeyParameter<ECPublicKey>(pubKey));
  return verifier.verifySignature(signed, ECSignature(r, s));
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b);
  }
  return result;
}

String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

Uint8List _b64uDecode(String s) =>
    base64Url.decode(s.padRight(s.length + (4 - s.length % 4) % 4, '='));
