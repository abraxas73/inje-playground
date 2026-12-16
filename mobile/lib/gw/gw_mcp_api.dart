// mobile/lib/gw/gw_mcp_api.dart — Claude 커넥터(MCP)용 저수준 호출. inno-creed가 서버 원본 봉투를 그대로 내는 도구가 많아
// 기존 GwApi(슬림 모델, 이노봇이 씀)를 바꾸지 않고 원본 resultData를 돌려주는 호출만 모았다. 요청 본문은 inno-creed 캡처(test/mcp/fixtures/captured) 그대로.
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'gw_api.dart';
import 'gw_client.dart';
import 'gw_models.dart' show calListFor, eventGbnCode, findMboxSeq;

List<Map> _rows(dynamic d, [String key = 'resultList']) => ((d is Map ? d[key] : d) as List? ?? const []).whereType<Map>().toList();

final _rosterCache = Expando<(DateTime, List<Map>)>();
const _rosterTtl = Duration(minutes: 30);

extension GwMcpApi on GwApi {
  // ── 조직 ──
  /// gw102A01 전사 부서 트리(평면 treeList, 전체 펼침).
  Future<List<Map>> orgTree() async => _rows(await client.call('/gw/APIHandler/gw102A01', {
        'parentSeq': '0', 'popupType': 'main', 'selectedType': 'tree', 'isAllCompShow': false, 'compFilter': '', 'isTreeChecked': '', 'isTreeAllOpen': true, 'isPartYn': false,
      }), 'treeList');

  /// gw102A02 부서원 원본 행(그 부서 직속).
  Future<List<Map>> deptMembers(String deptId) async => _rows(await client.call('/gw/APIHandler/gw102A02', {
        'selectedId': deptId, 'orgGubun': 'd', 'popupType': 'main', 'selectedType': 'tree', 'searchDiv': 'all', 'searchText': '',
        'isBdayOption': '1', 'isJoinDayOption': '0', 'isOrganizationDisplayOption': '5|0|1|3|', 'isGridListDisplayOption': '0', 'isLoginIdOption': '1',
      }), '');

  /// 전사 명부 원본 행(30분 캐시) — 인원 있는 부서(d)만 동시 8개씩. 부서 하나 실패는 건너뛰고 그때는 캐시하지 않는다.
  Future<List<Map>> rosterRows() async {
    final hit = _rosterCache[client];
    if (hit != null && DateTime.now().difference(hit.$1) < _rosterTtl) return hit.$2;
    final depts = [for (final d in await orgTree()) if (asStr(d['orgGubun']) == 'd' && asInt(d['childUserCnt']) > 0) asStr(d['id'])];
    final seen = <String>{}, rows = <Map>[];
    var failed = 0;
    for (var i = 0; i < depts.length; i += 8) {
      final batch = depts.sublist(i, i + 8 > depts.length ? depts.length : i + 8);
      final lists = await Future.wait(batch.map((id) => deptMembers(id).catchError((Object e) {
            if (e is GwUnauthorized) throw e;
            failed++;
            return <Map>[];
          })));
      for (final list in lists) {
        for (final r in list) {
          if (asStr(r['empSeq']).isNotEmpty && seen.add(asStr(r['empSeq']))) rows.add(r);
        }
      }
    }
    if (rows.isEmpty) throw GwException(200, 0, '명부를 불러오지 못했습니다');
    if (failed == 0) _rosterCache[client] = (DateTime.now(), rows);
    return rows;
  }

  // ── 회의실·일정 ──
  Future<dynamic> resourcesRaw() async => client.call('/schres/rs121A01', {'companyInfo': await client.companyInfo(), 'searchText': '', 'attrUseYn': '', 'attrList': ['1', '3', 'ETC'], 'propList': [], 'langCode': 'kr'});

  /// rs121A05 기간 예약 원본 행. resSeqs가 비면 전 회의실.
  Future<List<Map>> reservationRows(String from8, String to8, {List<String> resSeqs = const []}) async {
    final seqs = resSeqs.isNotEmpty ? resSeqs : [for (final r in await resources()) r.resSeq];
    return _rows(await client.call('/schres/rs121A05', {
      'companyInfo': await client.companyInfo(), 'startDate': from8, 'endDate': to8, 'statusType': ['10', '20'], 'resList': [for (final s in seqs) {'resSeq': s}],
      'statusCode': '', 'searchType': '', 'sechType': '', 'menuAuth': 'USER', 'langCode': 'kr',
    }));
  }

  /// rs121A06 예약 등록 — subscribers는 {groupSeq,compSeq,deptSeq,empSeq}(본인 먼저).
  Future<dynamic> reserveRaw({required String resSeq, required String title, required String start, required String end, required String desc, required List<Map<String, String>> subscribers}) async =>
      client.call('/schres/rs121A06', {
        'companyInfo': await client.companyInfo(), 'resSeq': resSeq, 'reqText': title, 'apprYn': 'N', 'alldayYn': 'N', 'startDate': start, 'endDate': end, 'descText': desc,
        'resSubscriberList': subscribers, 'uidList': '', 'repeatType': '10', 'repeatEndDay': '', 'langCode': 'kr',
      });

  Future<dynamic> reservationDetailRaw(String resSeq, int seqNum, String resIdx) async =>
      client.call('/schres/rs121A10', {'companyInfo': await client.companyInfo(), 'resSeq': resSeq, 'seqNum': seqNum, 'resIdx': resIdx, 'langCode': 'kr'});

  /// rs121A12 예약 수정 — 서버가 예약을 다시 발급할 수 있다(응답 seqNum·resIdx가 새 값). 본문 키는 캡처 그대로.
  Future<dynamic> updateReservationRaw(Map<String, Object?> fields) async => client.call('/schres/rs121A12', {'companyInfo': await client.companyInfo(), ...fields, 'uidList': '', 'langCode': 'kr'});

  /// rs121A12 — 원본 상세(cur = rs121A10)의 값은 그대로 두고 제목·시각(·참석자·설명)만 바꾼다. subs가 null이면 기존 참석자 유지.
  Future<dynamic> updateReservationFrom(Map cur, {required String resSeq, required int seqNum, required String resIdx, required String title, required String start, required String end, List<Map<String, String>>? subs, String? desc}) {
    final groupSeq = client.creds().groupSeq;
    String keep(String k, String d) => asStr(cur[k]).isEmpty ? d : asStr(cur[k]);
    return updateReservationRaw({
      'resSeq': resSeq, 'seqNum': seqNum, 'resIdx': resIdx, 'reqText': title, 'apprYn': keep('apprYn', 'N'), 'alldayYn': keep('alldayYn', 'N'), 'startDate': start, 'endDate': end,
      'descText': desc ?? asStr(cur['descText']),
      'resSubscriberList': subs ?? [
        for (final r in ((cur['subscriberList'] as List?) ?? const []).whereType<Map>())
          {'compSeq': asStr(r['compSeq']), 'deptSeq': asStr(r['deptSeq']), 'empSeq': asStr(r['empSeq']), 'groupSeq': asStr(r['groupSeq']).isEmpty ? groupSeq : asStr(r['groupSeq'])},
      ],
      'repeatType': keep('repeatType', '10'), 'repeatEndDay': asStr(cur['repeatEndDay']),
      'repeatByDay': asStr(cur['repeatByDay']), 'createDatePk': asStr(cur['createDate']), 'startDatePk': asStr(cur['startDate']), 'resName': asStr(cur['resName']),
    });
  }

  Future<dynamic> calendarsRaw() async => client.call('/schres/sc111A02', {'companyInfo': await client.companyInfo(), 'calType': '', 'langCode': 'kr'});

  /// sc111A03 기간 일정 원본 행(전체 캘린더).
  Future<List<Map>> eventRowsRange(String from8, String to8) async {
    final cals = await calendars();
    return _rows(await client.call('/schres/sc111A03', {
      'companyInfo': await client.companyInfo(), 'startDate': from8, 'endDate': to8, 'mySchYn': 'N', 'calList': calListFor(cals), 'tcalList': [], 'acalList': [], 'searchEmpSeq': '', 'sortDate': 'Y', 'langCode': 'kr',
    }));
  }

  /// sc111A05 신규 등록. parts는 schPartEmpList 항목(주최 M 먼저), audience는 공개범위(calendarAudience).
  Future<dynamic> createEventRaw({required String title, required String mcalSeq, required String calType, required String start, required String end, required String contents, required List<Map<String, String>> parts, List<Map<String, String>> audience = const []}) async {
    final c = client.creds();
    return client.call('/schres/sc111A05', {
      'companyInfo': await client.companyInfo(), 'schSeq': '', 'schmSeq': '', 'schGbnCode': '10', 'schTitle': title, 'mcalSeq': mcalSeq, 'calType': calType, 'startDate': start, 'endDate': end,
      'gbnCode': eventGbnCode(calType), 'repeatType': '10', 'repeatByDay': '', 'repeatEndDay': '', 'rangeCode': 'N', 'alarm_yn': 'Y', 'schAlarmList': [], 'contents': contents, 'myMemo': '', 'alldayYn': 'N', 'lunarYn': 'N',
      'inviterPartType': 'M', 'schPartEmpList': parts, 'schUserList': audience, 'addressUserList': [], 'resList': [], 'reservedList': [], 'uidList': '', 'placeMapData': '{}', 'otherLinkList': [],
      'groupSeq': c.groupSeq, 'empSeq': c.empSeq, 'videoYn': 'N', 'videoTimeZone': 'Asia/Seoul', 'mailSend': 'N', 'langCode': 'kr',
    });
  }

  /// sc111A05 수정 모드(rangeCode UO) — 바뀌는 것은 itemList 항목만. 나머지 키는 캡처 그대로.
  Future<dynamic> updateEventRaw({required String schSeq, required String schmSeq, required String schGbnCode, required String videoYn, required List<Map<String, Object?>> items}) async {
    final c = client.creds();
    return client.call('/schres/sc111A05', {
      'companyInfo': await client.companyInfo(), 'schSeq': schSeq, 'schmSeq': schmSeq, 'schGbnCode': schGbnCode, 'rangeCode': 'UO', 'repeatType': '10', 'repeatByDay': '', 'repeatEndDay': '',
      'alarm_yn': 'N', 'alarmOnModify': false, 'itemList': items, 'groupSeq': c.groupSeq, 'empSeq': c.empSeq, 'videoYn': videoYn, 'videoTimeZone': 'Asia/Seoul', 'mailSend': 'N', 'langCode': 'kr',
    });
  }

  // ── 근태 ──
  /// 기간 근태 원본 행(getWorkTimeStatusList) — 본인(ERP empCd)만.
  Future<List<Map>> attendancePeriodRows(String from8, String to8) async {
    final s = await client.session();
    return _rows(await client.call('/human/openapi/worktime/status/getWorkTimeStatusList', {'coCd': s.coCd, 'empCdList': [s.empCd], 'startDate': from8, 'endDate': to8}), '');
  }

  Future<Map> attendanceRaw(String workDt) async {
    final s = await client.session();
    final d = await client.call('/human/common/judgeTimeManagement/getTodayComeLeaveInfo', {'empCd': s.empCd, 'coCd': s.coCd, 'workDt': workDt});
    return d is Map ? d : const {};
  }

  // ── 메일 ──
  Future<dynamic> mailboxesRaw() => client.call('/mail/mail000A01', const <String, Object>{});
  Future<dynamic> mailCountsRaw() => client.call('/mail/mail000A03', const <String, Object>{});

  /// 이름(INBOX·DRAFTS…)으로 메일함을 찾아 mail003A01 원본 봉투. 메일함 seq는 계정마다 달라 상수 금지.
  Future<dynamic> mailListRaw(String boxName, {int pageSize = 20}) async => mailListAt(boxName, await mailboxSeq(boxName), pageSize: pageSize);

  Future<int> mailboxSeq(String boxName) async => findMboxSeq(await mailboxesRaw(), boxName) ?? (throw GwException(200, 0, '$boxName 메일함을 찾지 못했습니다'));

  Future<dynamic> mailListAt(String boxName, int seq, {int pageSize = 20, int page = 1}) =>
      client.call('/mail/mail003A01', {'boxName': boxName, 'mainApiCode': 'mail003A01', 'mboxSeq': seq, 'page': page, 'pageSize': pageSize, 'sort': 'rfc822date', 'sortType': 'desc', 'listType': '', 'showType': '', 'seen': false});

  /// mail002A15 읽지 않음으로(받은메일함).
  Future<dynamic> mailMarkUnseen(String muid) => client.call('/mail/mail002A15', {'mbox': 'INBOX', 'type': 'unseen', 'uids': muid});

  /// mail002A05 휴지통으로(uids 콤마 구분).
  Future<dynamic> mailDelete(String uids) => client.call('/mail/mail002A05', {'boxName': '', 'mailKey': '', 'uids': uids});

  /// mail014A01 초안 모드 — 초안 본문·헤더·첨부 목록(mailInfo)과 새 작성 세션.
  Future<Map> draftInit(String muid) async {
    final d = await client.call('/mail/mail014A01', {'domainSeq': '', 'fromFlag': true, 'mailKind': 'draft', 'mailTo': '(Unknown)', 'mbox': 'DRAFTS', 'readType': '', 'uid': muid, 'viewFlag': 'noRead'});
    if (d is! Map) throw GwException(200, 0, '초안을 열지 못했습니다');
    return d;
  }

  /// mail002A07 발송한 초안 원본 삭제.
  Future<dynamic> draftDelete(int muid, String mailKey) => client.call('/mail/mail002A07', {'beforeMUID': muid, 'mailKey': mailKey});

  /// authKeyMap(메일 첨부 권한) — 키 순서 email·empSeq·muid(캡처 그대로).
  Future<String> mailAuthKey(String muid) async => jsonEncode({'email': (await client.session()).email, 'empSeq': client.creds().empSeq, 'muid': muid});

  /// mail014A08 첨부 정보(fileId·서버 파일명). condition은 초안 발송 때만 '99'(캡처 그대로).
  Future<Map> mailAttachInfo(String authKey, String fileSn, {bool forDraft = false}) async {
    final d = await client.callForm('/mail/mail014A08', {'moduleGbn': 'MAIL', 'authKeyMap': authKey, 'fileSn': fileSn, if (forDraft) 'condition': '99'});
    final f = _rows(d, 'list').firstOrNull;
    if (f == null) throw GwException(200, 0, '첨부 정보를 받지 못했습니다');
    return f;
  }

  /// ecm001A03 첨부 파일 바이트(mail014A08의 fileId).
  Future<List<int>> mailAttachBytes(String authKey, String fileId) => client.formBytes('/ecm/ecm001A03', {'moduleGbn': 'MAIL', 'authKeyMap': authKey, 'fileSn': fileId, 'condition': '99'});

  /// mail014A06 첨부 업로드(한 요청에 file[] 여러 개) → 업로드된 항목(list).
  Future<List<Map>> mailUpload(List<(String name, List<int> bytes)> files) async =>
      _rows(await client.callMultipartFiles('/mail/mail014A06', [for (final (n, b) in files) http.MultipartFile.fromBytes('file[]', b, filename: n)]), 'list');

  /// mail002A01 원본 — ⚠️ 읽음 처리된다.
  Future<Map> mailReadRaw(String muid) async {
    final d = await client.call('/mail/mail002A01', {'uid': muid});
    return d is Map ? d : const {};
  }

  /// mail014A01 작성 폼(서명·세션키·그룹메일 옵션).
  Future<Map> composeInit() async {
    final d = await client.call('/mail/mail014A01', {'mainApiCode': 'mail014A01', 'mailKind': 'plain'});
    if (d is! Map) throw GwException(200, 0, '메일 작성 폼을 열지 못했습니다');
    return d;
  }

  // ── 결재 ──
  Future<Map> approvalCountsRaw() async {
    final s = await client.session();
    final c = client.creds();
    final d = await client.call('/eap/api/getMenuCountInfo', {
      'deptSeq': s.deptSeq, 'userSe': 'USER|AT', 'compSeq': s.compSeq, 'bizSeq': s.compSeq, 'empSeq': c.empSeq, 'groupSeq': c.groupSeq, 'menuType': '', 'pageCode': 'EapSide',
    });
    return d is Map ? d : const {};
  }

  /// eap111A04 원본 — 열람 처리 없음(setReadYn N).
  Future<Map> approvalDetailRaw(String docId, String formId) async {
    final d = await client.call('/eap/eap111A04', {
      'doc_id': docId, 'form_id': formId, 'bindType': 'V', 'p_doc_id': 0, 'doc_auth': '0', 'spDocId': '', 'setReadYn': 'N', 'commentReqYn': 'N', 'pageCode': 'UBA1100', 'docToken': '',
    });
    return d is Map ? d : const {};
  }

  /// 함별 목록(eap107A04 상신·eap107A06 임시보관·eap105A04 그 외) — 본문은 캡처 그대로, 응답 봉투(list·map)째.
  Future<Map> approvalListRaw({required String path, required String boxId, required String menuNo, required String period, required String from8, required String to8, required int page, required int pageSize}) async {
    final d = await client.call(path, {
      'docContentsData': {}, 'eaBoxId': boxId, 'fDocSts': [], 'item': {}, 'menuNo': menuNo, 'nMenuID': menuNo, 'page': '$page', 'pageCode': '', 'pageSize': '$pageSize', 'periodPicker': period,
      'sFormId': ['0'], 'sfrDt': from8, 'sortField': period, 'sortType': 'DESC', 'stoDt': to8, 'upperMenuNo': boxId, 'useElasticSearch': true, 'useElasticSearch_new': true,
    });
    return d is Map ? d : const {};
  }

  /// 개인결재라인 목록(eap102A02, 본문 {}).
  Future<List<Map>> approvalLinesRaw() async => _rows(await client.call('/eap/eap102A02', const <String, Object>{}), '');

  /// 개인결재라인 결재자(eap102A05 aaData).
  Future<List<Map>> approvalLineMembersRaw(String lineId) async => _rows(await client.call('/eap/eap102A05', {'lineId': lineId, 'line_id': lineId}), 'aaData');

  /// 개인결재라인 저장(eap102A10) — 신규만(line_id 0, 캡처).
  Future<Map> saveApprovalLineRaw({required int formId, required String lineName, required String procId, required List<Map> detail}) async {
    final d = await client.call('/eap/eap102A10', {'detailLine': detail, 'formList': [formId], 'form_id': formId, 'line_id': 0, 'line_kind': '10', 'line_nm': lineName, 'proc_id': procId});
    return d is Map ? d : const {};
  }

  /// 개인결재라인 삭제(eap102A09) — list 행(_row) 그대로.
  Future<Map> deleteApprovalLineRaw(Map row) async {
    final d = await client.call('/eap/eap102A09', {'lineIdList': [row]});
    return d is Map ? d : const {};
  }

  // ── 상신·취소·임시 삭제(캡처 submit_approval·cancel_approval·delete_temp_approval 본문 그대로) ──
  /// 근태 HP 신청 검증(0hr00011, 응답 없음 — 실패는 resultCode로 던진다).
  Future<void> hpValidateRaw(Map<String, Object?> hp) async => client.call('/human/attendapplication/0hr00011', hp);

  /// 근태 HP 신청 생성(create) → appSq·appDt. ⚠️ 이 뒤로는 HP 신청 레코드가 남는다.
  Future<Map> hpCreateRaw({required Map<String, Object?> hp, required String empCd, required String lineId, required String title}) async {
    final d = await client.call('/human/attendapplication/create', {
      'appDt': '', 'appEmpCd': empCd, 'applicationList': hp['applicationList'], 'approLineId': lineId, 'approState': '', 'calLinkKey': '', 'coCd': '', 'deptCd': '',
      'employeeList': hp['employeeList'], 'fileGroup': 0, 'linkKey': '', 'titleDc': title, 'version': 'v2',
    });
    return d is Map ? d : const {};
  }

  /// eap110A03 작성 화면 정보(결재선 병합 kyuljaeResult·수신참조 m_Refer·form_info·userDeptInfo).
  Future<Map> approvalDraftInfoRaw({required String lineId, required String approkey, required String formId}) async {
    final d = await client.call('/eap/eap110A03', {'appLineId': lineId, 'approkey': approkey, 'docID': 0, 'docType': '', 'doc_auth': 0, 'draftTp': '', 'formID': formId, 'pageCode': 'UBAP001', 'reDraft': ''});
    return d is Map ? d : const {};
  }

  /// HP interlock 등록 3콜: GetLinkKey → saveAttendApplicationLinkKey → SetEnageGroup. 돌려주는 값은 linkKey.
  Future<String> hpInterlockRaw({required String approkey, required String coCd, required String menuCode, required Map created, required String title, required String formDTp, required String formId}) async {
    final k = await client.call('/system/apiUtilEap/GetLinkKey', {'approKey': approkey, 'coCd': coCd, 'menuCode': menuCode, 'vPCoCd': coCd});
    final linkKey = asStr(k is Map ? k['linkKey'] : null);
    if (linkKey.isEmpty) throw GwException(200, 0, '근태 연동 키(linkKey)를 받지 못했습니다');
    await client.call('/personal/${menuCode.toLowerCase()}/saveAttendApplicationLinkKey', {'appDt': created['appDt'], 'appSq': created['appSq'], 'coCd': coCd, 'linkKey': linkKey});
    await client.call('/system/apiUtilEap/SetEnageGroup', {
      'approKey': approkey, 'coCd': coCd, 'contents': '', 'contentsApi': '/human/attendapplication/interlock/getInterlockFormContents', 'docTitle': title, 'dummy1': '', 'formDTp': formDTp,
      'formId': formId, 'formNm': title, 'link': '', 'linkKey': linkKey, 'statusApi': '/human/attendapplication/interlock/setInterlockSync', 'vPCoCd': coCd,
    });
    return linkKey;
  }

  /// eap110A06 상신 → resultData(result = 새 docId).
  Future<Map> submitApprovalRaw(Map<String, Object?> paramItem) async {
    final d = await client.call('/eap/eap110A06', {'pageCode': 'UBAP001', 'paramItem': paramItem});
    return d is Map ? d : const {};
  }

  /// eap110A98 문서 상태(doc_sts·기안자 user_id).
  Future<Map> approvalStateRaw(String docId) async {
    final d = await client.call('/eap/eap110A98', {'docId': docId, 'pageCode': 'UBAP002'});
    return d is Map ? d : const {};
  }

  /// eap110A18 상신취소.
  Future<Map> withdrawApprovalRaw(String docId) async {
    final d = await client.call('/eap/eap110A18', {'docID': docId, 'pageCode': 'UBAP002'});
    return d is Map ? d : const {};
  }

  /// eap110A19 임시보관 문서 삭제.
  Future<Map> purgeApprovalRaw(String docId) async {
    final d = await client.call('/eap/eap110A19', {'docID': docId, 'pageCode': 'UBAP001'});
    return d is Map ? d : const {};
  }

  /// eap107A25 임시보관 삭제(SSE GET, 콤마 docId). `data:` 줄의 JSON 봉투 중 마지막 것의 resultData.
  Future<Map> deleteTempApprovalsRaw(List<String> docIds) async {
    final text = await client.getText('/eap/sse/eap107A25?docIdList=${docIds.join(',')}');
    Map? env;
    for (final line in const LineSplitter().convert(text)) {
      if (!line.startsWith('data:')) continue;
      try {
        final j = jsonDecode(line.substring(5));
        if (j is Map) env = j;
      } on FormatException {
        continue; // 'data: complete' 같은 표시 줄
      }
    }
    if (env == null) throw GwException(200, -1, '임시보관 삭제 응답을 읽지 못했습니다');
    final code = asInt(env['resultCode'], -1);
    if (code != 0 && code != 200) throw GwException(200, code, asStr(env['resultMsg']).isEmpty ? '임시보관 삭제에 실패했습니다 (resultCode $code)' : asStr(env['resultMsg']));
    return env['resultData'] is Map ? env['resultData'] as Map : const {};
  }

  /// 결재 첨부 바이트(ecm001A03, moduleGbn BOARD + fileIds 한 개 — 캡처 그대로)와 서버 파일명.
  Future<(List<int>, String)> approvalAttachFile(String fileId) => client.formFile('/ecm/ecm001A03', {'moduleGbn': 'BOARD', 'authKeyMap': jsonEncode({'fileIds': fileId})});

  /// 게시글 첨부 권한 키 — 키 순서·cat_seq_no 'U'·빈 reply/survey는 캡처 그대로.
  String _noticeAuth(String artSeqNo, String uid) =>
      jsonEncode({'art_seq_no': artSeqNo, 'cat_seq_no': 'U', 'empSeq': client.creds().empSeq, 'fileIds': uid, 'reply_seq_no': '', 'survey_no': ''});

  /// 게시글 첨부 목록(ecm001A04 list).
  Future<List<Map>> noticeAttachmentsRaw(String artSeqNo, String uid) async =>
      _rows(await client.callForm('/ecm/ecm001A04', {'moduleGbn': 'BOARD', 'authKeyMap': _noticeAuth(artSeqNo, uid), 'fileSn': '0', 'condition': '99'}), 'list');

  /// 게시글 첨부 바이트(ecm001A03, fileSn = 0-base 인덱스)와 서버 파일명.
  Future<(List<int>, String)> noticeAttachFile(String artSeqNo, String uid, int fileSn) =>
      client.formFile('/ecm/ecm001A03', {'moduleGbn': 'BOARD', 'authKeyMap': _noticeAuth(artSeqNo, uid), 'fileSn': '$fileSn', 'condition': '99'});

  // ── 게시판·검색 ──
  /// 전 게시판 공지·새 글. field: title/content/author, 그 외 통합검색. 날짜는 YYYY-MM-DD.
  Future<Map> noticeListRaw({int page = 1, int pageSize = 20, String search = '', String field = '', String start = '', String end = ''}) async {
    String on(String f) => field == f ? search : '';
    final d = await client.call('/board/APIHandler/ViewBoardNewAndNoticeArtList', {
      'adminPage': 'N', 'searchAuthType': 'U', 'searchTotal': const {'title', 'content', 'author'}.contains(field) ? '' : search, 'searchTitle': on('title'), 'searchNick': on('author'), 'searchDesc': on('content'),
      'searchBoard': '', 'searchRemarkNo': '', 'searchEtcValue': '', 'searchStartDate': start, 'searchEndDate': end, 'searchStartTerm': '', 'searchEndTerm': '', 'eventStatus': '', 'reserveStatus': '',
      'counselingOk': '', 'searchMailFrom': '', 'sort': 'write_date', 'project_id': null, 'page': page, 'pageSize': pageSize, 'sortType': 'desc', 'menuCode': 'UFA', 'pageCode': 'UFA1000', 'moduleCode': 'UF',
      'noticeYn': 'Y', 'apiName': 'ViewBoardNewAndNoticeArtList', 'use_list_art_content': 'Y',
    });
    return d is Map ? d : const {};
  }

  /// ViewPost 원본 — ⚠️ 조회수가 오른다.
  Future<Map> noticeRaw(String artSeqNo) async {
    final d = await client.call('/board/APIHandler/ViewPost', {
      'art_seq_no': artSeqNo, 'adminPage': 'N', 'externalYn': 'N', 'menuCode': 'UFA', 'pageCode': 'UFA1000', 'moduleCode': 'UF', 'presentPassword': '', 'isPrint': 'N', 'searchParams': null,
    });
    return d is Map ? d : const {};
  }

  /// gw018A02 통합검색 한 모듈(boardType 0 메일·6 결재·9 게시판·3 일정·13 자원·10 파일).
  Future<Map> searchRaw(String boardType, String query, {String from = '', String to = '', int limit = 10}) async {
    final d = await client.call('/gw/APIHandler/gw018A02', {
      'header': {},
      'body': {
        'tsearchKeyword': query, 'tsearchSubKeyword': '', 'boardType': boardType, 'fromDate': from, 'toDate': to, 'dateDiv': '', 'detailSearchYn': 'N', 'selectDiv': 'S', 'orderDiv': 'B',
        'syncTime': 'N', 'pageIndex': 1, 'hrSearchYn': 'N', 'hrEmpSeq': '', 'pageSize': limit, 'webMobileDiv': 'W',
      },
    });
    return d is Map ? d : const {};
  }
}
