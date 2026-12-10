import 'dart:async';

import 'package:couchplay/accounts/account.dart';
import 'package:couchplay/accounts/account_store.dart';
import 'package:couchplay/accounts/server_session.dart';
import 'package:couchplay/server/server_client.dart';
import 'package:dio/dio.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_server.dart';

const _account = Account(
  id: 'compte',
  name: 'Salon',
  host: 'http://127.0.0.1:9',
  username: 'u',
  password: 'p',
  userAgent: defaultUserAgent,
);

String _info(String active, String max) =>
    '{"user_info":{"auth":1,"status":"Active",'
    '"active_cons":"$active","max_connections":"$max"}}';

void main() {
  ProviderContainer containerWith(FakeAdapter server, {Account? account}) {
    final container = ProviderContainer(
      overrides: [
        activeAccountProvider.overrideWithValue(account),
        serverClientFactoryProvider.overrideWithValue(
          (a) => ServerClient(
            host: a.host,
            username: a.username,
            password: a.password,
            userAgent: a.userAgent,
            adapter: server,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  final provider = Provider<Future<bool> Function()>(accountConnectionsFull);

  for (final (body, full) in [
    (_info('1', '1'), true),
    (_info('3', '2'), true),
    (_info('0', '1'), false),
    ('pas du JSON', false),
    ('{"user_info":{"auth":0}}', false),
  ]) {
    test('une seule lecture ; à la limite ($full) d\'après $body', () async {
      final server = FakeAdapter.replying(body);
      final container = containerWith(server, account: _account);
      expect(await container.read(provider)(), full);
      expect(server.calls, 1);
    });
  }

  test('sans compte : faux, aucune requête', () async {
    final server = FakeAdapter.replying(_info('1', '1'));
    expect(await containerWith(server).read(provider)(), isFalse);
    expect(server.calls, 0);
  });

  test('serveur muet : faux au bout de 5 s', () {
    fakeAsync((async) {
      final server = FakeAdapter((_) => Completer<ResponseBody>().future);
      final container = containerWith(server, account: _account);
      bool? full;
      unawaited(container.read(provider)().then((value) => full = value));
      async.elapse(const Duration(seconds: 4));
      expect(full, isNull);
      async.elapse(const Duration(seconds: 2));
      expect(full, isFalse);
      expect(server.calls, 1);
    });
  });
}
