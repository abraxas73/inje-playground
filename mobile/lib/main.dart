import 'dart:async';
import 'api/client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'release/desktop_update_host.dart';
import 'assistant/innobot_button.dart';
import 'assistant/innobot_prefs.dart';
import 'assistant/assistant_window.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'app/router.dart';
import 'briefing/live_background.dart';
import 'gw/talk_notifications.dart';
import 'gw/gw_creds.dart';
import 'gw/gw_login_store.dart';
import 'mcp/mcp_worker_provider.dart';
import 'app/theme.dart';
import 'app/theme_mode.dart';
import 'auth/session.dart';
import 'config.dart';
import 'web/app_webview.dart';
import 'dooray/calendar_webview.dart';
import 'features/home/pinned_widgets.dart';
import 'notifications/app_badge.dart';
import 'telemetry/app_events.dart';
import 'app/copy_selection_area.dart';
import 'app/backspace_back.dart';
import 'app/platform.dart' show isDesktopPlatform;
import 'survey/login_survey_prompt.dart';
import 'package:flutter/services.dart' show HardwareKeyboard, KeyEvent;

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  _hookErrorReports();
  await AppWebController.initializeWindows();
  await Supabase.initialize(
    url: Config.supabaseUrl,
    publishableKey: Config.supabaseAnonKey,
  );
  unawaited(registerLiveBackground());
  // 떠 있는 버튼 숨김 여부는 첫 화면 전에 읽어 둔다(켤 때 깜빡임 방지)
  var fabsHidden = false;
  try {
    fabsHidden = (await SharedPreferences.getInstance()).getBool(InnobotFabsHidden.key) ?? false;
  } catch (_) {}
  runApp(ProviderScope(overrides: [innobotFabsHiddenInitialProvider.overrideWithValue(fabsHidden)], child: const App()));
}

/// 미처리 예외의 **타입 이름만** 앱 이벤트로 보고하고 기존 처리(콘솔 출력 등)는 그대로 잇는다. 메시지·스택은 보내지 않는다.
void _hookErrorReports() {
  final prevFlutter = FlutterError.onError;
  FlutterError.onError = (d) {
    appEvents.report('app_error', errorTypeName(d.exception, d.stack));
    prevFlutter?.call(d);
  };
  final dispatcher = WidgetsBinding.instance.platformDispatcher;
  final prevPlatform = dispatcher.onError;
  dispatcher.onError = (e, s) {
    appEvents.report('app_error', errorTypeName(e, s));
    return prevPlatform?.call(e, s) ?? false;
  };
}

class App extends ConsumerStatefulWidget {
  const App({super.key});
  @override
  ConsumerState<App> createState() => _AppState();
}

class _AppState extends ConsumerState<App> {
  late final GoRouter _router = buildRouter(
    refresh: ref.read(sessionListenableProvider),
    redirect: (context, state) =>
        redirectFor(ref.read(sessionProvider), state.matchedLocation),
  );
  String? _lastAuditPath;
  // 데스크톱: 다른 앱으로 넘어가면(첨부 [열기] 등) 창이 마우스가 나간 걸 못 받아 툴팁이 남는다 — 앱 상태가 바뀔 때마다 닫는다(2026-11-19)
  late final _tooltipReset = AppLifecycleListener(onStateChange: (_) => Tooltip.dismissAllToolTips());

  @override
  void initState() {
    super.initState();
    _router.routerDelegate.addListener(_auditPage);
    WidgetsBinding.instance.addPostFrameCallback((_) => _auditPage());
    messengerNotifyTap.addListener(_onNotifyTap); // OS 알림 탭 → 우리 앱 화면으로
    if (isDesktopPlatform) HardwareKeyboard.instance.addHandler(_onKey); // Backspace = 뒤로 가기
    if (isDesktopPlatform) _tooltipReset;
    // 데스크톱: 로그인(앱 시작 때 이미 로그인 포함)하면 아직 참여하지 않은 '로그인 시 팝업' 설문을 띄운다 — 모바일은 제외(2026-11-20)
    if (isDesktopPlatform) ref.listenManual(sessionProvider, (_, next) { if (next.value != null) _surveyPrompt(); }, fireImmediately: true);
    // 장애 신호 보고(/api/app/events) — 개발 빌드는 보내지 않고, 로그인 전이면 버린다
    if (Config.appVersion != 'dev') {
      appEvents.sender = (events) async {
        if (Supabase.instance.client.auth.currentUser == null) return;
        await ref.read(apiClientProvider).postJson('/api/app/events', {'events': events});
      };
    }
  }

  /// 메신저 OS 알림을 누르면 그 경로로 이동(push는 내비게이터 틀 안에 쌓는다). 한 번 처리하고 비운다.
  void _onNotifyTap() {
    final path = messengerNotifyTap.value;
    if (path == null || path.isEmpty) return;
    messengerNotifyTap.value = null;
    if (Supabase.instance.client.auth.currentUser == null) return;
    // 앱 화면이 없는 아마란스 알림(게시판 등)은 그룹웨어 웹 주소로 온다
    if (path.startsWith('https://')) {
      launchUrl(Uri.parse(path), mode: LaunchMode.externalApplication);
      return;
    }
    _router.push(path);
  }

  void _auditPage() {
    if (!mounted) return;
    final path = _router.routerDelegate.currentConfiguration.uri.path;
    if (path == _lastAuditPath) return;
    _lastAuditPath = path;
    // WebView records its actual web path itself. Never send OAuth query data.
    if (['/web', '/login', '/splash'].contains(path) ||
        Supabase.instance.client.auth.currentUser == null) {
      return;
    }
    unawaited(_sendPageAudit(path));
  }

  Future<void> _sendPageAudit(String path) async {
    try {
      await ref.read(apiClientProvider).postJson('/api/page-views', {
        'path': path,
      });
    } catch (_) {
      // Audit failure must not interrupt navigation.
    }
  }

  DateTime? _autoReloginAt;
  Timer? _reloginRetry;

  /// 아마란스 세션이 만료되면(주말·밤 사이 서버 세션 종료) 저장된 아이디·비밀번호가 있을 때 연결 화면을 자동으로 띄운다 —
  /// 그 화면이 가린 채 자동 입력하고 성공하면 스스로 닫혀, 사용자가 '다시 연결'을 누를 필요가 없다(2026-11-16 월요일 아침 몰림).
  /// 자동 로그인이 실패해 사람이 닫은 뒤 다시 띄우지 않게 10분에 한 번만.
  /// 다시 로그인한 직후 또 만료되면(2026-12-28 07:18 재로그인 → 07:25 재만료) 그냥 버리지 않고 10분이 차는 때에 한 번 더 —
  /// 그때도 만료 상태일 때만. 자동 로그인 실패로 만료가 이어지는 동안은 새 만료 전환이 없어 다시 띄우지 않는다.
  Future<void> _autoRelogin(GwState? prev, GwState? next) async {
    if (next?.status != GwStatus.needsRelogin || prev?.status == GwStatus.needsRelogin) return;
    final now = DateTime.now();
    final wait = _autoReloginAt == null ? Duration.zero : const Duration(minutes: 10) - now.difference(_autoReloginAt!);
    if (wait > Duration.zero) {
      _reloginRetry?.cancel();
      _reloginRetry = Timer(wait, () {
        final s = ref.read(gwProvider).value;
        if (mounted && s?.status == GwStatus.needsRelogin) _autoRelogin(null, s);
      });
      return;
    }
    final login = await ref.read(gwLoginProvider.future).catchError((_) => null);
    if (!mounted || login == null || login.pw.isEmpty || Supabase.instance.client.auth.currentUser == null) return;
    if (_router.routerDelegate.currentConfiguration.uri.path == '/gw/connect') return;
    _autoReloginAt = now;
    _router.push('/gw/connect');
  }

  String? _surveyPromptedFor; // 앱 실행 동안 계정당 한 번

  Future<void> _surveyPrompt() async {
    final uid = Supabase.instance.client.auth.currentUser?.id;
    if (uid == null || _surveyPromptedFor == uid) return;
    _surveyPromptedFor = uid;
    LoginSurvey? s;
    try {
      s = await fetchLoginSurvey(ref.read(apiClientProvider));
    } catch (_) {
      _surveyPromptedFor = null; // 부가 기능 — 실패하면 조용히, 다음 로그인 신호 때 다시
      return;
    }
    if (s == null) return;
    await Future<void>.delayed(const Duration(seconds: 1)); // 로그인 직후 홈으로 옮겨 가는 화면 전환이 끝난 뒤에
    final ctx = _router.routerDelegate.navigatorKey.currentContext;
    if (!mounted || ctx == null || !ctx.mounted) return;
    if (await showLoginSurveyDialog(ctx, s)) _router.push('/web?path=${Uri.encodeComponent('/survey/${s.slug}')}');
  }

  bool _onKey(KeyEvent e) => handleBackspaceBack(e, _router.routerDelegate);

  @override
  void dispose() {
    HardwareKeyboard.instance.removeHandler(_onKey);
    _reloginRetry?.cancel();
    if (isDesktopPlatform) _tooltipReset.dispose();
    _router.routerDelegate.removeListener(_auditPage);
    messengerNotifyTap.removeListener(_onNotifyTap);
    _router.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.watch(talkAlertWatcherProvider); // 데스크탑: 메신저 멘션 OS 알림(아마란스 연결 때만 돈다)
    ref.watch(mcpWorkerProvider); // 데스크탑: Claude 커넥터 요청 실행기(로그인·스위치 켬 때만)
    ref.listen(gwProvider, (prev, next) => _autoRelogin(prev?.value, next.value));
    return MaterialApp.router(
      title: 'INNOCREW',
      theme: appTheme(),
      darkTheme: appTheme(brightness: Brightness.dark),
      themeMode: ref.watch(themeModeProvider),
      routerConfig: _router,
      // 기본 위젯 문구(글자 선택의 복사·전체 선택, 날짜 선택 등)를 한국어로
      locale: const Locale('ko'),
      supportedLocales: const [Locale('ko'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      // 이노봇 버튼은 앱 전체 위에 한 번 — 탭·웹·아마란스·Dooray 어느 화면에서나(InnobotOverlay)
      // 모든 네이티브 화면의 글자를 끌어서(데스크톱)·길게 눌러(모바일) 골라 복사 — 이노봇 버튼 레이어는 밖(길게 눌러 옮기기와 겹치지 않게)
      builder: (context, child) {
        Brand.brightness = Theme.of(context).brightness; // 네이티브 화면이 읽는 Brand 토큰을 활성 밝기로 맞춘다
        return AppBadgeSync(child: DesktopUpdateHost(child: Stack(children: [DoorayCalendarHost(child: SelectAllText(child: child ?? const SizedBox.shrink())), const Positioned.fill(child: PinnedWidgetsHost()), Overlay(key: assistantWindowOverlay), InnobotOverlay(router: _router)])));
      },
    );
  }
}

/// 앱 전체 글자 선택·복사. SelectionArea는 선택 손잡이·복사 메뉴를 띄울 Overlay가 위에 있어야 하는데 builder 자리는 Navigator 밖이라
/// 전용 Overlay를 하나 둔다. 엔트리는 한 번만 만들고, child가 바뀌면 다시 그리게 한다. 웹 화면(WebView)은 웹뷰 자체 선택을 쓴다.
class SelectAllText extends StatefulWidget {
  const SelectAllText({super.key, required this.child});
  final Widget child;
  @override
  State<SelectAllText> createState() => _SelectAllTextState();
}

class _SelectAllTextState extends State<SelectAllText> {
  late final OverlayEntry _entry = OverlayEntry(builder: (_) => CopySelectionArea(child: widget.child));

  @override
  void didUpdateWidget(SelectAllText old) {
    super.didUpdateWidget(old);
    if (old.child != widget.child) _entry.markNeedsBuild();
  }

  @override
  Widget build(BuildContext context) => Overlay(initialEntries: [_entry]);
}
