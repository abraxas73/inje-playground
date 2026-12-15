// 웹 frontend/src/lib/page-access.ts PAGES·canUsePage와 같은 규칙. 웹 카탈로그가 바뀌면 여기도 맞춘다.
import '../auth/session.dart';

class PageEntry {
  const PageEntry(this.key, this.href, this.label, this.group, this.minRole);
  final String key, href, label, group, minRole;
}

/// 2단 메뉴의 1단(웹 PAGE_GROUPS와 같은 id, 라벨은 하단 바에 맞춰 짧게).
class PageGroup {
  const PageGroup(this.id, this.label);
  final String id, label;
}

const pageGroups = <PageGroup>[PageGroup('daily', '일상'), PageGroup('ai', 'AI'), PageGroup('work', '업무'), PageGroup('gw', '아마란스')];

/// 할 일(TODO 매트릭스) — 홈 위젯도 이 항목의 권한을 본다.
const todoEntry = PageEntry('todo', '/todo', '할 일', 'work', 'user');

/// 앱 전용 네이티브 항목. 하단 바 그룹에만 나오고 사내 서비스 카드(visiblePages)에는 섞이지 않는다.
/// gw_mail은 웹 PAGES에도 같은 키로 있어(2026-10-11, 웹 /gw/mail은 데스크톱 앱 중계) 관리자 권한 스위치 하나가 웹·앱을 함께 제어한다.
const appPages = <PageEntry>[
  PageEntry('gw_approvals', '/gw/approvals', '미결 결재', 'gw', 'user'),
  PageEntry('gw_attendance', '/gw/attendance', '출퇴근', 'gw', 'user'),
  PageEntry('gw_today', '/gw/today', '일정', 'gw', 'user'),
  PageEntry('gw_mail', '/gw/mail', '메일', 'gw', 'user'),
  PageEntry('gw_board', '/gw/board', '게시판', 'gw', 'user'),
  PageEntry('gw_messenger', '/gw/messenger', '메신저', 'gw', 'user'),
  PageEntry('gw_notes', '/gw/notes', '쪽지', 'gw', 'user'),
  PageEntry('gw_attend', '/gw/attend', '근태', 'gw', 'user'),
  // 할 일(TODO 매트릭스, 2026-11-02 JARVIS 포팅) — 네이티브 화면, 웹 PAGES의 todo(숨김)와 같은 키
  todoEntry,
];

const pages = <PageEntry>[
  PageEntry('food', '/food', '뭐 먹지', 'daily', 'guest'),
  PageEntry('ladder', '/ladder', '사다리', 'daily', 'guest'),
  PageEntry('team', '/team', '커피 타임', 'daily', 'guest'),
  PageEntry('survey', '/survey', '설문', 'daily', 'guest'),
  PageEntry('usage_code', '/usage/code', 'Claude Code', 'ai', 'user'),
  PageEntry('usage_chat', '/usage/chat', 'Claude 채팅', 'ai', 'user'),
  PageEntry('usage_perf', '/usage/perf', '성과', 'ai', 'user'),
  PageEntry('teams_chat', '/teams/chat', 'Teams 채팅', 'work', 'user'),
  PageEntry('dooray', '/dooray', 'Dooray', 'work', 'user'),
  PageEntry('jira', '/jira', 'Jira', 'work', 'user'),
  PageEntry('confluence', '/confluence', 'Confluence', 'work', 'user'),
  PageEntry('sharepoint', '/sharepoint', 'SharePoint 문서', 'work', 'user'),
  PageEntry('rfp', '/rfp', 'RFP 분석', 'work', 'user'),
  PageEntry('ppt', '/ppt', 'PPT 만들기', 'work', 'user'),
  PageEntry('proposal', '/proposal/general', '제안도우미-일반현황', 'work', 'user'),
  PageEntry('people_news', '/people-news', '인사·부고', 'work', 'user'),
  PageEntry('org_chart', '/org', '조직도', 'work', 'user'),
  PageEntry('marketing', '/marketing', '마케팅 Master DB', 'work', 'user'),
];
const defaultDenied = {'marketing'};

const adminPages = <PageEntry>[
  PageEntry('admin_users', '/admin/users', '사용자 관리', 'admin', 'admin'),
  PageEntry('admin_page_permissions', '/admin/page-permissions', '페이지 접근 권한', 'admin', 'admin'),
  PageEntry('admin_settings', '/admin/settings', '시스템 설정', 'admin', 'admin'),
  PageEntry('admin_surveys', '/admin/surveys', '설문 관리', 'admin', 'admin'),
  PageEntry('admin_claude_usage', '/admin/claude-usage', 'Claude Code 사용량', 'admin', 'admin'),
  PageEntry('admin_claude_chat', '/admin/claude-chat', 'Claude 사용량 (Chat/Cowork)', 'admin', 'admin'),
  PageEntry('admin_claude_cost', '/admin/claude-cost', '비용 관리', 'admin', 'admin'),
  PageEntry('admin_perf', '/admin/perf', '성과', 'admin', 'admin'),
  PageEntry('admin_directory', '/admin/directory', '조직/팀', 'admin', 'admin'),
  PageEntry('admin_rfp_catalog', '/admin/rfp-catalog', 'RFP 솔루션 카탈로그', 'admin', 'admin'),
  PageEntry('admin_ppt', '/admin/ppt', 'PPT 덱 관리', 'admin', 'admin'),
  PageEntry('admin_audit', '/admin/audit', 'Audit 로그', 'admin', 'admin'),
  PageEntry('admin_app_install', '/apps', '앱 설치 안내', 'admin', 'admin'), // 2026-10-24 스토어 정식 출시로 신청이 필요 없어 설치 안내로(2026-12-15)
  PageEntry('admin_assistant_usage', '/admin/assistant-usage', '이노봇 사용량', 'admin', 'admin'),
];

const _rank = {'guest': 0, 'user': 1, 'admin': 2};

bool canUsePage(AppSession s, PageEntry p) {
  if (s.isAdmin) return true;
  if ((_rank[s.role] ?? 0) < (_rank[p.minRole] ?? 0)) return false;
  final explicit = s.permissions[p.key];
  if (explicit != null) return explicit;
  return !defaultDenied.contains(p.key);
}

List<PageEntry> visiblePages(AppSession s) => pages.where((p) => canUsePage(s, p)).toList();
List<PageEntry> visibleAdminPages(AppSession s) => s.isAdmin ? adminPages : const [];

/// 그룹별로 볼 수 있는 페이지(웹 카탈로그 + 앱 전용). 빈 그룹은 하단 바에서 뺀다(웹과 같은 규칙).
List<(PageGroup, List<PageEntry>)> visibleGroups(AppSession s) {
  final all = [...visiblePages(s), ...appPages.where((p) => canUsePage(s, p))];
  return [
    for (final g in pageGroups)
      if (all.where((p) => p.group == g.id) case final ps when ps.isNotEmpty) (g, ps.toList()),
  ];
}

/// 웹 경로의 메뉴 이름(즐겨찾기 이름) — 가장 길게 맞는 메뉴(예: /ppt/abc → "PPT 만들기"). 웹 문서 제목은 모두 "이노그리드"라 쓰지 않는다.
String? pageLabelFor(String path) {
  final p = path.split('?').first;
  PageEntry? best;
  for (final e in [...pages, ...adminPages, ...appPages]) {
    if ((p == e.href || p.startsWith('${e.href}/')) && e.href != '/' && (best == null || e.href.length > best.href.length)) best = e;
  }
  return best?.label ?? (p == '/manual' ? '사용자 매뉴얼' : null);
}
