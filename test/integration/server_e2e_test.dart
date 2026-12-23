// End-to-end check of the server error envelope against a real backend.
// The full auth + 1:1 + group flow (3 accounts total, staying under the
// server's 5 email-codes-per-IP-per-hour limit) runs in chat_e2e_test.dart.
// Skipped unless E2E_BASE_URL is set.
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:messenger/api/api_client.dart';

import '../support/phone.dart';

void main() {
  final skip = e2eBase == null ? 'set E2E_BASE_URL to run' : false;

  test('error envelope from the real server is parsed', () async {
    final api = ApiClient(
      baseUrl: e2eBase!,
      onTokens: (_) async {},
      httpClient: http.Client(),
    );
    await expectLater(
      api.post('/v1/signup/email/verify', {
        'attempt_id': '00000000-0000-0000-0000-000000000000',
        'code': '123456',
      }),
      throwsA(isA<ApiException>()
          .having((e) => e.code, 'code', 'attempt_not_found')),
    );
  }, skip: skip);
}
