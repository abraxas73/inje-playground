import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:url_launcher/url_launcher.dart';
import '../api/client.dart';
import '../assistant/chat_api.dart' show PickedFile;
import '../app/brand.dart';
import '../app/theme.dart';
import '../app/copy_selection_area.dart';
import 'teams_attach.dart';
import '../briefing/briefing_model.dart' show teamsRoute;
import '../app/app_front.dart';

/// 홈 대시보드 'Teams 채팅' 위젯 — 아마란스 메신저(대화) 위젯처럼 목록 → 대화방까지 위젯 안에서.
/// 서버 /api/teams/chat·/messages(본인 Microsoft 위임 토큰, 웹 /teams/chat과 같은 API)만 쓴다.
class TeamsChatPanel extends StatelessWidget {
  const TeamsChatPanel({super.key});
  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Material(
          color: Brand.surface,
          child: WidgetChrome(child: HeroControllerScope.none(child: Navigator(onGenerateRoute: (_) => MaterialPageRoute(builder: (_) => const TeamsChatList())))),
        ),
      );
}

class TeamsChat {
  const TeamsChat(this.id, this.topic, this.group, this.at, {this.members = const [], this.preview = '', this.peerId = ''});
  final String id, topic;
  final String peerId; // 1:1 상대 Entra id(사진)
  final String preview; // 마지막 메시지 한 줄(서버 chatPreview)
  final bool group;
  final DateTime? at;
  final List<String> members; // 검색(대화방 이름·구성원)용
}

/// 메시지 검색 한 건 — 서버 /api/teams/chat/search(Microsoft Search 요약만, 본문 아님)
class TeamsHit {
  const TeamsHit(this.id, this.chatId, this.from, this.snippet, this.at);
  final String id, chatId, from, snippet;
  final DateTime? at;
}

/// 메시지 반응(종류별 묶음) — type은 Graph 원래 값(떼기에 그대로), emoji는 표시용, image는 사용자 정의 반응(넵 등) 그림 중계 주소.
/// 서버 lib/teams/chat.ts normalizeReactions와 같은 모양
class TeamsReaction {
  const TeamsReaction(this.type, this.emoji, this.userIds, this.names, {this.image});
  final String type, emoji;
  final List<String> userIds, names;
  final String? image;
}

/// 고르는 반응 — 웹·서버와 같은 12개(Teams 기본 6 + 자주 쓰는 6). 조직 사용자 정의 반응은 대화에 보인 것을 덧붙인다(type이 reactionId — `이름;…`)
const teamsReactionChoices = ['👍', '❤️', '😆', '😮', '😢', '😡', '👀', '👏', '🙌', '🔥', '🎉', '🙏'];

/// 서버 등록부의 조직 사용자 정의 반응(`GET /api/teams/chat/custom-reactions`) — 앱이 떠 있는 동안 한 번만 읽는다(실패는 담지 않아 다음에 다시)
Future<List<TeamsReaction>>? _registeredReactions;
Future<List<TeamsReaction>> registeredTeamsReactions(ApiClient api) => _registeredReactions ??= () async {
      try {
        final j = await api.getJson('/api/teams/chat/custom-reactions');
        return [
          for (final r in j is Map && j['reactions'] is List ? j['reactions'] as List : const [])
            if (r is Map && r['type'] is String && r['emoji'] is String && r['image'] is String && (r['image'] as String).startsWith('/api/teams/chat/custom-reactions?')) TeamsReaction(r['type'] as String, r['emoji'] as String, const [], const [], image: r['image'] as String),
        ];
      } catch (_) {
        _registeredReactions = null;
        return <TeamsReaction>[];
      }
    }();

@visibleForTesting
void resetRegisteredTeamsReactions() => _registeredReactions = null;

/// 내 반응 하나를 붙이거나 뗀 결과(응답 전에 먼저 보여 주고 5초 폴링이 실제 상태로 맞춘다)
List<TeamsReaction> toggleTeamsReaction(List<TeamsReaction> list, String type, String emoji, String me, bool on, {String? image}) {
  final out = [
    for (final r in list)
      if (r.type == type) TeamsReaction(r.type, r.emoji, [for (final u in r.userIds) if (u != me) u], [for (var i = 0; i < r.userIds.length; i++) if (r.userIds[i] != me) r.names[i]], image: r.image) else r,
  ];
  if (on) {
    final i = out.indexWhere((r) => r.type == type);
    if (i >= 0) {
      out[i] = TeamsReaction(type, out[i].emoji, [...out[i].userIds, me], [...out[i].names, '나'], image: out[i].image);
    } else {
      out.add(TeamsReaction(type, emoji, [me], const ['나'], image: image));
    }
  }
  return [for (final r in out) if (r.userIds.isNotEmpty) r];
}

class TeamsMsg {
  const TeamsMsg(this.id, this.fromId, this.fromName, this.text, this.at, this.files, [this.reactions = const [], this.markdown = '']);
  final String id, fromId, fromName, text;
  /// 원문 서식(문단·굵게·목록·링크·멘션) — 서버가 Teams HTML을 이스케이프한 마크다운으로 바꿔 준다. 비면 text
  final String markdown;
  final DateTime? at;
  final List<(String, String?)> files; // (이름, 주소)
  final List<TeamsReaction> reactions;
  TeamsMsg withReactions(List<TeamsReaction> r) => TeamsMsg(id, fromId, fromName, text, at, files, r, markdown);
  static TeamsMsg? fromJson(Object? j) {
    if (j is! Map || j['id'] == null) return null;
    final from = j['from'];
    return TeamsMsg(
      '${j['id']}',
      from is Map ? '${from['id'] ?? ''}' : '',
      from is Map ? '${from['name'] ?? ''}' : '',
      '${j['text'] ?? ''}'.trim(),
      DateTime.tryParse('${j['createdAt'] ?? ''}'),
      [for (final a in j['attachments'] is List ? j['attachments'] as List : const []) if (a is Map) ('${a['name'] ?? '첨부'}', a['url'] is String ? a['url'] as String : null)],
      [
        for (final r in j['reactions'] is List ? j['reactions'] as List : const [])
          if (r is Map && r['type'] is String)
            TeamsReaction('${r['type']}', '${r['emoji'] ?? r['type']}', [for (final u in r['users'] is List ? r['users'] as List : const []) if (u is Map) '${u['id'] ?? ''}'], [for (final u in r['users'] is List ? r['users'] as List : const []) if (u is Map) '${u['name'] ?? ''}'],
                image: r['image'] is String && (r['image'] as String).startsWith('/api/teams/chat/image?') ? r['image'] as String : null),
      ],
      j['markdown'] is String ? (j['markdown'] as String).trim() : '',
    );
  }
}

String _kst(DateTime t, {bool dateIfOld = false}) {
  final k = t.toUtc().add(const Duration(hours: 9));
  final now = DateTime.now().toUtc().add(const Duration(hours: 9));
  final hm = '${k.hour.toString().padLeft(2, '0')}:${k.minute.toString().padLeft(2, '0')}';
  if (!dateIfOld || (k.year == now.year && k.month == now.month && k.day == now.day)) return hm;
  return '${k.month}/${k.day}';
}

String _err(Object e) => e is ApiException ? e.message : '$e';

class TeamsChatList extends ConsumerStatefulWidget {
  const TeamsChatList({super.key});
  @override
  ConsumerState<TeamsChatList> createState() => _TeamsChatListState();
}

class _TeamsChatListState extends ConsumerState<TeamsChatList> {
  late Future<({String? meId, List<TeamsChat> chats, bool ready})> _future = _load();
  Timer? _poll;

  /// 목록 주기 갱신 — Teams는 실시간 신호가 없다. 대화방 안(5초)보다 느슨하게, 다 읽은 뒤에만 바꿔 끼운다(실패는 조용히).
  static const listEvery = Duration(seconds: 30);

  @override
  void initState() {
    super.initState();
    _poll = Timer.periodic(listEvery, (_) async {
      if (!appInFront()) return;
      try {
        final d = await _load();
        if (mounted) setState(() { _future = Future.value(d); });
      } catch (_) {}
    });
  }

  @override
  void dispose() {
    _poll?.cancel();
    super.dispose();
  }

  Future<({String? meId, List<TeamsChat> chats, bool ready})> _load() async {
    final j = await ref.read(apiClientProvider).getJson('/api/teams/chat');
    if (j is! Map || j['hasChatScope'] != true) return (meId: null, chats: <TeamsChat>[], ready: false);
    final chats = [
      for (final x in j['chats'] is List ? j['chats'] as List : const [])
        if (x is Map) TeamsChat('${x['id']}', '${x['topic'] ?? ''}', x['type'] == 'group', DateTime.tryParse('${x['lastUpdated'] ?? ''}'), members: [for (final n in x['members'] is List ? x['members'] as List : const []) '$n'], preview: '${x['preview'] ?? ''}', peerId: '${x['peerId'] ?? ''}'),
    ];
    return (meId: j['meId'] as String?, chats: chats, ready: true);
  }

  Future<void> _refresh() async {
    setState(() { _future = _load(); });
    await _future.catchError((_) => (meId: null, chats: <TeamsChat>[], ready: true));
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: BrandHeader(compact: WidgetChrome.of(context), title: 'Teams 채팅', onRefresh: _refresh, actions: [
          // 앱 메신저 위젯과 같은 자리·같은 검색 화면 구성
          IconButton(
            icon: const Icon(Icons.search),
            tooltip: '검색',
            onPressed: () async {
              final d = await _future.catchError((_) => (meId: null, chats: <TeamsChat>[], ready: false));
              if (!context.mounted) return;
              await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => TeamsSearchScreen(chats: d.chats, meId: d.meId ?? '')));
              if (mounted) await _refresh();
            },
          ),
          // 전체 화면 Teams 채팅(웹 /teams/chat)으로 — 공지·Confluence 위젯의 '더 보기'와 같은 자리
          TextButton(onPressed: () => context.push(teamsRoute), child: const Text('더 보기')),
        ]),
        body: FutureBuilder(
          future: _future,
          builder: (context, snap) {
            if (snap.connectionState == ConnectionState.waiting && !snap.hasData) return const Center(child: CircularProgressIndicator());
            if (snap.hasError) return Center(child: Padding(padding: const EdgeInsets.all(24), child: Text('불러오지 못했습니다: ${_err(snap.error!)}', textAlign: TextAlign.center)));
            final d = snap.data!;
            if (!d.ready) return Center(child: Padding(padding: const EdgeInsets.all(24), child: Text('웹 설정에서 Microsoft 계정을 연결(채팅 권한 포함)하면 Teams 채팅을 볼 수 있습니다.', textAlign: TextAlign.center, style: TextStyle(color: Brand.muted))));
            if (d.chats.isEmpty) return Center(child: Text('채팅이 없습니다', style: TextStyle(color: Brand.muted)));
            return ListView.separated(
              itemCount: d.chats.length,
              separatorBuilder: (_, _) => const Divider(height: 1),
              itemBuilder: (_, i) {
                final c = d.chats[i];
                return ListTile(
                  dense: true, // 다른 위젯과 같은 글꼴
                  leading: c.peerId.isNotEmpty ? TeamsAvatar(userId: c.peerId, name: c.topic) : Icon(c.group ? Icons.groups_outlined : Icons.person_outline, color: Brand.faint),
                  title: Text(c.topic.isEmpty ? '(제목 없음)' : c.topic, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                  // 메신저 위젯과 같은 마지막 대화 한 줄
                  subtitle: c.preview.isEmpty ? null : Text(c.preview, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: Brand.muted, fontSize: 12)),
                  trailing: c.at == null ? null : Text(_kst(c.at!, dateIfOld: true), style: TextStyle(fontSize: 12, color: Brand.muted)),
                  onTap: () async {
                    await Navigator.of(context).push<void>(MaterialPageRoute(builder: (_) => TeamsChatRoom(chat: c, meId: d.meId ?? '')));
                    if (mounted) await _refresh(); // 보낸 대화가 위로 오도록
                  },
                );
              },
            );
          },
        ),
      );
}

class TeamsChatRoom extends ConsumerStatefulWidget {
  const TeamsChatRoom({super.key, required this.chat, required this.meId, this.focusMsgId});
  final TeamsChat chat;
  final String meId;
  final String? focusMsgId; // 검색에서 고른 메시지 — 처음 한 번 그 자리로 옮기고 형광 노랑
  @override
  ConsumerState<TeamsChatRoom> createState() => _TeamsChatRoomState();
}

class _TeamsChatRoomState extends ConsumerState<TeamsChatRoom> {
  final _input = TextEditingController();
  List<TeamsMsg>? _msgs; // 오래된 것부터
  Object? _error;
  bool _sending = false;
  final _pending = <PickedFile>[]; // 보낼 그림·파일
  final _uploaded = Expando<String>(); // 이미 올린 파일 → driveItem id(보내기가 실패해 다시 보낼 때 또 올리지 않게)
  Timer? _poll;
  final _focusKey = GlobalKey();
  bool _focused = false;
  final _inputFocus = FocusNode();
  bool _pulling = false; // 새 메시지 가져오기가 이미 진행 중이면 겹쳐 부르지 않는다

  ApiClient get _api => ref.read(apiClientProvider);

  @override
  void initState() {
    super.initState();
    _load();
    _poll = Timer.periodic(const Duration(seconds: 5), (_) { if (appInFront()) _pull(); }); // 웹 /teams/chat과 같은 5초 폴링(창이 앞에 있을 때만)
    // 답하려고 입력칸을 누르면 5초를 기다리지 않고 바로 새 메시지를 가져온다(방금 받은 직후라도)
    _inputFocus.addListener(() {
      if (_inputFocus.hasFocus) _pull();
    });
  }

  Future<void> _pull() async {
    if (_pulling) return;
    _pulling = true;
    try {
      await _load(since: true);
    } finally {
      _pulling = false;
    }
  }

  @override
  void dispose() {
    _poll?.cancel();
    _inputFocus.dispose();
    _input.dispose();
    super.dispose();
  }

  Future<void> _load({bool since = false}) async {
    final last = since ? _msgs?.map((m) => m.at).whereType<DateTime>().fold<DateTime?>(null, (a, b) => a == null || b.isAfter(a) ? b : a) : null;
    if (since && last == null) since = false; // 빈 채팅·첫 로드 실패면 기준이 없으니 전체를 다시 읽는다(첫 메시지·복구도 반영)
    try {
      final j = await _api.getJson('/api/teams/chat/messages', query: {'chat': widget.chat.id, if (last != null) 'since': last.toUtc().toIso8601String()});
      final got = [for (final x in j is Map && j['messages'] is List ? j['messages'] as List : const []) ?TeamsMsg.fromJson(x)];
      if (!mounted) return;
      setState(() {
        _error = null;
        if (!since) {
          _msgs = got;
        } else if (got.isNotEmpty) {
          final byId = {for (final m in _msgs ?? const <TeamsMsg>[]) m.id: m, for (final m in got) m.id: m}; // 수정된 메시지는 갈아끼움
          _msgs = byId.values.toList()..sort((a, b) => (a.at ?? DateTime(0)).compareTo(b.at ?? DateTime(0)));
        }
      });
      if (widget.focusMsgId != null && !_focused) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          final ctx = _focusKey.currentContext;
          if (ctx != null) {
            _focused = true;
            Scrollable.ensureVisible(ctx, alignment: 0.5, duration: const Duration(milliseconds: 300));
          }
        });
      }
    } catch (e) {
      if (mounted && !since) setState(() => _error = e); // 폴링 실패는 조용히(다음 회차에 다시)
    }
  }

  /// 반응 붙이기·떼기 — 먼저 화면에 반영하고, 실패하면 되돌린다
  Future<void> _react(TeamsMsg m, String type, String emoji, bool on, {String? image}) async {
    // 실패하면 요청 전 상태로(뒤집기 대신 — 그사이 폴링으로 바뀐 상태를 틀지 않게)
    final before = (_msgs ?? const <TeamsMsg>[]).where((x) => x.id == m.id).firstOrNull?.reactions ?? const <TeamsReaction>[];
    void set(List<TeamsReaction> Function(TeamsMsg x) f) => setState(() {
          _msgs = [for (final x in _msgs ?? const <TeamsMsg>[]) x.id == m.id ? x.withReactions(f(x)) : x];
        });
    set((x) => toggleTeamsReaction(x.reactions, type, emoji, widget.meId, on, image: image));
    try {
      await _api.postJson('/api/teams/chat/reaction', {'chat': widget.chat.id, 'message': m.id, 'reaction': type, 'on': on});
    } catch (e) {
      if (!mounted) return;
      set((_) => before);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('반응을 ${on ? '붙이지' : '떼지'} 못했습니다: ${_err(e)}')));
    }
  }

  /// 😊+ 단추 바로 옆에 붙는 작은 고르기 창(6칸 × 2줄, 칸 28px) — 아래 시트는 위젯에서 너무 컸다
  Future<void> _pickReaction(TeamsMsg m, BuildContext anchor) async {
    final box = anchor.findRenderObject() as RenderBox?;
    final screen = MediaQuery.sizeOf(context);
    final at = box == null ? Offset.zero : box.localToGlobal(Offset.zero);
    // 구분선 아래 사용자 정의 반응 — 서버 등록부(조직에서 본 것 전부) + 이 대화에 방금 보인 것(등록 전일 수 있다), 이름이 같으면 하나
    final registered = await registeredTeamsReactions(_api);
    if (!mounted) return;
    final byName = <String, TeamsReaction>{};
    for (final r in [...registered, for (final x in _msgs ?? const <TeamsMsg>[]) ...x.reactions.where((r) => r.type.contains(';') && r.image != null)]) {
      byName.putIfAbsent(r.emoji, () => r); // 등록부 먼저
    }
    final customList = byName.values.toList();
    final customRows = (customList.length / 6).ceil().clamp(0, 5); // 5줄을 넘으면 그 안에서 스크롤
    const cell = 28.0, w = cell * 6 + 8;
    final h = cell * 2 + (customList.isEmpty ? 0 : 9 + cell * customRows) + 8;
    final left = (at.dx + (box?.size.width ?? 0) / 2 - w / 2).clamp(4.0, screen.width - w - 4);
    final top = at.dy - h - 2 < 4 ? at.dy + (box?.size.height ?? 0) + 2 : at.dy - h - 2; // 위에 붙이고, 자리가 없으면 아래
    final picked = await showDialog<String>(
      context: context,
      barrierColor: Colors.transparent,
      builder: (ctx) => Stack(children: [
        Positioned(
          left: left,
          top: top,
          child: Material(
            elevation: 4,
            color: Brand.surface,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.all(4),
              child: SizedBox(
                width: cell * 6,
                child: Column(mainAxisSize: MainAxisSize.min, children: [Wrap(children: [
                  for (final e in teamsReactionChoices)
                    InkWell(
                      borderRadius: BorderRadius.circular(6),
                      onTap: () => Navigator.of(ctx).pop(e),
                      child: SizedBox(width: cell, height: cell, child: Center(child: Text(e, style: const TextStyle(fontSize: 17)))),
                    ),
                ]),
                if (customList.isNotEmpty) ...[
                  Divider(height: 9, thickness: 1, color: Brand.line),
                  SizedBox(
                    height: cell * customRows,
                    child: SingleChildScrollView(
                      child: Wrap(children: [
                        for (final r in customList)
                          InkWell(
                            borderRadius: BorderRadius.circular(6),
                            onTap: () => Navigator.of(ctx).pop(r.type),
                            child: Tooltip(message: r.emoji, child: SizedBox(width: cell, height: cell, child: Center(child: TeamsImage(path: r.image!, fallback: TextStyle(fontSize: 11, color: Brand.navy), square: 20, label: r.emoji)))),
                          ),
                      ]),
                    ),
                  ),
                ],
                ]),
              ),
            ),
          ),
        ),
      ]),
    );
    if (picked == null || !mounted) return;
    final c = customList.where((r) => r.type == picked).firstOrNull;
    if (c != null) return _react(m, c.type, c.emoji, !m.reactions.any((r) => r.type == c.type && r.userIds.contains(widget.meId)), image: c.image);
    // 같은 그림이 옛 이름(like)·유니코드 두 묶음일 수 있다 — 떼기는 내가 붙인 묶음의 값으로
    final same = [for (final r in m.reactions) if (r.emoji == picked && r.type != 'custom') r];
    final mine = same.where((r) => r.userIds.contains(widget.meId)).firstOrNull;
    await _react(m, (mine ?? same.firstOrNull)?.type ?? picked, picked, mine == null);
  }

  Future<void> _attach() async {
    final picked = await ref.read(teamsAttachPickerProvider)();
    if (picked.isNotEmpty && mounted) setState(() => _pending.addAll(picked.take(14 - _pending.length)));
  }

  Future<void> _send() async {
    final text = _input.text.trim();
    if ((text.isEmpty && _pending.isEmpty) || _sending) return;
    setState(() => _sending = true);
    try {
      // 그림(합계 3MB·4장)은 본문 그림, 나머지는 내 OneDrive에 직접 올려 첨부(웹 /teams/chat과 같은 규칙)
      final split = splitTeamsAttachments(_pending);
      final images = [for (final f in split.images) {'type': teamsInlineImageType(f.name), 'data': base64Encode(await f.read())}];
      final files = <String>[];
      for (final f in split.files) {
        final done = _uploaded[f.read];
        if (done != null) {
          files.add(done);
          continue;
        }
        final u = await _api.postJson('/api/teams/chat/upload', {'name': f.name, 'size': f.size}) as Map;
        final id = await uploadTeamsFile(ref.read(teamsUploadHttpProvider), u['uploadUrl'] as String, await f.read());
        _uploaded[f.read] = id;
        files.add(id);
      }
      final r = await _api.postJson('/api/teams/chat/messages', {'chat': widget.chat.id, 'text': text, if (images.isNotEmpty) 'images': images, if (files.isNotEmpty) 'files': files});
      if (!mounted) return;
      _input.clear();
      setState(_pending.clear);
      final warning = r is Map ? r['warning'] : null;
      if (warning is String) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(warning)));
      await _load();
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('보내지 못했습니다: ${_err(e)}')));
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final msgs = _msgs;
    return Scaffold(
      appBar: BrandHeader(compact: WidgetChrome.of(context), title: widget.chat.topic.isEmpty ? '(제목 없음)' : widget.chat.topic, showBack: true, onRefresh: _load, actions: [
        // 홈 위젯 안이면 이 대화를 전체 화면 Teams 채팅(웹 /teams/chat — 목록+대화)으로. 위젯은 목록으로 돌려 둔다
        if (WidgetChrome.of(context)) IconButton(
          tooltip: '전체 화면',
          icon: const Icon(Icons.open_in_full, size: 20),
          onPressed: () {
            final router = GoRouter.of(context);
            Navigator.of(context).pop();
            router.push('/web?path=${Uri.encodeComponent('/teams/chat?chat=${Uri.encodeComponent(widget.chat.id)}')}');
          },
        ),
      ]),
      body: Column(children: [
        Expanded(
          child: _error != null && msgs == null
              ? Center(child: Padding(padding: const EdgeInsets.all(24), child: Text('불러오지 못했습니다: ${_err(_error!)}', textAlign: TextAlign.center)))
              : msgs == null
                  ? const Center(child: CircularProgressIndicator())
                  : msgs.isEmpty
                      ? Center(child: Text('대화가 없습니다', style: TextStyle(color: Brand.muted)))
                      : CopySelectionArea(child: _list(msgs)),
        ),
        _composer(),
      ]),
    );
  }

  /// 맨 아래(최신)부터. 찾아갈 메시지가 있으면 모든 줄을 미리 그린다 — 화면 밖 줄은 그려지지 않아 그 자리로 옮길 수 없다(메신저와 같은 방식)
  Widget _list(List<TeamsMsg> msgs) {
    Widget item(int i) {
      final m = msgs[msgs.length - 1 - i];
      final prev = msgs.length - 2 - i < 0 ? null : msgs[msgs.length - 2 - i];
      final mine = m.fromId.isNotEmpty && m.fromId == widget.meId;
      final sameAuthor = prev != null && prev.fromId == m.fromId;
      final focus = widget.focusMsgId != null && m.id == widget.focusMsgId;
      final row = LayoutBuilder(builder: (context, box) => _bubble(m, mine, !mine && !sameAuthor, box.maxWidth * 0.8));
      return focus ? DecoratedBox(key: _focusKey, decoration: BoxDecoration(color: const Color(0xFFFFE58F), borderRadius: BorderRadius.circular(8)), child: row) : row;
    }
    return widget.focusMsgId != null
        ? SingleChildScrollView(reverse: true, padding: const EdgeInsets.all(12), child: Column(children: [for (var i = msgs.length - 1; i >= 0; i--) item(i)]))
        : ListView.builder(reverse: true, padding: const EdgeInsets.all(12), itemCount: msgs.length, itemBuilder: (_, i) => item(i));
  }

  /// 원문 서식 — 글 선택은 바깥 SelectionArea가 맡는다. 그림은 본문 그림 중계 주소(/api/teams/chat/image)만 불러오고(그 밖은 [이미지] 글), 링크는 http(s)·mailto만 바깥 앱으로
  Widget _markdown(String data, Color fg) {
    final base = TextStyle(color: fg, height: 1.4, fontSize: 14);
    return MarkdownBody(
      data: data,
      styleSheet: MarkdownStyleSheet(
        p: base,
        listBullet: base,
        strong: const TextStyle(fontWeight: FontWeight.w700),
        code: base.copyWith(fontFamily: 'monospace', fontSize: 13, backgroundColor: fg.withValues(alpha: 0.12)),
        codeblockDecoration: BoxDecoration(color: fg.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(6)),
        a: base.copyWith(decoration: TextDecoration.underline),
        blockSpacing: 6,
      ),
      imageBuilder: (uri, _, alt) => uri.path == '/api/teams/chat/image' && !uri.hasScheme
          ? TeamsImage(path: uri.toString(), fallback: base)
          : Text('[이미지]', style: base),
      onTapLink: (_, href, _) {
        final u = href == null ? null : Uri.tryParse(href);
        if (u != null && (u.scheme == 'https' || u.scheme == 'http' || u.scheme == 'mailto')) launchUrl(u, mode: LaunchMode.externalApplication);
      },
    );
  }

  Widget _bubble(TeamsMsg m, bool mine, bool showName, double maxW) {
    final fg = mine ? Colors.white : Brand.navy;
    final bubble = Container(
      margin: const EdgeInsets.symmetric(vertical: 2),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      constraints: BoxConstraints(maxWidth: maxW),
      decoration: BoxDecoration(color: mine ? Brand.botViolet : Brand.blueTint, borderRadius: BorderRadius.circular(14)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        if (m.markdown.isNotEmpty) _markdown(m.markdown, fg) else if (m.text.isNotEmpty) Text(m.text, style: TextStyle(color: fg, height: 1.4)),
        for (final (name, url) in m.files)
          InkWell(
            onTap: url == null ? null : () => launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication),
            child: Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.attach_file, size: 14, color: fg),
                Flexible(child: Text(name, style: TextStyle(color: fg, decoration: url == null ? null : TextDecoration.underline))),
              ]),
            ),
          ),
        if (m.text.isEmpty && m.files.isEmpty) Text('(내용 없음)', style: TextStyle(color: fg, fontStyle: FontStyle.italic)),
      ]),
    );
    final stamp = Column(mainAxisSize: MainAxisSize.min, children: [
      // 반응 붙이기 — 글자 선택(SelectionArea)과 겹치지 않게 길게 누르기 대신 작은 단추
      Builder(builder: (anchor) => IconButton(
        onPressed: () => _pickReaction(m, anchor),
        tooltip: '반응 붙이기',
        iconSize: 16,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
        icon: Icon(Icons.add_reaction_outlined, color: Brand.faint),
      )),
      Padding(padding: const EdgeInsets.only(bottom: 2), child: Text(m.at == null ? '' : _kst(m.at!, dateIfOld: true), style: TextStyle(fontSize: 10, color: Brand.faint))),
    ]);
    final column = Column(crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start, children: [
        if (showName && m.fromName.isNotEmpty) Padding(padding: const EdgeInsets.only(left: 4, top: 6), child: Text(m.fromName, style: TextStyle(fontSize: 11, color: Brand.muted))),
        Row(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: mine ? [stamp, const SizedBox(width: 4), Flexible(child: bubble)] : [Flexible(child: bubble), const SizedBox(width: 4), stamp],
        ),
        if (m.reactions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 2, bottom: 4),
            child: Wrap(spacing: 4, runSpacing: 4, children: [
              for (final r in m.reactions) _reactionChip(m, r),
            ]),
          ),
      ]);
    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      // 상대 말은 왼쪽에 Teams 사진(메신저와 같은 자리) — 같은 사람이 이어 쓴 줄은 자리만 비운다
      child: mine ? column : Row(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        showName ? Padding(padding: const EdgeInsets.only(top: 6, right: 6), child: TeamsAvatar(userId: m.fromId, name: m.fromName)) : const SizedBox(width: 38),
        Flexible(child: column),
      ]),
    );
  }

  Widget _reactionChip(TeamsMsg m, TeamsReaction r) {
    final minePick = r.userIds.contains(widget.meId);
    final names = [for (var i = 0; i < r.userIds.length; i++) r.userIds[i] == widget.meId ? '나' : r.names[i]].where((n) => n.isNotEmpty).join(', ');
    final chip = InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: r.type == 'custom' ? null : () => _react(m, r.type, r.emoji, !minePick, image: r.image), // 남의 반응을 누르면 같이 붙이고, 내 것이면 뗀다(Teams와 같다). ID 없는 사용자 정의 반응(custom)은 보기만
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: minePick ? Brand.blueTint : Brand.surface,
          border: Border.all(color: minePick ? Brand.blue : Brand.line),
          borderRadius: BorderRadius.circular(12),
        ),
        child: r.image == null
            ? Text('${r.emoji} ${r.userIds.length}', style: TextStyle(fontSize: 12, color: Brand.navy))
            : Row(mainAxisSize: MainAxisSize.min, children: [
                TeamsImage(path: r.image!, fallback: TextStyle(fontSize: 12, color: Brand.navy), square: 16, label: r.emoji),
                const SizedBox(width: 4),
                Text('${r.userIds.length}', style: TextStyle(fontSize: 12, color: Brand.navy)),
              ]),
      ),
    );
    final tip = [if (r.emoji.startsWith(':')) r.emoji, if (names.isNotEmpty) names].join(' · ');
    return Semantics(button: r.type != 'custom', label: '${r.emoji} ${r.userIds.length}명', child: tip.isEmpty ? chip : Tooltip(message: tip, child: chip));
  }

  Widget _composer() => SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (_pending.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Wrap(spacing: 6, runSpacing: 6, children: [
                    for (final (i, f) in _pending.indexed)
                      InputChip(
                        avatar: Icon(teamsInlineImageType(f.name) != null ? Icons.image_outlined : Icons.insert_drive_file_outlined, size: 16),
                        label: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 200), child: Text(f.name, overflow: TextOverflow.ellipsis)),
                        visualDensity: VisualDensity.compact,
                        deleteButtonTooltipMessage: '빼기',
                        onDeleted: _sending ? null : () => setState(() => _pending.removeAt(i)),
                      ),
                  ]),
                ),
              ),
            Row(children: [
              IconButton(tooltip: '그림·파일 첨부', onPressed: _sending ? null : _attach, icon: const Icon(Icons.attach_file, size: 20)),
              Expanded(
                child: TextField(
                  controller: _input,
                  focusNode: _inputFocus,
                  minLines: 1,
                  maxLines: 4,
                  textInputAction: TextInputAction.send,
                  onSubmitted: (_) => _send(),
                  onEditingComplete: () {}, // 보낸 뒤에도 입력창 포커스 유지
                  decoration: InputDecoration(hintText: '메시지', border: OutlineInputBorder(borderRadius: BorderRadius.circular(22)), contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10)),
                ),
              ),
              const SizedBox(width: 8),
              IconButton.filled(onPressed: _sending ? null : _send, icon: _sending ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)) : const Icon(Icons.send, size: 20)),
            ]),
          ]),
        ),
      );
}

/// Teams 검색 — 앱 메신저 검색(MessengerSearchScreen)과 같은 구성: 대화방(이름·구성원, 내 최근 채팅 목록에서) + 대화 내용(서버 Microsoft 검색).
/// 대화 내용은 2자부터. 검색 권한이 없는 연결이면 서버가 '다시 연결' 안내 문구를 돌려준다(웹 설정 → Microsoft 계정 다시 연결).
class TeamsSearchScreen extends ConsumerStatefulWidget {
  const TeamsSearchScreen({super.key, required this.chats, required this.meId});
  final List<TeamsChat> chats;
  final String meId;
  @override
  ConsumerState<TeamsSearchScreen> createState() => _TeamsSearchScreenState();
}

class _TeamsSearchScreenState extends ConsumerState<TeamsSearchScreen> {
  final _q = TextEditingController();
  String? _word;
  Future<List<TeamsHit>>? _future;

  @override
  void dispose() {
    _q.dispose();
    super.dispose();
  }

  void _run() {
    final word = _q.text.trim();
    if (word.isEmpty) return;
    setState(() {
      _word = word;
      _future = word.length < 2 ? Future.value(const <TeamsHit>[]) : _search(word);
    });
  }

  Future<List<TeamsHit>> _search(String word) async {
    final j = await ref.read(apiClientProvider).getJson('/api/teams/chat/search', query: {'q': word});
    return [
      for (final x in j is Map && j['hits'] is List ? j['hits'] as List : const [])
        if (x is Map) TeamsHit('${x['id'] ?? ''}', '${x['chatId'] ?? ''}', '${x['from'] ?? ''}', '${x['snippet'] ?? ''}', DateTime.tryParse('${x['createdAt'] ?? ''}')),
    ];
  }

  TeamsChat? _chat(String id) {
    for (final c in widget.chats) {
      if (c.id == id) return c;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: BrandHeader(compact: WidgetChrome.of(context), title: 'Teams 검색', showBack: true),
        body: Column(children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: TextField(
              controller: _q,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onSubmitted: (_) => _run(),
              decoration: InputDecoration(
                hintText: '대화방 이름 · 대화 내용',
                prefixIcon: const Icon(Icons.search),
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(22)),
                suffixIcon: IconButton(icon: const Icon(Icons.arrow_forward), onPressed: _run),
              ),
            ),
          ),
          Expanded(child: _results()),
        ]),
      );

  Widget _results() {
    final word = _word;
    final f = _future;
    if (word == null || f == null) return Center(child: Text('검색어를 입력하세요', style: TextStyle(color: Brand.muted)));
    final needle = word.toLowerCase();
    final rooms = [for (final c in widget.chats) if (c.topic.toLowerCase().contains(needle) || c.members.any((n) => n.toLowerCase().contains(needle))) c];
    return FutureBuilder<List<TeamsHit>>(
      future: f,
      builder: (context, snap) {
        final waiting = snap.connectionState == ConnectionState.waiting && !snap.hasData;
        final hits = snap.data ?? const <TeamsHit>[];
        if (!waiting && !snap.hasError && rooms.isEmpty && hits.isEmpty) {
          return Center(child: Text(word.length < 2 ? '결과가 없습니다 (대화 내용은 2자 이상으로 찾습니다)' : '결과가 없습니다', style: TextStyle(color: Brand.muted)));
        }
        return ListView(children: [
          if (rooms.isNotEmpty) ...[
            _header('대화방 ${rooms.length}'),
            for (final c in rooms)
              _row(
                title: c.topic.isEmpty ? '(제목 없음)' : c.topic,
                body: Text(c.group ? '${c.members.length}명 · ${c.members.join(', ')}' : '1:1', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: Brand.muted)),
                onTap: () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => TeamsChatRoom(chat: c, meId: widget.meId))),
              ),
          ],
          if (waiting) const Padding(padding: EdgeInsets.all(24), child: Center(child: CircularProgressIndicator())),
          if (snap.hasError) Padding(padding: const EdgeInsets.fromLTRB(16, 16, 16, 4), child: Text(_err(snap.error!), style: TextStyle(fontSize: 13, color: Brand.danger))),
          if (hits.isNotEmpty) ...[
            _header('대화 내용 ${hits.length}'),
            for (final h in hits)
              _row(
                title: _chat(h.chatId)?.topic ?? '최근 50개 밖의 대화',
                body: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                  Text(h.snippet.isEmpty ? '(요약 없음)' : h.snippet, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                  Text([if (h.from.isNotEmpty) h.from, if (h.at != null) '${h.at!.toUtc().add(const Duration(hours: 9))}'.substring(0, 16), if (_chat(h.chatId) == null) 'Teams에서 확인'].join(' · '), style: TextStyle(fontSize: 11, color: Brand.muted)),
                ]),
                onTap: _chat(h.chatId) == null ? null : () => Navigator.of(context).push(MaterialPageRoute(builder: (_) => TeamsChatRoom(chat: _chat(h.chatId)!, meId: widget.meId, focusMsgId: h.id))),
              ),
          ],
        ]);
      },
    );
  }

  /// 결과 한 줄 — 왼쪽 칸 방 제목(고정 폭), 오른쪽 칸 내용(메신저 검색과 같다)
  Widget _row({required String title, required Widget body, VoidCallback? onTap}) => InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            SizedBox(width: 150, child: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: Brand.navy))),
            const SizedBox(width: 12),
            Expanded(child: body),
          ]),
        ),
      );

  Widget _header(String t) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
        child: Text(t, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Brand.muted)),
      );
}

/// Teams 본문 그림 — 우리 서버가 본인 Microsoft 권한으로 중계한 바이트를 그린다. 누르면 크게(확대·이동).
/// 받은 그림(바이트·원래 크기)은 바이트 합계 상한 안에서 최근 것만 메모리에 둔다 — 5초 폴링이나 새 메시지로 말풍선이
/// 다시 그려져도 다시 받거나 스피너로 돌아가지 않는다.
/// Teams 프로필 사진(서버 `/api/teams/chat/photo/{id}` — 받아 둔 사본, 하루마다 새로 받음). 없거나 실패하면 이름 머리글자.
class TeamsAvatar extends ConsumerStatefulWidget {
  const TeamsAvatar({super.key, required this.userId, required this.name, this.size = 32});
  final String userId, name;
  final double size;
  static final _missing = <String, DateTime>{}; // 사진을 못 받은 사람 → 그때 시각. 10분 동안 다시 묻지 않는다(목록 갱신마다 404 반복 방지)
  @override
  ConsumerState<TeamsAvatar> createState() => _TeamsAvatarState();
}

class _TeamsAvatarState extends ConsumerState<TeamsAvatar> {
  Uint8List? _bytes;

  String get _path => '/api/teams/chat/photo/${widget.userId}';

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TeamsAvatar old) {
    super.didUpdateWidget(old);
    if (old.userId != widget.userId) _load();
  }

  void _load() {
    final path = _path;
    final hit = TeamsImage._done.remove(path);
    if (hit != null) TeamsImage._done[path] = hit; // 최근에 쓴 것을 뒤로(캐시가 차도 보이는 사진은 남게)
    _bytes = hit?.$1;
    final miss = TeamsAvatar._missing[widget.userId];
    if (_bytes != null || widget.userId.isEmpty || (miss != null && DateTime.now().difference(miss) < const Duration(minutes: 10))) return;
    final id = widget.userId;
    TeamsImage._fetch(ref.read(apiClientProvider), path).then((r) {
      if (mounted && _path == path) setState(() => _bytes = r.$1);
    }, onError: (Object _) { TeamsAvatar._missing[id] = DateTime.now(); });
  }

  @override
  Widget build(BuildContext context) {
    final b = _bytes;
    if (b == null) return InitialBadge(widget.name, size: widget.size, circle: true);
    final px = (widget.size * MediaQuery.devicePixelRatioOf(context)).round();
    return ClipOval(child: Image.memory(b, width: widget.size, height: widget.size, fit: BoxFit.cover, cacheWidth: px, gaplessPlayback: true, errorBuilder: (_, _, _) => InitialBadge(widget.name, size: widget.size, circle: true)));
  }
}

class TeamsImage extends ConsumerStatefulWidget {
  const TeamsImage({super.key, required this.path, required this.fallback, this.square, this.label = '[이미지]'});
  final String path;
  final TextStyle fallback;

  /// 정한 크기 정사각형 안에 작게(반응 칩) — 누르기·로딩 상자 없음
  final double? square;

  /// 못 그리면 대신 보일 글
  final String label;
  static const _maxCacheBytes = 40 * 1024 * 1024;
  static final _done = <String, (Uint8List, Size)>{}; // 받은 것(최근에 쓴 것이 뒤)
  static final _pending = <String, Future<(Uint8List, Size)>>{};

  static Future<(Uint8List, Size)> _fetch(ApiClient api, String path) => _pending[path] ??= () async {
        try {
          final b = await api.getBytes(path);
          final i = await decodeImageFromList(b); // 크기만 — 서식 글(WidgetSpan) 안에서 자리를 미리 잡으려고
          final r = (b, Size(i.width.toDouble(), i.height.toDouble()));
          i.dispose();
          _done[path] = r;
          var total = _done.values.fold<int>(0, (n, e) => n + e.$1.length);
          while (total > _maxCacheBytes && _done.length > 1) {
            total -= _done.remove(_done.keys.first)!.$1.length;
          }
          return r;
        } finally {
          unawaited(_pending.remove(path)); // 실패는 두지 않는다 — 다음에 다시 받는다
        }
      }();

  @override
  ConsumerState<TeamsImage> createState() => _TeamsImageState();
}

class _TeamsImageState extends ConsumerState<TeamsImage> {
  (Uint8List, Size)? _img;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(TeamsImage old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) _load();
  }

  void _load() {
    final path = widget.path;
    _error = null;
    _img = TeamsImage._done.remove(path);
    if (_img != null) {
      TeamsImage._done[path] = _img!; // 최근에 쓴 것을 뒤로
      return;
    }
    TeamsImage._fetch(ref.read(apiClientProvider), path).then((r) {
      if (mounted && widget.path == path) setState(() => _img = r);
    }, onError: (Object e) {
      if (mounted && widget.path == path) setState(() => _error = e);
    });
  }

  void _open(Uint8List b) => showDialog<void>(
        context: context,
        barrierColor: Colors.black87,
        builder: (ctx) => GestureDetector(
          onTap: () => Navigator.of(ctx).pop(),
          child: InteractiveViewer(maxScale: 5, child: Center(child: Image.memory(b, gaplessPlayback: true))),
        ),
      );

  @override
  Widget build(BuildContext context) {
    if (_error != null) return Text(widget.label, style: widget.fallback);
    final img = _img;
    final sq = widget.square;
    if (sq != null) {
      final dpr = MediaQuery.devicePixelRatioOf(context);
      return SizedBox.square(
        dimension: sq,
        child: img == null ? null : Image.memory(img.$1, fit: BoxFit.contain, gaplessPlayback: true, cacheWidth: (sq * dpr).round().clamp(1, img.$2.width.round()), errorBuilder: (_, _, _) => Text(widget.label, style: widget.fallback)),
      );
    }
    if (img == null) {
      return Container(
        width: 160,
        height: 100,
        margin: const EdgeInsets.symmetric(vertical: 2),
        decoration: BoxDecoration(color: widget.fallback.color?.withValues(alpha: 0.08), borderRadius: BorderRadius.circular(8)),
        child: const Center(child: SizedBox.square(dimension: 18, child: CircularProgressIndicator(strokeWidth: 2))),
      );
    }
    final (b, size) = img;
    final dpr = MediaQuery.devicePixelRatioOf(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: MouseRegion(
        cursor: SystemMouseCursors.zoomIn,
        child: GestureDetector(
          onTap: () => _open(b),
          // 최대 320×240·말풍선 폭 안에서 원래 비율(작은 그림은 키우지 않는다) — 폭이 줄어도 높이가 따라 줄어 빈 띠가 없다
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: size.width < 320 ? size.width : 320, maxHeight: size.height < 240 ? size.height : 240),
            child: AspectRatio(
              aspectRatio: size.width / size.height,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                // 말풍선에는 줄인 크기로만 풀어 둔다(크게 보기는 원본)
                child: Image.memory(b, fit: BoxFit.contain, gaplessPlayback: true, cacheWidth: (320 * dpr).round().clamp(1, size.width.round()), errorBuilder: (_, _, _) => Text(widget.label, style: widget.fallback)),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
