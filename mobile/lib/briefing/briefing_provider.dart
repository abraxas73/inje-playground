import 'dart:async';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../api/client.dart';
import '../gw/gw_api.dart';
import '../gw/gw_models.dart';
import '../gw/gw_org_absences.dart';
import '../gw/gw_creds.dart';
import 'summary_provider.dart' show briefingClockProvider;
import 'briefing_model.dart';
import 'confluence_briefing.dart';
import 'sharepoint_briefing.dart';
import 'jira_briefing.dart';
import 'dooray_briefing.dart';
import '../dooray/calendar_session.dart';
import '../app/app_front.dart';

/// 홈 브리핑 수집 — 소스별로 독립(try/catch)·병렬. 실패한 소스는 errors[소스]에만 남고 값은 null이라 나머지 섹션은 그려진다.
/// Teams는 서버 라우트(/api/teams/mentions); 400·401·403·409는 "미연결"로 본다(오류 아님).
final briefingProvider = AsyncNotifierProvider<BriefingNotifier, BriefingData>(BriefingNotifier.new);

class BriefingNotifier extends AsyncNotifier<BriefingData> {
  String? _name;
  Future<BriefingData>? _inflight;

  @override
  Future<BriefingData> build() async {
    ref.watch(doorayCalendarTransportProvider);
    final f = _load();
    _inflight = f;
    try {
      return await f;
    } finally {
      if (identical(_inflight, f)) _inflight = null;
    }
  }

  /// 홈 탭을 다시 누르거나 당겨서 새로고침. 첫 로딩이 진행 중이면 이름만 반영하고 그 결과를 기다린다(중복 수집 없음).
  /// 아니면 invalidateSelf — 이전 데이터는 isRefreshing 상태로 유지되고 notifier 인스턴스(_name)는 보존된다(Riverpod 3.4).
  Future<void> refresh({String? name}) async {
    if (name != null) _name = name;
    final f = _inflight;
    if (f != null) {
      await f;
      return;
    }
    ref.invalidateSelf();
    await future;
  }

  Future<BriefingData> _load() async {
    await ref.read(gwProvider.future); // 크레덴셜 로딩이 끝나야 gwApiProvider가 결정된다
    final api = ref.read(gwApiProvider);
    final d = BriefingData(now: ref.read(briefingClockProvider)(), empSeq: api?.client.creds().empSeq ?? '');
    Future<void> src(String key, Future<void> Function() f) async {
      try {
        await f();
      } catch (e) {
        d.errors[key] = '$e';
      }
    }
    final calendarClient = ref.read(doorayCalendarTransportProvider);
    Map<String, dynamic>? localCalendar;
    Map<String, dynamic>? localMail;
    String? localCalendarError;
    final doorayDate = d.now.toUtc().add(const Duration(hours: 9)).toIso8601String().substring(0, 10);
    await Future.wait([
      if (calendarClient != null) src('dooray_calendar', () async {
        try { localCalendar = await calendarClient.read(doorayDate); }
        catch (_) { localCalendarError = 'Dooray 일정을 새로고침하거나 다시 로그인해 주세요.'; }
      }),
      if (calendarClient != null) src('dooray_mail', () async {
        localMail = await calendarClient.read(doorayDate, unreadMail: true);
      }),
      if (api != null) ...[
        src('calendars', () async => d.cals = await api.calendars()),
        src('today', () async => d.today = await api.events(d.now)),
        src('tomorrow', () async => d.tomorrow = await api.events(d.now.add(const Duration(days: 1)))),
        src('approvals', () async => d.approvals = await api.pendingApprovals()),
        src('inbox', () async => d.inbox = await api.inbox()),
        src('notices', () async => d.notices = await api.notices(pageSize: 3)),
        src('absences', () async => d.orgAbsences = await api.organizationAbsences()),
        src('attendance', () async => d.attendance = await api.attendanceToday()),
        src('talks', () async => d.talks = await api.talkAlerts(pageSize: 10)),
      ],
      src('jira', () async {
        try {
          d.jira = JiraBriefing.parse(await ref.read(apiClientProvider).getJson('/api/jira/issues', query: {'scope': 'open'}));
        } on ApiException catch (e) {
          if (e.status == 409) {
            d.jira = const JiraBriefing(connected: false, reconnect: true);
          } else {
            rethrow;
          }
        }
      }),
      src('confluence', () async {
        try {
          d.confluence = ConfluenceBriefing.parse(await ref.read(apiClientProvider).getJson('/api/confluence/feed', query: {'kind': 'mentions', 'limit': '10'}));
        } on ApiException catch (e) {
          // 미연결(400)·권한 추가 필요(409)·기능 준비 중(503)·페이지 권한 없음(401·403)·구 서버(404)는 오류가 아니라 "표시 안 함"
          if (const {400, 401, 403, 404, 409, 503}.contains(e.status)) {
            d.confluence = null;
          } else {
            rethrow;
          }
        }
      }),
      src('sharepoint', () async {
        try {
          d.sharepoint = SharepointBriefing.parse(await ref.read(apiClientProvider).getJson('/api/sharepoint/feed', query: {'kind': 'used', 'limit': '10'}));
        } on ApiException catch (e) {
          // 미연결(400)·토큰 만료(409)·설정 누락(500)·페이지 권한 없음(401·403)·구 서버(404)는 오류가 아니라 "표시 안 함"
          if (const {400, 401, 403, 404, 409, 500}.contains(e.status)) {
            d.sharepoint = null;
          } else {
            rethrow;
          }
        }
      }),
      src('teams', () async {
        try {
          d.mentions = TeamsMentions.parse(await ref.read(apiClientProvider).getJson('/api/teams/mentions', query: {'days': '2'}));
        } on ApiException catch (e) {
          // 400 not_connected · 409 reconnect(토큰 만료)만 "Microsoft 미연결". 401·403(앱 세션·페이지 권한)은 연결 문제가 아니라 표시만 안 한다
          if (e.status == 400 || e.status == 409) {
            d.mentions = const TeamsMentions(connected: false, items: []);
          } else if (e.status == 401 || e.status == 403) {
            d.mentions = null;
          } else {
            rethrow;
          }
        }
      }),
    ]);
    if (calendarClient != null && identical(ref.read(doorayCalendarTransportProvider), calendarClient)) {
      final local = DoorayBriefing.parse({'connected': true, 'events': localCalendar ?? {'items': []}, 'mail': localMail ?? {'items': []}});
      d.dooray = DoorayBriefing(connected: true, events: local.events, eventsError: localCalendarError,
        mail: local.mail);
    }
    d.name = _name ?? ''; // 로딩 중 refresh(name:)로 들어온 이름도 반영
    return d;
  }
}

/// 전체 토글을 켰을 때만 회사 명부를 조회한다. 연결 계정 변경·토글 해제 시 캐시를 버린다.
final companyAbsencesProvider = FutureProvider.autoDispose<GwOrgAbsences>((ref) async {
  await ref.watch(gwProvider.future);
  final api = ref.watch(gwApiProvider);
  if (api == null) throw StateError('아마란스 연결이 필요합니다');
  return api.organizationAbsences(allCompany: true);
});

/// Teams 답장 대기만 2분마다 다시 읽는다(홈 브리핑 전체·Claude 요약은 다시 하지 않음) — Teams에서 답하거나 상대가 맞장구만 쳐도
/// 홈 위젯에 곧 반영되게. 브리핑을 새로 수집하면 그 값을 쓰도록 비운다(null = 브리핑 값 사용).
final teamsMentionsLiveProvider = NotifierProvider<TeamsMentionsLive, TeamsMentions?>(TeamsMentionsLive.new);

class TeamsMentionsLive extends Notifier<TeamsMentions?> {
  static const every = Duration(minutes: 2);
  @override
  TeamsMentions? build() {
    ref.listen(briefingProvider, (_, _) => state = null);
    final t = Timer.periodic(every, (_) { if (appInFront()) poll(); });
    ref.onDispose(t.cancel);
    return null;
  }

  Future<void> poll() async {
    try {
      final m = TeamsMentions.parse(await ref.read(apiClientProvider).getJson('/api/teams/mentions', query: {'days': '2'}));
      if (ref.mounted) state = m;
    } catch (_) {
      // 잠깐의 실패는 무시 — 브리핑 값(또는 직전 값)을 그대로 보여 준다
    }
  }
}

/// 미결 결재만 2분마다 다시 읽는다 — 아마란스·결재 화면에서 처리한 건이 홈 위젯에 남지 않게(Teams 답장 대기와 같은 방식).
/// 브리핑을 새로 수집하면 그 값을 쓰도록 비운다(null = 브리핑 값 사용).
final approvalsLiveProvider = NotifierProvider<ApprovalsLive, (int, List<PendingApproval>)?>(ApprovalsLive.new);

class ApprovalsLive extends Notifier<(int, List<PendingApproval>)?> {
  static const every = Duration(minutes: 2);
  @override
  (int, List<PendingApproval>)? build() {
    ref.listen(briefingProvider, (_, _) => state = null);
    final t = Timer.periodic(every, (_) => poll());
    ref.onDispose(t.cancel);
    return null;
  }

  Future<void> poll() async {
    final api = ref.read(gwApiProvider);
    if (api == null) return;
    try {
      final a = await api.pendingApprovals();
      if (ref.mounted) state = a;
    } catch (_) {
      // 잠깐의 실패는 무시 — 브리핑 값(또는 직전 값)을 그대로 보여 준다
    }
  }
}
