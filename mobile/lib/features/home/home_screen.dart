import '../../app/service_card_grid.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../app/brand.dart';
import '../../app/router.dart' show homeBranch, tabTapProvider;
import '../../app/theme.dart';
import '../../auth/session.dart';
import '../../briefing/briefing_model.dart';
import '../../briefing/briefing_provider.dart';
import '../../briefing/briefing_sections.dart';
import '../../briefing/live_activity.dart';
import '../../briefing/summary_provider.dart';
import '../../teams/teams_chat_panel.dart';
import '../../gw/gw_creds.dart';
import '../../gw/gw_api.dart' show gwApiProvider;
import '../../gw/gw_attend_range.dart' show AttendPreset, AttendScope, attendRangeProvider, attendScopeDeptsProvider;
import '../../gw/gw_org_absences.dart' show GwOrgAbsences;
import '../../gw/gw_models.dart' show MailItem, myEvents;
import '../../gw/mail_detail_screen.dart';
import '../../gw/gw_notices_card.dart';
import '../../messenger/messenger_chat_screen.dart' show MessengerDashboardCard, MessengerPanel;
import '../../messenger/messenger_enabled.dart';
import '../../more/catalog.dart';
import '../../more/service_grid.dart';
import '../../todo/todo_migration.dart';
import '../../todo/todo_screens.dart';
import '../../release/desktop_updater.dart' show desktopUpdaterProvider;
import '../../release/release_provider.dart';
import 'greeting.dart';
import 'quotes.dart';
import 'tips.dart';
import 'home_card_layout.dart';
import 'home_dashboard.dart';
import 'dashboard_view.dart';
import '../../notifications/gw_alerts_card.dart';
import 'dashboard_templates.dart';
import 'pinned_widgets.dart';
import 'dashboard_style.dart';
import '../../app/platform.dart';
import '../../app/app_front.dart';

/// 홈 = 오늘의 브리핑. 인사말 → 오늘의 한 줄(격언) → 데일리 브리핑(Claude, 없으면 숨김) → 지금 필요한 것 → 일정 → 팀원 부재 → 결재 → 메일 → Teams → 공지 → 바로 가기·사내 서비스.
/// 수집은 홈을 열 때·홈 탭을 다시 누를 때·당겨서 새로고침. 브리핑은 매일 한국 시간 07:00 및 수동 요청 때 다시 만든다.
class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key, this.now, this.autoRefreshEvery = const Duration(minutes: 5)});
  /// 위젯·'지금 필요한 것' 데이터를 조용히 다시 모으는 주기(Claude 요약은 부르지 않음). null이면 끔(테스트).
  final Duration? autoRefreshEvery;
  final DateTime? now; // 테스트에서 고정
  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends ConsumerState<HomeScreen> with WidgetsBindingObserver {
  int _summaryRequests = 0;
  bool get _summaryBusy => _summaryRequests > 0;
  bool _manualBusy = false;
  bool _allAbsences = false;
  bool _weekAbsences = false; // 부재 위젯 '이번주'(월~금 근태)
  bool _editing = false; // 데스크톱 대시보드 편집 모드
  Offset _toolbarOffset = Offset.zero; // 떠 있는 위젯 툴바를 끌어 옮긴 만큼(기본 위치=하단 가운데 기준)
  Timer? _dailyTimer;
  Timer? _autoTimer;
  late String _period;

  DateTime get _now => ref.read(briefingClockProvider)();

  void _scheduleDaily() {
    _dailyTimer?.cancel();
    _dailyTimer = Timer(untilNextBriefing(_now), _checkDay);
  }

  /// 5분마다 홈 데이터만 다시 모은다 — 아마란스·Teams에서 처리한 것이 위젯에 남지 않게. 같은 오전·오후 구간이면 Claude 요약은 기존 문장 그대로.
  void _scheduleAuto() {
    _autoTimer?.cancel();
    final every = widget.autoRefreshEvery;
    if (every == null) return;
    _autoTimer = Timer.periodic(every, (_) {
      if (mounted && !_manualBusy && appInFront()) _refresh();
    });
  }

  void _checkDay() {
    if (!mounted) return;
    final period = briefingPeriod(_now);
    if (_period != period) {
      _period = period;
      _refresh();
    }
    _scheduleDaily();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkDay();
      if (_autoTimer == null) {
        _scheduleAuto();
        _refresh(); // 백그라운드에 있던 동안 바뀐 것 반영
      }
      ref.invalidate(releaseProvider); // 며칠 떠 있는 앱도 돌아올 때 새 버전을 다시 확인한다
    } else if (state == AppLifecycleState.paused) {
      _dailyTimer?.cancel();
      _autoTimer?.cancel();
      _autoTimer = null;
    }
  }

  @override
  void dispose() {
    _dailyTimer?.cancel();
    _autoTimer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _forceSummary() async {
    if (_manualBusy || _summaryBusy) return;
    setState(() => _manualBusy = true);
    try {
      await _refresh();
      if (!mounted) return;
      final data = await ref.read(briefingProvider.future);
      if (!mounted) return;
      await _summary(data, force: true);
    } finally {
      if (mounted) setState(() => _manualBusy = false);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _period = briefingPeriod(_now);
    _scheduleDaily();
    _scheduleAuto();
    // 첫 수집에 인사말 이름을 실어 보낸다 — 진행 중인 build()와 합쳐져 추가 수집은 없다(BriefingNotifier.refresh).
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _refresh();
      // 어제 '오늘'에 남은 할 일 — KST 하루 한 번 이월·연기·취소를 묻는다(JARVIS 홈과 같음)
      final s = ref.read(sessionProvider).asData?.value;
      if (s != null && canUsePage(s, todoEntry)) maybeShowTodoMigration(context, ref);
    });
  }

  Future<void> _refresh() async {
    if (_allAbsences) ref.invalidate(companyAbsencesProvider);
    await ref.read(briefingProvider.notifier).refresh(name: ref.read(sessionProvider).asData?.value?.name);
    if (!mounted) return;
    final data = ref.read(briefingProvider).value;
    // 07:00 이전에 시작된 수집에 합류했다면 새 날짜의 업무 데이터로 다시 수집한다.
    if (data != null && briefingPeriod(data.now) != briefingPeriod(_now)) {
      await ref.read(briefingProvider.notifier).refresh();
    }
  }

  /// 아마란스 또는 Jira가 연결된 경우 실제 업무 데이터로 오늘의 한 마디를 만든다.
  Future<void> _summary(BriefingData d, {bool force = false}) async {
    if (briefingPeriod(d.now) != briefingPeriod(_now)) return;
    if (ref.read(gwProvider).value?.status != GwStatus.connected && d.jira?.connected != true) return;
    final name = ref.read(sessionProvider).asData?.value?.name;
    if (name != null && name.isNotEmpty) d.name = name; // 첫 수집 때 세션이 아직 없었어도 payload에는 이름을 싣는다
    setState(() => _summaryRequests++);
    try {
      final ok = await ref.read(summaryProvider.notifier).ensure(d, force: force);
      if (force && mounted && !ok) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
          content: Text(ref.read(summaryProvider.notifier).failureMessage),
          duration: const Duration(seconds: 8),
        ));
      }
    } finally {
      if (mounted) setState(() => _summaryRequests--);
    }
  }

  /// 팀원 부재 위젯 — 지금 부재(조직도 태그) 또는 '이번주' 근태. 기본 범위는 내 센터(센터를 못 찾으면 팀), 전체 칩이면 회사 전체.
  Widget _absenceSection(BriefingData data, AsyncValue<GwOrgAbsences>? company) {
    // 조직도에서 센터를 못 찾으면 팀으로(전체로 넓히지 않는다)
    final center = data.orgAbsences?.isCenter == true && (ref.watch(attendScopeDeptsProvider).value?.containsKey(AttendScope.center) ?? true);
    final scope = _allAbsences ? AttendScope.all : center ? AttendScope.center : AttendScope.team;
    final week = _weekAbsences ? ref.watch(attendRangeProvider((AttendPreset.thisWeek, scope))) : null;
    final who = switch (scope) { AttendScope.all => '회사 전체', AttendScope.center => '센터원', _ => '팀원' };
    return AbsenceSection(
      absences: _allAbsences ? orgAbsencesList(company?.asData?.value) : teamAbsences(data),
      title: _weekAbsences ? '$who 이번주 근태' : '$who 부재',
      allCompany: _allAbsences,
      weekMode: _weekAbsences,
      week: week?.value,
      loading: week != null ? week.isLoading && !week.hasValue : _allAbsences && company?.isLoading == true,
      failed: week != null ? week.hasError && !week.hasValue : _allAbsences ? company?.hasError == true : data.errors.containsKey('absences'),
      onToggle: (value) => setState(() => _allAbsences = value),
      onWeek: (value) => setState(() => _weekAbsences = value),
      onRetry: week != null ? () => ref.invalidate(attendRangeProvider((AttendPreset.thisWeek, scope))) : _allAbsences ? () => ref.invalidate(companyAbsencesProvider) : _refresh,
    );
  }

  @override
  Widget build(BuildContext context) {
    final session = ref.watch(sessionProvider).asData?.value;
    final t = widget.now ?? DateTime.now();
    final g = greetingFor(t, name: session?.name);
    final q = dailyQuote(t);
    final theme = Theme.of(context);
    final gw = ref.watch(gwProvider).value;
    final briefing = ref.watch(briefingProvider);
    final data = briefing.value;
    final dooray = session?.isAdmin == true || session?.permissions['dooray'] != false ? data?.dooray : null;
    final company = _allAbsences ? ref.watch(companyAbsencesProvider) : null;
    final summary = ref.watch(summaryProvider).value;
    ref.listen(tabTapProvider, (_, t) { if (t.branch == homeBranch) _refresh(); }); // 홈 탭을 눌렀을 때만(다른 브랜치 전환은 무시)
    ref.listen(briefingProvider, (prev, next) {
      final d = next.value;
      if (d == null || d == prev?.value) return;
      // 새로 수집될 때마다 잠금 화면 라이브 액티비티·Android 상시 알림도 갱신(부가 기능 — 실패는 무시)
      if (liveActivitySupported) syncLiveActivity(d, foreground: true).catchError((_) {});
      if (!_manualBusy) _summary(d);
    });
    Future<void> open(String route) async {
      await context.push(route);
      // 어느 화면에서 돌아오든 홈 데이터(위젯·'지금 필요한 것')를 다시 모은다 — 메일을 읽고·결재를 처리하고 오면 바로 빠지게.
      // Claude 요약은 다시 만들지 않는다(같은 오전·오후 구간이면 ensure가 기존 문장을 쓴다).
      if (mounted) await _refresh();
    }
    // 메일 한 통은 바로 상세로 — 본문을 열면 아마란스가 읽음 처리하므로 돌아오면 다시 불러온다
    Future<void> openMail(MailItem m) async {
      final api = ref.read(gwApiProvider);
      if (api == null) return open('/gw/mail');
      // 데스크톱은 Always On 창(다른 탭·화면 위)에서도 누를 수 있어 보이는 맨 위 내비게이터로 연다
      await Navigator.of(context, rootNavigator: pinnedWidgetsSupported).push<bool>(MaterialPageRoute(builder: (_) => MailDetailScreen(api: api, item: m)));
      if (mounted) await _refresh();
    }

    // 데스크톱(macOS·Windows): 홈을 위젯 대시보드로. 모바일은 아래 기존 세로 브리핑 그대로.
    // 앱 타깃 기준(테스트는 기본 android라 모바일 경로)으로 가른다 — Platform.isMacOS는 테스트 호스트라 부정확.
    if (isDesktopPlatform) {
      final sections = <String, DashboardWidgetDef>{};
      void add(String id, String title, Widget child, {int w = 12, int h = 6, bool fill = false}) => sections[id] = DashboardWidgetDef(title, child, defaultW: w, defaultH: h, fill: fill);
      final canConfluence = session?.isAdmin == true || session?.permissions['confluence'] != false;
      final canSharepoint = session?.isAdmin == true || session?.permissions['sharepoint'] != false;
      add('greeting', '인사 · 오늘의 한 줄', HomeGreetingCard(title: g.title, subtitle: g.subtitle, quote: q), w: 24, h: 4);
      add('briefing', '데일리 브리핑', BriefingCard(
        summary: summary == null ? null : SummaryText(text: summary.text, at: summary.at),
        busy: _summaryBusy || _manualBusy,
        onRefresh: gw?.status == GwStatus.connected || data?.jira?.connected == true || dooray?.connected == true ? _forceSummary : null,
        onClockIn: data != null && clockInPending(data.attendance, data.now) ? () => open('/gw/attendance') : null,
        jira: data != null && !data.errors.containsKey('jira') && (session?.isAdmin == true || session?.permissions['jira'] != false) ? data.jira : null,
        dooray: dooray,
        onDoorayMore: () => open('/dooray/calendar'),
        onDoorayRetry: _refresh,
        onJiraMore: () => open('/web?path=${Uri.encodeComponent('/jira')}'),
        onJiraIssue: (key) => open('/web?path=${Uri.encodeComponent('/jira/$key')}'),
        onGwConnect: gw != null && gw.status != GwStatus.connected ? () => context.push('/gw/connect') : null,
        gwRelogin: gw?.status == GwStatus.needsRelogin,
      ), w: 16, h: 8);
      // 위젯은 "항상" 제공한다 — 내용이 있으면 실제, 없으면 영역을 유지한 채 "연결 필요"·안내 placeholder를 그 자리에 둔다
      // (건너뛰면 빈 공간이 생기고, 삭제한 위젯을 팔레트에서 다시 추가할 수 없다). 배치는 자동으로 바꾸지 않는다.
      final gwConnect = gw != null && gw.status != GwStatus.connected ? () => context.push('/gw/connect') : null;
      final gwNo = data == null; // 아마란스 미연결/로딩 실패
      void addPh(String id, String title, String msg, {VoidCallback? onConnect, String label = '연결하기', int w = 12, int h = 6, VoidCallback? onMore, String moreLabel = ''}) =>
          sections[id] = DashboardWidgetDef(title, DashboardPlaceholder(title: title, message: msg, onConnect: onConnect, connectLabel: label, onMore: onMore, moreLabel: moreLabel), defaultW: w, defaultH: h);
      void settingsConnect() => open('/settings');
      // 아마란스 만료면 실제로는 못 읽은 것 — "없습니다" 대신 만료 안내와 다시 연결(2026-12-28 홈 빈 칸)
      final gwExpired = gw?.status == GwStatus.needsRelogin;
      void addGwPh(String id, String title, String empty, {int w = 12, int h = 6, VoidCallback? onMore, String moreLabel = ''}) => gwExpired
          ? addPh(id, title, '아마란스 로그인이 만료되었습니다', onConnect: gwConnect, label: '다시 연결', w: w, h: h)
          : addPh(id, title, gwNo ? '아마란스에 연결하면 표시됩니다' : empty, onConnect: gwNo ? gwConnect : null, w: w, h: h, onMore: gwNo ? null : onMore, moreLabel: moreLabel);
      // 브리핑 카드는 보여 줄 문장·Jira·Dooray가 없으면 스스로 숨는다(모바일은 아래 연결 카드가 안내) — 데스크톱은 그 칸에 만료 안내
      if (gwExpired && summary == null && !_summaryBusy && !_manualBusy && data?.jira?.connected != true && dooray?.visible != true) addGwPh('briefing', '데일리 브리핑', '', w: 16, h: 8);

      // Confluence
      if (data != null && !data.errors.containsKey('confluence') && canConfluence && (data.confluence?.items.isNotEmpty ?? false)) {
        add('confluence', 'Confluence', ConfluenceSection(data: data.confluence, onOpenUrl: (u) => launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication), onMore: () => open('/web?path=${Uri.encodeComponent('/confluence')}'), maxShown: null), w: 12, h: 6);
      } else {
        final cfNo = data != null && !data.errors.containsKey('confluence') && data.confluence == null; // 브리핑이 받아 왔는데 값이 없음 = 미연결
        addPh('confluence', 'Confluence', !canConfluence ? '접근 권한이 없습니다' : data == null ? '불러오는 중…' : data.errors.containsKey('confluence') ? 'Confluence를 불러오지 못했습니다' : cfNo ? 'Confluence 연결이 필요합니다' : '최근 Confluence 활동이 없습니다', onConnect: canConfluence && cfNo ? settingsConnect : null, label: '연결 설정');
      }
      // SharePoint
      if (data != null && !data.errors.containsKey('sharepoint') && canSharepoint && (data.sharepoint?.items.isNotEmpty ?? false)) {
        add('sharepoint', 'SharePoint', SharepointSection(data: data.sharepoint, onOpenUrl: (u) => launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication), onMore: () => open('/web?path=${Uri.encodeComponent('/sharepoint')}'), maxShown: null), w: 12, h: 6);
      } else {
        final spNo = data != null && !data.errors.containsKey('sharepoint') && data.sharepoint == null;
        addPh('sharepoint', 'SharePoint', !canSharepoint ? '접근 권한이 없습니다' : data == null ? '불러오는 중…' : data.errors.containsKey('sharepoint') ? 'SharePoint를 불러오지 못했습니다' : spNo ? 'SharePoint 연결이 필요합니다' : '최근 SharePoint 문서가 없습니다', onConnect: canSharepoint && spNo ? settingsConnect : null, label: '연결 설정');
      }
      // 지금 필요한 것(FocusSection은 빈 상태를 스스로 보여 준다)
      if (!gwNo && !gwExpired) {
        add('focus', '지금 필요한 것', FocusSection(items: focusItems(data, approvals: ref.watch(approvalsLiveProvider), mentions: ref.watch(teamsMentionsLiveProvider)), onOpen: open), w: 8, h: 4);
      } else {
        addGwPh('focus', '지금 필요한 것', '', w: 8, h: 4);
      }
      // 일정
      if (!gwNo && !gwExpired && !data.errors.containsKey('today') && (myMeetings(data).isNotEmpty || myEvents(data.tomorrow ?? const [], data.cals ?? const [], data.empSeq).isNotEmpty)) {
        add('meetings', '일정', MeetingsSection(meetings: myMeetings(data), tomorrowCount: myEvents(data.tomorrow ?? const [], data.cals ?? const [], data.empSeq).length, onMore: () => open('/gw/today'), maxShown: null), w: 12, h: 6);
      } else {
        addGwPh('meetings', '일정', '오늘·내일 일정이 없습니다');
      }
      // 팀원 부재(AbsenceSection은 토글과 빈 상태를 스스로 보여 준다)
      if (!gwNo && !gwExpired) {
        add('absence', '팀원 부재', _absenceSection(data, company), w: 12, h: 6);
      } else {
        addGwPh('absence', '팀원 부재', '');
      }
      // 미결 결재
      final approvals = ref.watch(approvalsLiveProvider) ?? data?.approvals; // 2분마다 따로 갱신된 값 우선
      if (!gwNo && !gwExpired && !data.errors.containsKey('approvals') && (approvals?.$2 ?? const []).isNotEmpty) {
        add('approvals', '미결 결재', ApprovalsSection(total: approvals?.$1 ?? 0, items: approvals?.$2 ?? const [], now: data.now, onMore: () => open('/gw/approvals'), maxShown: null), w: 12, h: 6);
      } else {
        addGwPh('approvals', '미결 결재', '미결 결재가 없습니다');
      }
      // 메일
      final unreadMail = (data?.inbox?.$2 ?? const []).where((m) => !m.seen).toList();
      if (!gwNo && !gwExpired && !data.errors.containsKey('inbox') && unreadMail.isNotEmpty) {
        add('mails', '메일', MailsSection(items: data.inbox?.$2 ?? const [], unreadTotal: data.inbox?.$1 ?? 0, onMore: () => open('/gw/mail'), onOpen: openMail, maxShown: null), w: 12, h: 6);
      } else {
        addGwPh('mails', '메일', '안 읽은 메일이 없습니다', onMore: () => open('/gw/mail'), moreLabel: '메일');
      }
      // 아마란스 알림(알림센터 전체 — 예전 '메신저 멘션' 자리, 위젯 id는 저장된 배치 호환으로 talks 그대로)
      if (!gwNo && !gwExpired) {
        add('talks', '아마란스 알림', GwAlertsCard(onOpenPath: open, fill: true), w: 12, h: 8, fill: true);
      } else {
        addGwPh('talks', '아마란스 알림', '', w: 12, h: 8);
      }
      // Teams 답장 대기
      final live = ref.watch(teamsMentionsLiveProvider);
      final mentions = live ?? data?.mentions; // 2분마다 따로 갱신된 값 우선
      final tmConnected = mentions?.connected == true;
      // 불러오는 중·일시 오류(502·네트워크)·앱 권한 문제를 "연결이 필요합니다"로 보이지 않게 — 미연결은 서버가 connected:false라고 할 때만
      final tmFailed = live == null && (data?.errors.containsKey('teams') ?? false);
      if (!tmFailed && tmConnected && (mentions?.items.isNotEmpty ?? false)) {
        add('teams', 'Teams 답장 대기', TeamsSection(mentions: mentions, onOpen: () => open(teamsRoute), onOpenChat: (id) => open(id.isEmpty ? teamsRoute : '/web?path=${Uri.encodeComponent('/teams/chat?chat=$id')}'), maxShown: null), w: 12, h: 6);
      } else {
        final tmNo = !tmFailed && mentions?.connected == false;
        addPh('teams', 'Teams 답장 대기', tmFailed ? 'Teams를 불러오지 못했습니다' : mentions == null ? (data == null ? '불러오는 중…' : '표시할 수 없습니다') : tmNo ? 'Teams 연결이 필요합니다' : '답장 대기가 없습니다', onConnect: tmNo ? settingsConnect : null, label: '연결 설정');
      }
      // 아마란스 메신저 — 간략(대화방 목록 카드)·상세(목록→대화방까지 위젯 안에서) 2종. 카드가 스스로 세션·로딩·빈 상태를 처리.
      // 연동을 끄면(더보기 스위치) 두 위젯 모두 안내 + 설정으로 이동
      if (ref.watch(messengerEnabledProvider).value ?? true) {
        add('messenger', '아마란스 메신저(간략)', MessengerDashboardCard(onMore: () => open('/gw/messenger')), w: 12, h: 8);
        add('messenger_full', '아마란스 메신저(대화)', const MessengerPanel(), w: 12, h: 14, fill: true);
      } else {
        add('messenger', '아마란스 메신저(간략)', const MessengerOffNotice(), w: 12, h: 8, fill: true);
        add('messenger_full', '아마란스 메신저(대화)', const MessengerOffNotice(), w: 12, h: 14, fill: true);
      }
      if (session != null && canUsePage(session, todoEntry)) add('todo', '할 일', const TodoDashboardCard(), w: 12, h: 12, fill: true);
      // Teams 채팅(상세) — 목록→대화방까지 위젯 안에서(아마란스 메신저(대화)와 같은 방식)
      if (session != null && canUsePage(session, teamsChatEntry)) {
        add('teams_chat', 'Teams 채팅', const TeamsChatPanel(), w: 12, h: 14, fill: true);
      } else {
        addPh('teams_chat', 'Teams 채팅', '접근 권한이 없습니다', w: 12, h: 14);
      }
      if (gw?.status == GwStatus.connected) {
        add('notices', '공지', const GwNoticesCard(pageSize: 10), w: 12, h: 6);
      } else {
        addGwPh('notices', '공지', '아마란스에 연결하면 표시됩니다');
      }
      add('quick', '바로 가기', ServiceCardGrid(children: [
        if (session != null && canUsePage(session, teamsChatEntry)) _quick(context, Icons.forum_outlined, 'Teams 채팅', '내가 속한 채팅 읽기·보내기', () => context.push(teamsRoute), Brand.tints[3]),
        _quick(context, Icons.restaurant, '뭐 먹지', '주변 식당·카페', () => context.go('/food'), Brand.tints[2]),
        _quick(context, Icons.stairs, '사다리', '순서·당번 정하기', () => context.go('/ladder'), Brand.tints[0]),
        _quick(context, Icons.coffee, '커피 타임', '팀 나누기·법카', () => context.go('/team'), Brand.tints[1]),
      ]), w: 24, h: 4);
      if (session != null && webServices(session).isNotEmpty) add('services', '사내 서비스', ServiceGrid(session: session), w: 24, h: 6);

      final layout = ref.watch(homeDashboardProvider).value ?? defaultDashboard;
      // Always On 떠 있는 창이 같은 위젯을 그리도록 정의를 올려 둔다(그리는 중엔 상태를 못 바꾸므로 그린 뒤)
      WidgetsBinding.instance.addPostFrameCallback((_) { if (mounted) ref.read(dashboardDefsProvider.notifier).publish(sections); });
      final pins = ref.watch(pinnedWidgetsProvider);
      final bgs = ref.watch(widgetBgProvider);
      void addWidget(String id) {
        if (layout.any((t) => t.id == id)) return;
        final def = sections[id];
        if (def == null) return;
        final maxY = layout.fold<int>(0, (m, t) => t.y + t.h > m ? t.y + t.h : m);
        ref.read(homeDashboardProvider.notifier).save([...layout, DashboardTile(id, 0, maxY, def.defaultW, def.defaultH)]);
      }
      return Scaffold(
        body: SafeArea(
          bottom: false,
          child: LayoutBuilder(builder: (context, box) {
          // 툴바 이동 범위 = 실제 홈 영역(창 크기 바뀌면 다시 맞춤). 머리줄이 항상 영역 안에 남도록 위로는 240까지만.
          final mx = (box.maxWidth / 2 - 80).clamp(0.0, double.infinity);
          final my = (box.maxHeight - 240).clamp(0.0, double.infinity);
          final tb = Offset(_toolbarOffset.dx.clamp(-mx, mx), _toolbarOffset.dy.clamp(-my, 0.0));
          return Stack(children: [
            RefreshIndicator(
              onRefresh: _refresh,
              child: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 24), children: [
                Row(children: [
                  const BrandLogo(width: 86, opacity: 0.8),
                  const SizedBox(width: 16),
                  const Expanded(child: TipLine()),
                  const SizedBox(width: 8),
                  // 데스크톱 업데이트 확인(더보기 '앱 버전' 줄과 같은 동작 — 결과·설치는 상단 업데이트 띠). 모바일은 스토어가 맡아 없음
                  if (ref.watch(desktopUpdaterProvider) case final updater?) ...[
                    TextButton.icon(onPressed: () => updater.check(manual: true), icon: const Icon(Icons.system_update_alt, size: 18), label: const Text('업데이트 확인')),
                    const SizedBox(width: 4),
                  ],
                  // 조직도 바로 가기(업무 메뉴의 조직도와 같은 웹 화면) — 권한이 있을 때만
                  if (session != null && canUsePage(session, orgChartEntry)) ...[
                    TextButton.icon(onPressed: () => open('/web?path=${Uri.encodeComponent(orgChartEntry.href)}'), icon: const Icon(Icons.account_tree_outlined, size: 18), label: const Text('조직도')), // 아이콘만이면 못 찾아 글자를 붙임(2026-11-05)
                    const SizedBox(width: 4),
                  ],
                  TextButton.icon(
                    onPressed: () => setState(() { _editing = !_editing; _toolbarOffset = Offset.zero; }),
                    icon: Icon(_editing ? Icons.check : Icons.dashboard_customize_outlined, size: 18),
                    label: Text(_editing ? '편집 완료' : '홈 편집'),
                  ),
                  const SizedBox(width: 4),
                  SquareIconButton(icon: Icons.refresh, tooltip: '위젯 새로고침', onPressed: briefing.isLoading ? null : _refresh), // Claude 요약 없이 데이터만
                  const SizedBox(width: 4),
                  SquareIconButton(icon: Icons.menu_book_outlined, tooltip: '사용자 매뉴얼', onPressed: () => open('/web?path=${Uri.encodeComponent('/manual')}')),
                ]),
                const SizedBox(height: 12),
                if (briefing.isLoading && data == null) const Padding(padding: EdgeInsets.only(bottom: 12), child: LinearProgressIndicator(minHeight: 2)),
                if (_editing) Padding(padding: const EdgeInsets.only(bottom: 10), child: Text('위젯 위쪽 손잡이를 끌어 옮기면 놓을 자리가 점선으로 보이고, 놓으면 그 자리에 배치돼요. 오른쪽 아래 모서리로 크기를 바꾸세요. ✕로 삭제, 떠 있는 툴바에서 추가·템플릿·자동 배열(툴바 머리줄을 끌면 옮겨져요).', style: TextStyle(fontSize: 12, color: Brand.muted))),
                DashboardView(
                  layout: layout,
                  widgets: sections,
                  editing: _editing,
                  onChanged: (tiles) => ref.read(homeDashboardProvider.notifier).save(tiles),
                  onPin: (id, size) => ref.read(pinnedWidgetsProvider.notifier).toggle(id, size),
                  isPinned: (id) => pins.any((p) => p.id == id),
                  bgOf: (id) => bgs[id],
                  onBg: (id, i) => ref.read(widgetBgProvider.notifier).set(id, i),
                ),
              ]),
            ),
            // 편집 모드: 화면 하단에 떠 있는 "위젯 추가" 팔레트 — 스크롤과 무관하게 항상 보인다
            if (_editing)
              // Transform으로 그림만 옮기면 클릭 영역은 원래 자리에 남는다 → Positioned 자체를 옮긴다.
              Positioned(
                left: 16 + tb.dx, right: 16 - tb.dx, bottom: 16 - tb.dy,
                child: Center(child: DashboardPalette(
                    widgets: sections, layout: layout, onAdd: addWidget,
                    onTemplates: () => showDashboardTemplates(context),
                    onArrange: () {
                      final next = autoArrange(layout, visible: sections.keys.toSet());
                      final moved = next.where((t) => layout.any((o) => o.id == t.id && o.y != t.y)).length;
                      // 바뀐 게 없으면 저장하지 않고 이유를 알려 준다(눌렀는데 아무 일도 없어 보이지 않게)
                      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(moved == 0
                          ? '이미 빈 줄 없이 정리돼 있어요 — 위로 올릴 위젯이 없습니다.'
                          : '위젯 $moved개를 위쪽 빈자리로 올렸어요.')));
                      if (moved > 0) ref.read(homeDashboardProvider.notifier).save(next);
                    },
                    onDone: () => setState(() { _editing = false; _toolbarOffset = Offset.zero; }),
                    onDrag: (d) => setState(() => _toolbarOffset = tb + d),
                )),
              ),
          ]);
          }),
        ),
      );
    }

    return Scaffold(
      body: SafeArea(
        bottom: false,
        child: RefreshIndicator(
          onRefresh: _refresh,
          child: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 24), children: [
            Row(children: [
              const BrandLogo(width: 86, opacity: 0.8),
              const Spacer(),
              SquareIconButton(icon: Icons.menu_book_outlined, tooltip: '사용자 매뉴얼', onPressed: () => open('/web?path=${Uri.encodeComponent('/manual')}')), // 첫 화면에서 바로 매뉴얼(웹 /manual)로
            ]),
            const SizedBox(height: 14),
            LayoutBuilder(builder: (context, constraints) {
            // 데스크톱 여러 열: 오늘의 한 줄을 인사말 옆, 카드 줄 전체 폭(인사말 1열 + 한 줄 나머지 열)으로 — 사용자 요청.
            final columns = HomeCardLayout.columnsFor(context, constraints.maxWidth);
            final greeting = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(g.title, style: theme.textTheme.headlineSmall),
              const SizedBox(height: 4),
              Text(g.subtitle, style: theme.textTheme.bodySmall),
            ]);
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (columns > 1)
              Row(children: [
                SizedBox(width: (constraints.maxWidth - 16 * (columns - 1)) / columns, child: greeting), // 아래 카드 1열과 같은 폭
                const SizedBox(width: 16),
                Expanded(child: QuoteCard(quote: q)),
              ])
            else
              greeting,
            const SizedBox(height: 16),
            HomeCardLayout(children: [
            if (columns == 1) QuoteCard(quote: q),
            BriefingCard(
              summary: summary == null ? null : SummaryText(text: summary.text, at: summary.at),
              busy: _summaryBusy || _manualBusy,
              onRefresh: gw?.status == GwStatus.connected || data?.jira?.connected == true || dooray?.connected == true ? _forceSummary : null,
              onClockIn: data != null && clockInPending(data.attendance, data.now) ? () => open('/gw/attendance') : null,
              jira: data != null && !data.errors.containsKey('jira') && (session?.isAdmin == true || session?.permissions['jira'] != false) ? data.jira : null,
              dooray: dooray,
              onDoorayMore: () => open('/dooray/calendar'),
              onDoorayRetry: _refresh,
              onJiraMore: () => open('/web?path=${Uri.encodeComponent('/jira')}'),
              onJiraIssue: (key) => open('/web?path=${Uri.encodeComponent('/jira/$key')}'),
              onGwConnect: gw != null && gw.status != GwStatus.connected ? () => context.push('/gw/connect') : null,
              gwRelogin: gw?.status == GwStatus.needsRelogin,
            ),
            if (data != null && !data.errors.containsKey('confluence') && (session?.isAdmin == true || session?.permissions['confluence'] != false))
              ConfluenceSection(
                data: data.confluence,
                onOpenUrl: (u) => launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication),
                onMore: () => open('/web?path=${Uri.encodeComponent('/confluence')}'),
              ),
            if (data != null && !data.errors.containsKey('sharepoint') && (session?.isAdmin == true || session?.permissions['sharepoint'] != false))
              SharepointSection(
                data: data.sharepoint,
                onOpenUrl: (u) => launchUrl(Uri.parse(u), mode: LaunchMode.externalApplication),
                onMore: () => open('/web?path=${Uri.encodeComponent('/sharepoint')}'),
              ),
            if (briefing.isLoading && data == null) const Padding(padding: EdgeInsets.only(top: 14), child: LinearProgressIndicator(minHeight: 2)),
            // 미연결이어도 데스크톱 대시보드처럼 카드 자리를 두고 그 안에 연결 안내(카드마다 연결 버튼)
            if (gw != null && gw.status != GwStatus.connected) ...[
              for (final t in const ['지금 필요한 것', '오늘 일정', '팀원 부재', '미결 결재', '메일', '아마란스 알림'])
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: ConstrainedBox(constraints: const BoxConstraints(minHeight: 150), child: IntrinsicHeight(child: DashboardPlaceholder(
                    title: t,
                    message: gw.status == GwStatus.needsRelogin ? '아마란스 로그인이 만료되었습니다' : '아마란스에 연결하면 표시됩니다',
                    onConnect: () => context.push('/gw/connect'),
                    connectLabel: gw.status == GwStatus.needsRelogin ? '다시 연결' : '연결하기',
                  ))),
                ),
            ] else if (data != null) ...[
              FocusSection(items: focusItems(data, approvals: ref.watch(approvalsLiveProvider), mentions: ref.watch(teamsMentionsLiveProvider)), onOpen: open),
              if (data.errors.containsKey('today')) RetryLine(label: '일정', onTap: _refresh) else MeetingsSection(meetings: myMeetings(data), tomorrowCount: myEvents(data.tomorrow ?? const [], data.cals ?? const [], data.empSeq).length, onMore: () => open('/gw/today')),
              _absenceSection(data, company),
              if (data.errors.containsKey('approvals')) RetryLine(label: '미결 결재', onTap: _refresh) else ApprovalsSection(total: (ref.watch(approvalsLiveProvider) ?? data.approvals)?.$1 ?? 0, items: (ref.watch(approvalsLiveProvider) ?? data.approvals)?.$2 ?? const [], now: data.now, onMore: () => open('/gw/approvals')),
              if (data.errors.containsKey('inbox')) RetryLine(label: '메일', onTap: _refresh) else MailsSection(items: data.inbox?.$2 ?? const [], unreadTotal: data.inbox?.$1 ?? 0, onMore: () => open('/gw/mail'), onOpen: openMail),
              GwAlertsCard(onOpenPath: open),
            ],
            if (data != null) ...[
              if (data.errors.containsKey('teams')) RetryLine(label: 'Teams', onTap: _refresh) else TeamsSection(mentions: ref.watch(teamsMentionsLiveProvider) ?? data.mentions, onOpen: () => open(teamsRoute), onOpenChat: (id) => open(id.isEmpty ? teamsRoute : '/web?path=${Uri.encodeComponent('/teams/chat?chat=$id')}')),
            ],
            const GwNoticesCard(),
            ]),
            ]);
            }),
            const SizedBox(height: 20),
            Padding(padding: const EdgeInsets.only(left: 4, bottom: 8), child: const WidgetTitle('바로 가기')),
            ServiceCardGrid(
              children: [
                // Teams 채팅이 맨 앞(사용자 요청) — 권한이 있을 때만. WebView로 연다.
                if (session != null && canUsePage(session, teamsChatEntry))
                  _quick(context, Icons.forum_outlined, 'Teams 채팅', '내가 속한 채팅 읽기·보내기', () => context.push(teamsRoute), Brand.tints[3]),
                _quick(context, Icons.restaurant, '뭐 먹지', '주변 식당·카페', () => context.go('/food'), Brand.tints[2]),
                _quick(context, Icons.stairs, '사다리', '순서·당번 정하기', () => context.go('/ladder'), Brand.tints[0]),
                _quick(context, Icons.coffee, '커피 타임', '팀 나누기·법카', () => context.go('/team'), Brand.tints[1]),
              ],
            ),
            if (session != null && webServices(session).isNotEmpty) ...[
              const SizedBox(height: 20),
              Padding(padding: const EdgeInsets.only(left: 4, bottom: 8), child: const WidgetTitle('사내 서비스')),
              ServiceGrid(session: session),
            ],
          ]),
        ),
      ),
    );
  }

  Widget _quick(BuildContext context, IconData icon, String label, String desc, VoidCallback onTap, Color tint) =>
      ServiceCard(icon: icon, tint: tint, label: label, desc: desc, onTap: onTap);
}
