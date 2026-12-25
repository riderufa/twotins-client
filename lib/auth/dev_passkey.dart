import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cbor/cbor.dart';
import 'package:passkeys/types.dart';
import 'package:pointycastle/asn1.dart';
import 'package:pointycastle/export.dart';

import '../storage/secure_store.dart';
import 'passkeys.dart';

/// Software passkey (ES256, attestation "none") for local development and tests.
///
/// Never enabled in release or profile builds (guarded by `devPasskeyEnabled`,
/// a compile-time constant so tree shaking drops this code from non-debug
/// builds). Options and responses go through the same `passkeys` package types
/// [PlatformPasskeyGateway] uses, so the JSON the server receives is shaped
/// identically to a real phone.
///
/// Credentials (scoped by `rpId` and `userHandle`) are persisted as a list in
/// [KeyValueStore] so multiple accounts and relying parties (e.g. `localhost`
/// and `twotins.app`) coexist across app restarts.
class DevPasskeyGateway implements PasskeyGateway {
  DevPasskeyGateway({required this.origin, KeyValueStore? store})
      : _store = store ?? MemoryStore();

  /// WebAuthn origin the server accepts (`WEBAUTHN_ORIGINS`).
  final String origin;
  final KeyValueStore _store;

  static const _storageKey = 'dev.passkeys';

  int creates = 0;
  int gets = 0;

  /// Canonical unpadded base64url `userHandle` of the most recently created
  /// credential (for tests switching between multiple accounts on one phone).
  String? lastCreatedUserHandle;

  /// When set, discoverable [get] calls pick the stored credential whose
  /// `userHandle` bytes match this base64url string (instead of the most
  /// recently created one).
  String? preferredUserHandle;

  @override
  Future<Map<String, dynamic>> create(Map<String, dynamic> options) async {
    creates++;
    final req = RegisterRequestType.fromJson(options);
    final rpId = req.relyingParty.id;
    final userHandle = _b64uDecode(req.user.id);
    final existing = await _loadAll();

    if (req.excludeCredentials.isNotEmpty) {
      final excluded =
          req.excludeCredentials.map((c) => _normalizeB64u(c.id)).toSet();
      final conflict = existing.any(
        (c) => c.rpId == rpId && excluded.contains(_b64u(c.credId)),
      );
      if (conflict) {
        throw PasskeyException(
          PasskeyFailure.other,
          'credential already exists for relying party $rpId',
        );
      }
    }

    final curve = ECCurve_secp256r1();
    final rnd = FortunaRandom()
      ..seed(KeyParameter(Uint8List.fromList(
          List.generate(32, (_) => Random.secure().nextInt(256)))));
    final gen = ECKeyGenerator()
      ..init(ParametersWithRandom(ECKeyGeneratorParameters(curve), rnd));
    final pair = gen.generateKeyPair();
    final priv = pair.privateKey;
    final pub = pair.publicKey;
    final credId = Uint8List.fromList(
        List.generate(16, (_) => Random.secure().nextInt(256)));

    final updated = [
      for (final c in existing)
        if (!(c.rpId == rpId && _bytesEqual(c.userHandle, userHandle))) c,
      _StoredCredential(
        rpId: rpId,
        privateScalar: _fixed32(priv.d!),
        credId: credId,
        userHandle: userHandle,
      ),
    ];
    await _saveAll(updated);
    lastCreatedUserHandle = _b64u(userHandle);

    final cd = _clientData('webauthn.create', req.challenge);
    final att = cbor.encode(CborMap({
      CborString('fmt'): CborString('none'),
      CborString('attStmt'): CborMap({}),
      CborString('authData'): CborBytes(
        _authData(rpId, 0x5D, credId: credId, pub: pub),
      ),
    }));
    return RegisterResponseType(
      id: _b64u(credId),
      rawId: _b64u(credId),
      clientDataJSON: _b64u(cd),
      attestationObject: _b64u(att),
      transports: const ['internal', 'hybrid'],
    ).toJson();
  }

  @override
  Future<Map<String, dynamic>> get(Map<String, dynamic> options) async {
    gets++;
    final req = AuthenticateRequestType.fromJson(options);
    final existing = await _loadAll();
    Iterable<_StoredCredential> matches =
        existing.where((c) => c.rpId == req.relyingPartyId);
    final allow = req.allowCredentials;
    if (allow != null && allow.isNotEmpty) {
      final allowed = allow.map((c) => _normalizeB64u(c.id)).toSet();
      matches = matches.where((c) => allowed.contains(_b64u(c.credId)));
    }
    if (matches.isEmpty) {
      throw PasskeyException(PasskeyFailure.noCredentials);
    }
    final _StoredCredential chosen;
    final preferred = preferredUserHandle;
    if (preferred != null && (allow == null || allow.isEmpty)) {
      final wanted = _b64uDecode(preferred);
      final hit = matches.where((c) => _bytesEqual(c.userHandle, wanted));
      if (hit.isEmpty) {
        throw PasskeyException(PasskeyFailure.noCredentials);
      }
      chosen = hit.last;
    } else {
      chosen = matches.last;
    }

    final curve = ECCurve_secp256r1();
    final priv = ECPrivateKey(_bytesToBigInt(chosen.privateScalar), curve);
    final cd = _clientData('webauthn.get', req.challenge);
    final ad = _authData(req.relyingPartyId, 0x1D);
    final signed = Uint8List.fromList(
        [...ad, ...SHA256Digest().process(Uint8List.fromList(cd))]);
    final signer = ECDSASigner(SHA256Digest(), HMac(SHA256Digest(), 64))
      ..init(true, PrivateKeyParameter<ECPrivateKey>(priv));
    final sig = signer.generateSignature(signed) as ECSignature;
    final der =
        ASN1Sequence(elements: [ASN1Integer(sig.r), ASN1Integer(sig.s)])
            .encode();
    return AuthenticateResponseType(
      id: _b64u(chosen.credId),
      rawId: _b64u(chosen.credId),
      clientDataJSON: _b64u(cd),
      authenticatorData: _b64u(ad),
      signature: _b64u(der),
      userHandle: _b64u(chosen.userHandle),
    ).toJson();
  }

  Future<void> _saveAll(List<_StoredCredential> creds) => _store.write(
        _storageKey,
        jsonEncode([
          for (final c in creds)
            {
              'rp_id': c.rpId,
              'd': _b64u(c.privateScalar),
              'cred_id': _b64u(c.credId),
              'user_handle': _b64u(c.userHandle),
            },
        ]),
      );

  Future<List<_StoredCredential>> _loadAll() async {
    final raw = await _store.read(_storageKey);
    if (raw == null) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final out = <_StoredCredential>[];
      for (final item in decoded) {
        if (item is! Map<String, dynamic>) return const [];
        final rpId = item['rp_id'];
        final dRaw = item['d'];
        final credIdRaw = item['cred_id'];
        final userHandleRaw = item['user_handle'];
        if (rpId is! String ||
            rpId.isEmpty ||
            dRaw is! String ||
            credIdRaw is! String ||
            userHandleRaw is! String) {
          return const [];
        }
        final d = _b64uDecode(dRaw);
        final credId = _b64uDecode(credIdRaw);
        final userHandle = _b64uDecode(userHandleRaw);
        if (d.length != 32 || credId.isEmpty || userHandle.isEmpty) {
          return const [];
        }
        out.add(_StoredCredential(
          rpId: rpId,
          privateScalar: d,
          credId: credId,
          userHandle: userHandle,
        ));
      }
      return out;
    } on Object {
      return const [];
    }
  }

  List<int> _clientData(String type, String challenge) => utf8.encode(
        jsonEncode({
          'type': type,
          'challenge': challenge,
          'origin': origin,
          'crossOrigin': false,
        }),
      );

  Uint8List _authData(
    String rpId,
    int flags, {
    Uint8List? credId,
    ECPublicKey? pub,
  }) {
    final b = BytesBuilder()
      ..add(SHA256Digest().process(Uint8List.fromList(utf8.encode(rpId))))
      ..addByte(flags)
      ..add([0, 0, 0, 0]); // sign count 0, as synced passkeys report
    if (credId != null && pub != null) {
      b
        ..add(Uint8List(16)) // AAGUID
        ..add([credId.length >> 8, credId.length & 0xff])
        ..add(credId)
        ..add(cbor.encode(CborMap({
          CborSmallInt(1): CborSmallInt(2), // kty: EC2
          CborSmallInt(3): CborSmallInt(-7), // alg: ES256
          CborSmallInt(-1): CborSmallInt(1), // crv: P-256
          CborSmallInt(-2): CborBytes(_fixed32(pub.Q!.x!.toBigInteger()!)),
          CborSmallInt(-3): CborBytes(_fixed32(pub.Q!.y!.toBigInteger()!)),
        })));
    }
    return b.toBytes();
  }
}

class _StoredCredential {
  const _StoredCredential({
    required this.rpId,
    required this.privateScalar,
    required this.credId,
    required this.userHandle,
  });

  final String rpId;
  final Uint8List privateScalar;
  final Uint8List credId;
  final Uint8List userHandle;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

Uint8List _fixed32(BigInt v) {
  final out = Uint8List(32);
  for (var i = 31; i >= 0; i--) {
    out[i] = (v & BigInt.from(0xff)).toInt();
    v >>= 8;
  }
  return out;
}

BigInt _bytesToBigInt(Uint8List bytes) {
  var result = BigInt.zero;
  for (final b in bytes) {
    result = (result << 8) | BigInt.from(b);
  }
  return result;
}

String _b64u(List<int> b) => base64Url.encode(b).replaceAll('=', '');

String _normalizeB64u(String s) => s.replaceAll('=', '');

Uint8List _b64uDecode(String s) =>
    base64Url.decode(s.padRight(s.length + (4 - s.length % 4) % 4, '='));
