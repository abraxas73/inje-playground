import 'package:flutter/widgets.dart';

/// 주기 폴링이 지금 서버를 부를지 — 앱 창이 앞에 있을 때(resumed)만. 창이 뒤로 가거나 가려진 동안은 건너뛰고 다음 주기에 다시 본다.
/// 사내 PC마다 데스크톱 앱이 종일 떠 있어 같은 회사 IP의 반복 요청이 Vercel 자동 방어(challenge)에 걸린 일(2026-12-24) 뒤로 넣었다.
/// 상태를 아직 모르면(null, 테스트 등) 앞에 있다고 본다.
bool appInFront() {
  final s = WidgetsBinding.instance.lifecycleState;
  return s == null || s == AppLifecycleState.resumed;
}
