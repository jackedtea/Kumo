// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'dart:convert';
import 'dart:typed_data' show Uint8List;

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:kumo/servers/jellyfin_dto.dart';
import 'package:kumo/servers/jellyfin_source.dart';
import 'package:kumo/servers/media_library_source.dart';
import 'package:kumo/servers/server_profile.dart';

class _FakeAdapter implements HttpClientAdapter {
  _FakeAdapter(this.handler);

  final ResponseBody Function(RequestOptions options) handler;
  final List<RequestOptions> requests = <RequestOptions>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    return handler(options);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(Object body) => ResponseBody.fromString(
  jsonEncode(body),
  200,
  headers: <String, List<String>>{
    Headers.contentTypeHeader: <String>[Headers.jsonContentType],
  },
);

(JellyfinSource, _FakeAdapter) _source(
  ResponseBody Function(RequestOptions) handler,
) {
  final adapter = _FakeAdapter(handler);
  final dio = Dio(BaseOptions(validateStatus: (_) => true))
    ..httpClientAdapter = adapter;
  return (
    JellyfinSource(
      profile: const ServerProfile(
        id: 'p1',
        name: 'Home',
        uri: 'https://media.home.lan',
        userId: 'u1',
        username: 'nam',
      ),
      token: 'tok',
      identity: const ClientIdentity(deviceId: 'dev1', deviceName: 'Test'),
      client: dio,
    ),
    adapter,
  );
}

void main() {
  group('an audiobook, as the server sends it', () {
    final heard = serverItemFromJson(<String, dynamic>{
      'Id': 'a1',
      'Name': 'Dune Messiah',
      'Type': 'AudioBook',
      'MediaType': 'Audio',
      'ParentId': 'folder1',
      'SeriesName': 'Dune',
      'IndexNumber': 2,
      'AlbumArtist': 'Frank Herbert',
      'RunTimeTicks': 756000000000,
    });

    test('is an audiobook, with its author, series and volume', () {
      expect(heard.kind, ServerItemKind.audioBook);
      expect(heard.authors, <String>['Frank Herbert']);
      expect(heard.authorLine, 'Frank Herbert');
      expect(heard.seriesTitle, 'Dune');
      expect(heard.volumeNumber, 2);
      expect(heard.parentId, 'folder1');
      expect(heard.runtime, const Duration(hours: 21));
    });

    test('an author the server files wins over the tags', () {
      final credited = serverItemFromJson(<String, dynamic>{
        'Id': 'a2',
        'Name': 'Dune',
        'Type': 'AudioBook',
        'AlbumArtist': 'Narrator',
        'People': <dynamic>[
          <String, dynamic>{'Name': 'Frank Herbert', 'Type': 'Author'},
        ],
      });

      expect(credited.authors, <String>['Frank Herbert']);
    });

    test('an ebook is nothing this app knows', () {
      final read = serverItemFromJson(<String, dynamic>{
        'Id': 'b1',
        'Name': 'Dune',
        'Type': 'Book',
      });

      expect(read.kind, ServerItemKind.unknown);
    });
  });

  group('what is asked of the server', () {
    test('a library grid asks for audiobooks beside films, not ebooks', () async {
      final (source, adapter) = _source(
        (_) => _json(<String, dynamic>{'Items': <dynamic>[]}),
      );

      await source.items('v1');
      await source.itemCount('v1');

      for (final RequestOptions request in adapter.requests) {
        final types = request.uri.queryParameters['includeItemTypes']!.split(
          ',',
        );
        expect(types, contains('AudioBook'));
        expect(types, contains('Movie'));
        expect(types, isNot(contains('Book')));
      }
    });

    test('the listening shelf asks for audiobooks, not songs', () async {
      final (source, adapter) = _source(
        (_) => _json(<String, dynamic>{'Items': <dynamic>[]}),
      );

      await source.resumableBooks(viewId: 'v1', limit: 5);

      final request = adapter.requests.single;
      expect(request.uri.path, '/UserItems/Resume');
      final query = request.uri.queryParameters;
      expect(query['mediaTypes'], 'Audio');
      expect(query['includeItemTypes'], 'AudioBook');
      expect(query['parentId'], 'v1');
      expect(query['limit'], '5');
    });

    test('a series is the folder, narrowed to the name', () async {
      final (source, adapter) = _source(
        (_) => _json(<String, dynamic>{
          'Items': <dynamic>[
            <String, dynamic>{
              'Id': 'a1',
              'Name': 'Dune',
              'Type': 'AudioBook',
              'SeriesName': 'Dune',
            },
            <String, dynamic>{
              'Id': 'a9',
              'Name': 'The Dosadi Experiment',
              'Type': 'AudioBook',
              'SeriesName': 'ConSentiency',
            },
            <String, dynamic>{'Id': 'a3', 'Name': 'Loose', 'Type': 'AudioBook'},
          ],
        }),
      );

      final volumes = await source.bookSeries('folder1', 'Dune');

      expect(volumes.map((b) => b.id), <String>['a1']);
      final query = adapter.requests.single.uri.queryParameters;
      expect(query['parentId'], 'folder1');
      expect(query['includeItemTypes'], 'AudioBook');
      expect(query['sortBy'], startsWith('IndexNumber'));
    });

    test('search can ask for audiobooks', () async {
      final (source, adapter) = _source(
        (_) => _json(<String, dynamic>{'Items': <dynamic>[]}),
      );

      await source.search(
        'dune',
        kinds: const <ServerItemKind>{ServerItemKind.audioBook},
      );

      expect(
        adapter.requests.single.uri.queryParameters['includeItemTypes'],
        'AudioBook',
      );
    });
  });
}
