import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:playground/messenger/messenger_api.dart';
import 'package:playground/messenger/messenger_client.dart';

http.Response _json(Object o) => http.Response(jsonEncode(o), 200, headers: {'content-type': 'application/json'});

final seenPids = <String>{};

/// P077·P326(일반)·P083(프로젝트)을 searchType별로 흉내 — A=일반, B=프로젝트(메신저 앱 MeetingRoomList roomType A·B).
MessengerApi _api({bool projectFails = false}) => MessengerApi(MessengerClient(
      loadCreds: () async => (id: 'u', pw: 'p'),
      httpClient: MockClient((r) async {
        final path = r.url.path;
        if (path == '/get_token/') return _json({'token': 't', 'cur_date': '20261222'});
        if (path == '/proxymgw/proxymgw01A01') {
          return _json({'resultCode': 0, 'resultData': {'protocolList': [for (final p in ['P076', 'P077', 'P083', 'P326']) {'protocolId': p, 'protocolUrl': 'https://gw.innogrid.com/proxymgw/$p'}]}});
        }
        final env = jsonDecode(r.body) as Map;
        final pid = (env['header'] as Map)['pid'] as String;
        if (pid == 'P076') return _json({'resultCode': 0, 'resultData': {'token': 'T', 'hashKey': 'H', 'empSeq': 'me', 'companyList': []}});
        final type = (env['body'] as Map)['searchType'];
        if (pid != 'P077' && (pid == 'P083') != (type == 'B')) return _json({'resultCode': 500, 'resultMsg': 'pid·searchType 불일치'});
        if (pid == 'P326' || pid == 'P083') seenPids.add(pid);
        if (type == 'B') {
          if (projectFails) return _json({'resultCode': 500, 'resultMsg': 'x'});
          return _json({'resultCode': 0, 'resultData': {'roomList': [
            {'roomId': 'p1', 'roomType': '4', 'roomTitle': '프로젝트방', 'lastChatTimeStamp': 200},
          ]}});
        }
        return _json({'resultCode': 0, 'resultData': {'roomList': [
          {'roomId': 'a1', 'roomType': '1', 'roomTitle': '일반1', 'lastChatTimeStamp': 300},
          {'roomId': 'a2', 'roomType': '2', 'roomTitle': '일반2', 'lastChatTimeStamp': 100},
        ]}});
      }),
    ));

void main() {
  test('일반·프로젝트 방을 합쳐 마지막 대화 순으로', () async {
    final rooms = await _api().rooms();
    expect([for (final r in rooms) r.roomId], ['a1', 'p1', 'a2']);
    expect(rooms[1].roomType, '4');
  });

  test('프로젝트 목록이 실패해도 일반 목록은 보인다', () async {
    final rooms = await _api(projectFails: true).rooms();
    expect([for (final r in rooms) r.roomId], ['a1', 'a2']);
  });

  test('방 이름 검색도 프로젝트 방(P083)을 함께', () async {
    final rooms = await _api().searchRooms('방');
    expect([for (final r in rooms) r.roomId], ['a1', 'p1', 'a2']);
    expect(seenPids, {'P326', 'P083'});
  });

  test('프로젝트 검색이 실패해도 일반 검색 결과는 보인다', () async {
    final rooms = await _api(projectFails: true).searchRooms('방');
    expect([for (final r in rooms) r.roomId], ['a1', 'a2']);
  });
}
