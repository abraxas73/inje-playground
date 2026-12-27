import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:playground/gw/gw_api.dart';
import 'package:playground/gw/gw_client.dart';
import 'package:playground/gw/gw_creds.dart';

const _creds = GwCreds(authToken: 'g|7|s', signKey: 'k');
final _now = DateTime(2026, 10, 4, 12);
http.Response ok(Object? data) => http.Response(jsonEncode({'resultCode': 0, 'resultData': data}), 200, headers: {'content-type': 'application/json'});
const session = {'sessionInfo': {'ucUserInfo': {'compSeq': '10', 'deptSeq': '20', 'empName': '홍', 'emailAdd': 'h', 'emailDomain': 'x.com', 'erpEmpSeq': 'E1', 'erpDeptSeq': 'D1', 'erpCompSeq': 'C1'}}};

/// 경로별 응답 + 호출 기록. 같은 경로가 여러 번이면 순서대로 소비한다.
class Fake {
  Fake(this.routes);
  final Map<String, List<Object?>> routes;
  final calls = <(String, Map<String, dynamic>)>[];
  GwApi api() => GwApi(GwClient(httpClient: MockClient((r) async {
        final body = r.body.startsWith('{') ? jsonDecode(r.body) as Map<String, dynamic> : <String, dynamic>{'form': r.body};
        calls.add((r.url.path, body));
        final q = routes[r.url.path];
        if (q == null || q.isEmpty) return http.Response('{"resultCode":999,"resultMsg":"unexpected ${r.url.path}"}', 200);
        return ok(q.length == 1 ? q.first : q.removeAt(0));
      }), creds: () => _creds, now: () => _now), now: () => _now);
  int count(String path) => calls.where((c) => c.$1 == path).length;
}

void main() {
  test('approvalCounts: 세션 값으로 body를 채우고 라벨 맵을 돌려준다', () async {
    final f = Fake({'/gw/gw050A02': [session], '/eap/api/getMenuCountInfo': [{'1001000': '2'}]});
    expect(await f.api().approvalCounts(), {'pending': 2, 'approved': 0, 'reference': 0, 'sent': 0});
    final body = f.calls.last.$2;
    expect((body['deptSeq'], body['compSeq'], body['bizSeq'], body['empSeq'], body['groupSeq'], body['userSe'], body['pageCode']), ('20', '10', '10', '7', 'g', 'USER|AT', 'EapSide'));
  });
  test('pendingApprovals: eap105A04 미결함 body + map.list 정제, 오래 기다린 순', () async {
    final f = Fake({'/gw/gw050A02': [session], '/eap/eap105A04': [{'map': {'totalCount': 2, 'list': [
      {'DOC_ID': 'B', 'FORM_ID': '1', 'DOC_TITLE': 'b', 'ARRIVED_DT': '20261003', 'READYN': 'Y'},
      {'DOC_ID': 'A', 'FORM_ID': '1', 'DOC_TITLE': 'a', 'ARRIVED_DT': '20260920', 'READYN': 'N'},
    ]}}]});
    final (total, docs) = await f.api().pendingApprovals();
    expect(total, 2);
    expect(docs.map((d) => d.docId), ['A', 'B']);
    final body = f.calls.last.$2;
    expect((body['eaBoxId'], body['menuNo'], body['periodPicker'], body['sfrDt'], body['stoDt'], body['pageSize']), ('1000900', '1001000', 'ARRIVED_DT', '20260706', '20261004', '50'));
  });
  test('approvalDetail: eap111A04, 열람 처리 없음(setReadYn N)', () async {
    final f = Fake({'/eap/eap111A04': [{'docTitle': 't', 'contentsWord': 'c', 'empName': '김'}]});
    final d = await f.api().approvalDetail('D1', '7');
    expect((d.title, d.content, d.drafter), ('t', 'c', '김'));
    expect((f.calls.last.$2['doc_id'], f.calls.last.$2['form_id'], f.calls.last.$2['setReadYn']), ('D1', '7', 'N'));
  });
  test('attendanceToday: 근태 코드(empCd/coCd)와 오늘 날짜', () async {
    final f = Fake({'/gw/gw050A02': [session], '/human/common/judgeTimeManagement/getTodayComeLeaveInfo': [{'comeTm': '202610040902', 'leaveTm': ''}]});
    final a = await f.api().attendanceToday();
    expect((a.workDt, a.comeTm, a.clockedOut), ('20261004', '202610040902', false));
    expect((f.calls.last.$2['empCd'], f.calls.last.$2['coCd'], f.calls.last.$2['workDt']), ('E1', 'C1', '20261004'));
  });
  test('punch: 이미 출근 기록이 있으면 기록 호출 0회, already', () async {
    final f = Fake({'/gw/gw050A02': [session], '/human/common/judgeTimeManagement/getTodayComeLeaveInfo': [{'comeTm': '202610040902', 'leaveTm': ''}]});
    final r = await f.api().punch(clockIn: true);
    expect((r.ok, r.already, r.kind), (true, true, '출근'));
    expect(f.count('/human/common/judgeTimeManagement/getJudgeTimeManagement'), 0);
  });
  test('punch: 기록 → read-back으로 반영 판정(attendFg 4=퇴근)', () async {
    const base = '/human/common/judgeTimeManagement';
    final f = Fake({'/gw/gw050A02': [session], '$base/getTodayComeLeaveInfo': [{'comeTm': '202610040902', 'leaveTm': ''}, {'comeTm': '202610040902', 'leaveTm': '202610041805'}], '$base/confirmApplicationStatus': [{}], '$base/getJudgeTimeManagement': [{'successCount': 1}]});
    final r = await f.api().punch(clockIn: false);
    expect((r.ok, r.already, r.verified, r.kind, r.leaveTm), (true, false, true, '퇴근', '202610041805'));
    final punch = f.calls.firstWhere((c) => c.$1 == '$base/getJudgeTimeManagement').$2;
    expect(punch['type'], 'WEB');
    expect((punch['judgeData'] as Map)['attendFg'], '4');
    expect((punch['judgeData'] as Map)['deptCd'], 'D1');
  });
  test('punch: read-back에 반영이 없으면 ok=false·verified=false', () async {
    const base = '/human/common/judgeTimeManagement';
    final f = Fake({'/gw/gw050A02': [session], '$base/getTodayComeLeaveInfo': [{'comeTm': '', 'leaveTm': ''}, {'comeTm': '', 'leaveTm': ''}], '$base/confirmApplicationStatus': [{}], '$base/getJudgeTimeManagement': [{}]});
    final r = await f.api().punch(clockIn: true);
    expect((r.ok, r.verified), (false, false));
  });
  test('events: sc111A02 목록(10분 캐시) → sc111A03 calList/날짜', () async {
    final f = Fake({'/gw/gw050A02': [session], '/schres/sc111A02': [{'resultList': [{'mcalSeq': '1', 'calType': '', 'empSeq': '7'}]}], '/schres/sc111A03': [{'resultList': [{'schSeq': 'a', 'schTitle': 't', 'startDate': '202610041000', 'endDate': '202610041100', 'delYn': 'Y'}]}]});
    final api = f.api();
    final ev = await api.events(DateTime(2026, 10, 4));
    expect(ev.single.title, 't');
    await api.events(DateTime(2026, 10, 4));
    expect(f.count('/schres/sc111A02'), 1);
    final body = f.calls.last.$2;
    expect((body['startDate'], body['endDate'], body['mySchYn'], body['langCode']), ('20261004', '20261004', 'N', 'kr'));
    expect(body['calList'], [{'mcalSeq': '1', 'calType': 'E', 'adminYn': 'Y', 'color': ''}]);
    expect((body['companyInfo'] as Map)['compSeq'], '10');
  });
  test('reservations: rs121A01 자원 전체 → rs121A05, 시작 시각순', () async {
    final f = Fake({'/gw/gw050A02': [session], '/schres/rs121A01': [{'resultList': [{'resSeq': '45', 'resName': 'A'}, {'resSeq': '46', 'resName': 'B'}]}], '/schres/rs121A05': [{'resultList': [
      {'resSeq': '46', 'resName': 'B', 'resStartDate': '202610041500', 'resEndDate': '202610041600', 'empSeq': '9'},
      {'resSeq': '45', 'resName': 'A', 'resStartDate': '202610041000', 'resEndDate': '202610041100', 'empSeq': '7'},
    ]}]});
    final rs = await f.api().reservations(DateTime(2026, 10, 4));
    expect(rs.map((r) => r.resName), ['A', 'B']);
    final body = f.calls.last.$2;
    expect(body['resList'], [{'resSeq': '45'}, {'resSeq': '46'}]);
    // 자원 종류를 고정하면 새로 생긴 종류(2026-12 17층 회의실 attrSeq 4)가 빠진다 — 빈 목록 = 전 종류
    expect(f.calls.firstWhere((c) => c.$1 == '/schres/rs121A01').$2['attrList'], isEmpty);
    expect(body['statusType'], ['10', '20']);
    expect((body['menuAuth'], body['startDate']), ('USER', '20261004'));
  });
  test('mailSummary: mail000A03 body {}', () async {
    final f = Fake({'/mail/mail000A03': [[{'boxnameSeq': 1, 'count': 1, 'totalCount': 2}, {'unreadCount': 4, 'toMeCount': 2, 'totalCount': 9}]]});
    final s = await f.api().mailSummary();
    expect((s.unread, s.toMe), (4, 2));
    expect(f.calls.last.$2, isEmpty);
  });
  test('inbox: mail000A01에서 INBOX seq를 찾아 mail003A01(mainApiCode 필수)', () async {
    final f = Fake({'/mail/mail000A01': [{'list': [{'fullname': 'INBOX', 'mboxSeq': '777'}]}], '/mail/mail003A01': [{'Records': [{'muid': 1, 'subject': 'a', 'seen': 0}], 'TotalRecordCount': 10, 'TotalUnseenCount': 3}]});
    final (unseen, items) = await f.api().inbox(pageSize: 5);
    expect((unseen, items.single.subject), (3, 'a'));
    final body = f.calls.last.$2;
    expect((body['mainApiCode'], body['mboxSeq'], body['pageSize'], body['sort'], body['sortType'], body['seen']), ('mail003A01', 777, 5, 'rfc822date', 'desc', false));
  });
  test('inbox: INBOX를 못 찾으면 GwException', () async {
    final f = Fake({'/mail/mail000A01': [{'list': []}]});
    await expectLater(f.api().inbox(), throwsA(isA<GwException>()));
  });
  test('[리뷰2] 기록 호출이 실패해도 read-back을 해서 서버 상태로 판정한다', () async {
    const base = '/human/common/judgeTimeManagement';
    // 기록 응답은 resultCode 999(실패)지만 서버엔 이미 찍혀 있는 경우
    final f = Fake({'/gw/gw050A02': [session], '$base/getTodayComeLeaveInfo': [{'comeTm': '', 'leaveTm': ''}, {'comeTm': '202610040902', 'leaveTm': ''}], '$base/confirmApplicationStatus': [{}]});
    final r = await f.api().punch(clockIn: true);
    expect((r.ok, r.verified, r.comeTm), (true, true, '202610040902'));
    // 기록 실패 + read-back에도 없음 → 실패 + 원인 포함
    final g = Fake({'/gw/gw050A02': [session], '$base/getTodayComeLeaveInfo': [{'comeTm': '', 'leaveTm': ''}, {'comeTm': '', 'leaveTm': ''}], '$base/confirmApplicationStatus': [{}]});
    final r2 = await g.api().punch(clockIn: true);
    expect((r2.ok, r2.verified), (false, false));
    expect(r2.note, contains('unexpected'));
  });
  test('notices: 공지 집계 목록 body(noticeYn Y·프리뷰·검색) + 정제', () async {
    final f = Fake({'/board/APIHandler/ViewBoardNewAndNoticeArtList': [{'totalCnt': 1, 'articleList': [{'art_seq_no': '1', 'art_title': 'a', 'write_date': '2026-10-04 07:10:00', 'file_cnt': '0'}]}]});
    final (total, list) = await f.api().notices(pageSize: 3, search: '회식');
    expect((total, list.single.title), (1, 'a'));
    final b = f.calls.last.$2;
    expect((b['noticeYn'], b['use_list_art_content'], b['pageSize'], b['page'], b['searchTotal'], b['sort'], b['sortType'], b['apiName']), ('Y', 'Y', 3, 1, '회식', 'write_date', 'desc', 'ViewBoardNewAndNoticeArtList'));
  });
  test('notice: ViewPost body(isPrint N) + 상세', () async {
    final f = Fake({'/board/APIHandler/ViewPost': [{'art': {'art_seq_no': '7', 'art_title': 't', 'art_content': '<p>x</p>'}, 'board': {'cat_title': '자유'}, 'remarkList': []}]});
    final d = await f.api().notice('7');
    expect((d.title, d.board, d.content), ('t', '자유', 'x'));
    expect((f.calls.last.$2['art_seq_no'], f.calls.last.$2['isPrint'], f.calls.last.$2['menuCode']), ('7', 'N', 'UFA'));
  });
}
