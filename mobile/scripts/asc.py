#!/usr/bin/env python3
"""App Store Connect API 호출 도우미 — release-mobile.sh store가 판매 중 버전을 읽을 때 쓴다. 키 값·토큰은 출력하지 않는다.

키: mobile/.env.release의 ASC_KEY_ID·ASC_ISSUER_ID + ~/.private_keys/AuthKey_<ID>.p8. 토큰은 매번 새로 만들고 파일에 남기지 않는다.
(2026-12-17 앱 사용 신청 스킬을 지우면서 이 부분만 옮겨 옴)
"""
import base64, json, os, subprocess, sys, time, urllib.error, urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
APP_ID = "6818983333"  # INNOGRID (com.innogrid.playground)
API = "https://api.appstoreconnect.apple.com"


def envval(key):
    for p in (ROOT / "mobile/.env.release", Path.home() / "Repos/inje-playground/mobile/.env.release"):
        if p.exists():
            v = ""
            for line in p.read_text(encoding="utf-8").splitlines():
                if line.startswith(key + "="):
                    v = line.split("=", 1)[1].strip().strip('"')
            if v:
                return v
    sys.exit(f"mobile/.env.release에 {key}가 없습니다.")


def token():
    kid, iss = envval("ASC_KEY_ID"), envval("ASC_ISSUER_ID")
    p8 = next((p for p in (Path.home() / f".private_keys/AuthKey_{kid}.p8", Path.home() / f"private_keys/AuthKey_{kid}.p8") if p.exists()), None)
    if not p8:
        sys.exit(f"~/.private_keys/AuthKey_{kid}.p8 가 없습니다.")
    b64 = lambda b: base64.urlsafe_b64encode(b).rstrip(b"=").decode()
    now = int(time.time())
    head = b64(json.dumps({"alg": "ES256", "kid": kid, "typ": "JWT"}).encode())
    body = b64(json.dumps({"iss": iss, "iat": now, "exp": now + 1200, "aud": "appstoreconnect-v1"}).encode())
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", str(p8)], input=f"{head}.{body}".encode(), capture_output=True, check=True).stdout
    i = 2; n = der[i + 1]; r = der[i + 2:i + 2 + n]; i += 2 + n; n = der[i + 1]; s = der[i + 2:i + 2 + n]
    sig = r.lstrip(b"\x00").rjust(32, b"\x00") + s.lstrip(b"\x00").rjust(32, b"\x00")
    return f"{head}.{body}.{b64(sig)}"


TOKEN = None


def call(method, path, data=None):
    global TOKEN
    TOKEN = TOKEN or token()
    req = urllib.request.Request(API + path, method=method, data=json.dumps(data).encode() if data is not None else None,
                                 headers={"Authorization": "Bearer " + TOKEN, **({"Content-Type": "application/json"} if data is not None else {})})
    try:
        with urllib.request.urlopen(req, timeout=60) as res:
            raw = res.read()
            return res.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as e:
        return e.code, {"error": e.read().decode(errors="replace")[:800]}
