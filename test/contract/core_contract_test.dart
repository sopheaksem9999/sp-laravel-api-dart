// Core REST contract tests against a live sp-laravel-api compatible backend.
//
// Port of sp-laravel-api-js `test/core/core.contract.test.ts`. Live when
// SP_CONTRACT_URL is set; otherwise the whole group is SKIPPED (never silently
// passing). There is no replay mode in Dart. Auth is a seeded bearer token
// (SP_CONTRACT_TOKEN), and SP_CONTRACT_TABLE names the table (default
// `customers`). The seed is described in `contract/seed/README.md` of the
// client monorepo: more than 2 rows, one named `Acme, Inc.`, and `total` values
// both inside and outside [100, 500).
//
// Every request goes through the client's own public API (`SpApi.table` and
// `TableGateway`); a Dio interceptor only records the URLs that were sent.
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:sp_laravel_api/sp_laravel_api.dart';
import 'package:test/test.dart';

class _Row {
  final int id;
  final String name;
  final num? total;

  const _Row({required this.id, required this.name, this.total});

  factory _Row.fromJson(Map<String, dynamic> json) => _Row(
    id: (json['id'] as num).toInt(),
    name: json['name'] as String,
    total: json['total'] as num?,
  );
}

void main() {
  final env = Platform.environment;
  final url = env['SP_CONTRACT_URL'];
  final skipReason = url == null || url.isEmpty
      ? 'SP_CONTRACT_URL is not set; skipping live core contract tests'
      : null;
  final table = env['SP_CONTRACT_TABLE'] ?? 'customers';
  final token = env['SP_CONTRACT_TOKEN'] ?? 'replay-token';
  const select = 'id,name,total';

  final urls = <Uri>[];
  Uri lastUrl() => urls.last;

  late SpApi api;
  late TableGateway<_Row> rows;

  setUpAll(() {
    if (skipReason != null) return;
    final dio = Dio()
      ..interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            urls.add(options.uri);
            handler.next(options);
          },
        ),
      );
    api = SpApi(
      baseUrl: Uri.parse(url!.replaceAll(RegExp(r'/+$'), '')),
      dio: dio,
      auth: ApiAuth(
        headers: () async => {'Authorization': 'Bearer $token'},
        handleUnauthorized: () async => false,
      ),
    );
    rows = api.table<_Row>(table, fromJson: _Row.fromJson);
  });

  group('core contract (live backend)', () {
    test('lists page by page to the end via cursor', () async {
      final pager = rows.cursorPagination(select: select, perPage: 2);
      final seen = <int>[];
      var pages = 0;
      var ended = false;
      CursorPage<_Row>? page = await pager.firstPage();
      for (var i = 0; i < 1000 && page != null; i++) {
        pages++;
        seen.addAll(page.items.map((r) => r.id));
        // The host sends next_cursor on every non-empty page; the end is an
        // empty page or a missing next_cursor (see CursorPage.nextCursor).
        if (page.items.isEmpty || page.nextCursor == null) {
          ended = true;
          break;
        }
        page = await pager.nextPage(page);
      }
      // The loop must end on the data, not by hitting the cap.
      expect(ended, isTrue);
      expect(pages, greaterThan(1)); // the seed has > 2 rows
      expect(seen.length, greaterThan(2));
      expect(seen.toSet().length, seen.length, reason: 'no duplicate ids');
    });

    test('creates a row then gets it back', () async {
      final created = await rows.create({'name': 'Contract Co'});
      final got = await rows.get(created.id, select: select);
      expect(got.id, created.id);
      expect(got.name, 'Contract Co');
    });

    test(
      'sends per_page always, cursor= for a first cursor page, nothing for null',
      () async {
        // Dart's first cursor page is an empty cursor (`cursor=`); JS sends
        // `cursor=0`. The host treats both as the first page.
        final first = await rows.list(select: select, perPage: 3, cursor: '');
        expect(lastUrl().queryParameters['per_page'], '3');
        expect(lastUrl().queryParameters['cursor'], '');
        expect(first.items, hasLength(3));

        // The JS wire form, through the same Dart path, gives the same page.
        final zero = await rows.list(select: select, perPage: 3, cursor: '0');
        expect(lastUrl().queryParameters['cursor'], '0');
        expect(
          zero.items.map((r) => r.id).toList(),
          first.items.map((r) => r.id).toList(),
        );

        await rows.list(select: select, perPage: 3);
        expect(lastUrl().queryParameters.containsKey('cursor'), isFalse);
        expect(lastUrl().queryParameters['per_page'], '3');
      },
    );

    test('in.() with an empty list returns 0 rows', () async {
      final page = await rows.list(
        select: select,
        where: [Filter.inList('name', const [])],
        perPage: 5,
      );
      expect(lastUrl().queryParameters['name'], 'in.()');
      expect(page.items, isEmpty);
    });

    test('honours two operators on one column via and=(...)', () async {
      final all = await rows.list(select: select, perPage: 1000);
      final page = await rows.list(
        select: select,
        where: [Filter.gte('total', 100), Filter.lt('total', 500)],
        perPage: 1000,
      );
      expect(lastUrl().queryParameters['and'], '(total.gte.100,total.lt.500)');
      expect(page.items, isNotEmpty);
      // The seed holds at least one row outside [100, 500), so filtering must
      // remove something.
      expect(page.items.length, lessThan(all.items.length));
      for (final r in page.items) {
        expect(r.total, greaterThanOrEqualTo(100));
        expect(r.total, lessThan(500));
      }
    });

    test('quotes values with commas: eq."Acme, Inc."', () async {
      final page = await rows.list(
        select: select,
        where: [Filter.eq('name', 'Acme, Inc.')],
        perPage: 5,
      );
      expect(lastUrl().queryParameters['name'], 'eq."Acme, Inc."');
      expect(page.items, isNotEmpty);
      for (final r in page.items) {
        expect(r.name, 'Acme, Inc.');
      }
    });
  }, skip: skipReason);
}
