# 앱별 호스트와 인증 중계 계약 v0 초안

2026-12-31. 기준 main: `11b0158055f2cfae4c0e63b251c4fd0814b56794`. #118과 #109/#111/#113/#115는 병합되었다. [포트 분리 계약](app-port-contract.ko.md)의 구체화이며 **명세만 추가한다. 아래 경로·설정·수명은 제안이고 구현되지 않았다.** 기존 v1 OpenAPI, 리스너, DNS, 방화벽을 변경하지 않는다. 앱별 호스트·일회용 코드 방향은 승인되었고 9절 세부 운영 값은 검토 대상이다.

## 1. 외부 접속 설정

운영자가 제어 출처 C와 앱별 출처 A를 명시적으로 등록한다. 요청 Host, 앱 매니페스트, 사용자 입력으로 외부 주소를 추측하지 않는다. 설정 변경은 기존 관리 승인·감사를 거치며 앱이 자기 호스트를 등록할 수 없다. 다음은 런타임 설정이 아닌 제안 형식이다.

```json
{
  "version": 0,
  "enabled": false,
  "control_origin": "https://control.example.net",
  "ingress": {"mode": "trusted_proxy", "peer_ips": ["127.0.0.1"], "forwarded": "single"},
  "apps": [{"id": "notes", "origin": "https://notes.example.org", "entry_path": "/apps/notes/"}]
}
```

제안 필드는 모두 필수이며 알 수 없는 필드는 거부한다. origin은 HTTPS, ASCII 정규화 호스트와 유효 포트만 허용하고 사용자 정보·경로·query·fragment·wildcard·trailing dot을 거부한다. 기본 443은 생략한 값과 동일하게 정규화한다. C와 모든 A는 host 자체가 서로 달라야 하며 하나의 host를 다른 포트로 재사용하지 않는다. entry_path는 해당 id의 고정 `/apps/<id>/`다. 중복 id/host, 다른 id의 경로, 미등록 Host는 거부한다. 임의 return URL은 받지 않는다.

첫 운영 버전은 HTTPS 역프록시 방식만 제안한다. 앱 backend는 새 전용 Unix 소켓 또는 명시적인 비공개 리스너를 쓰되 기존 L(로컬 권한 API)에 공개 트래픽을 전달하지 않는다. 물리 주소/소켓 이름은 구현 PR에서 정한다. DNS A/AAAA, 인증서 발급·갱신, 프록시 외부 443, VM NAT와 방화벽은 운영자 제공이며 자동 개방하지 않는다. TLS/DNS/설정 확인 실패 시 해당 앱을 제공하지 않고 C 경로로 fallback하지 않는다. 인증서 없는 HTTP/IP-only 접근은 이번 계약의 공개 앱 기능 대상이 아니다. 앱별 `expose: true`도 별도로 필요하다.

## 2. 호스트와 쿠키 경계

비신뢰 앱과 C, 그리고 비신뢰 앱끼리는 **서로 다른 등록 가능 도메인**을 기본 제안한다. 예시는 C=`control.example.net`, 앱=`notes.example.org`, 다른 앱=`tasks.example.com`이다. 같은 부모 아래 서브도메인만 나누면 DOM 출처는 다르지만 앱 JavaScript가 부모 Domain 쿠키를 만들 수 있다. 중계가 Set-Cookie를 필터해도 document.cookie는 필터할 수 없다. 따라서 sibling host 배치는 신뢰 앱의 별도 호환 모드로만 후속 승인하며 쿠키 완전 격리로 부르지 않는다. 도메인 공급 비용은 9절 결정 사항이다.

중계 세션은 `__Host-llmos_app_session=<opaque>; Path=/; Secure; HttpOnly; SameSite=Lax`를 사용한다. Domain 속성은 없다. 포트만으로 쿠키가 나뉘지 않으므로 같은 호스트 다른 포트에 비신뢰 서버를 두지 않는다. C는 기계 키/관리 토큰을 쿠키 인증으로 받지 않는다. 앱 응답의 예약 `__Host-llmos_` 쿠키 설정은 거부하고 중계 쿠키를 앱 요청에서 제거한다. 중복 예약 쿠키는 모호성을 해석하지 않고 401로 거부한다. 앱 자체 쿠키는 host-only, Secure를 강제하고 Domain 속성은 거부한다. 앱의 same-origin 악성 스크립트는 자기 사용자의 앱 기능을 호출할 수 있으며, 이 계약은 자기 앱의 XSS까지 해결하지 않는다.

쿠키 속성의 의미는 [MDN Set-Cookie](https://developer.mozilla.org/en-US/docs/Web/HTTP/Reference/Headers/Set-Cookie)를 따른다. 세션 쿠키가 브라우저 종료 시 반드시 사라진다고 가정하지 않고 서버 만료를 강제한다. 앱 서비스 워커는 인증 중계 경로를 가로챌 수 없도록 이번 버전에서는 등록을 금지한다(앱 응답 CSP `worker-src 'none'`, Service-Worker 요청 거부). 기존 워커가 남은 호스트는 정리 확인 전 재사용하지 않는다.

## 3. 브라우저 결합과 일회용 코드 흐름

교환 코드는 브라우저가 C에서 명시적으로 승인한 앱을 열기 위한 자격이다. 기계 키·관리/home/L 앱 토큰과 다르며 앱 서버에 전달하지 않는다. C에서의 발급은 유효한 기계 키와 정확한 C Origin을 모두 요구한다. 무키 모드에서도 발급을 익명 허용하지 않는다. 무키 운영자는 공개 앱 인증을 사용할 수 없고, 키를 설정해야 한다. 별도 사용자 계정 체계는 만들지 않으며 발급 주체는 기계 키의 세대다.

1. 사용자가 C에서 앱 열기를 누르면 미등록 주소가 아닌 설정의 A `GET /_llmos/auth/start`로 최상위 이동한다. 이 경로는 앱 코드 없이 중계 HTML만 제공한다. start는 256비트 난수 브라우저 nonce를 HttpOnly `__Host-llmos_app_boot` 쿠키(Secure, Path=/, SameSite=None, Max-Age=120)에 저장하고 공개 transaction id를 만든다. id는 인증 자격이 아니며 nonce는 URL/HTML에 내지 않는다. 서버는 transaction, nonce의 검증용 값, 앱 id, A, 설정 세대, 120초 만료를 연결한다.
2. 중계는 transaction id만 고정된 C의 인증 화면으로 전달한다. C는 기존 sessionStorage의 키로 서버에 앱/transaction을 조회·발급 요청한다. 사용자는 앱 id와 A를 확인하고 발급 버튼을 누른다. 외부 페이지의 링크만으로 자동 승인하지 않는다. 새 창 복사나 opener 통신 없이 같은 탭을 사용한다.
3. C는 서버에 등록된 transaction에 대해 코드 하나를 발급한다. 코드는 C의 메모리와 자동 제출 form의 POST body에만 잠시 존재하며 A `/_llmos/auth/exchange`로 최상위 POST한다. URL, fragment, Referer, 로그, 저장소에 코드를 넣지 않는다. C 응답은 no-store, no-referrer, 제한된 form-action과 frame-ancestors none을 사용한다.
4. A 중계는 정확한 Origin=C, 등록된 A, transaction, boot 쿠키 nonce와 코드 결합을 검사한다. 모든 조건이 맞으면 원자적으로 코드를 소비하고 새 앱 세션을 만든다. boot 쿠키를 지우고 고정 entry_path로 303한다. 앱 HTML과 코드 교환 경로는 분리한다. SameSite=None 쿠키가 브라우저 정책으로 차단되면 재시도 안내로 종료하며 nonce 검사 생략이나 URL 토큰으로 fallback하지 않는다.

새 start는 그 브라우저의 이전 pending transaction을 무효화한다. 다중 탭 로그인은 마지막 시도만 성공할 수 있으며 사용자가 다시 시작한다. 최초 교환은 C→A cross-site POST라 Lax boot 쿠키에 의존하지 않는다. 교환 후 Lax 세션은 최상위 GET에서 쓰이며 변경 요청에는 별도의 CSRF 검사가 필요하다.

## 4. HTTP 계약 초안

아래 경로는 예약 제안이며 현재 라우터의 지원을 뜻하지 않는다. 공통 오류 본문은 `{"error":{"code":"...","message":"..."}}`, 모든 인증 응답은 `Cache-Control: no-store`, `Referrer-Policy: no-referrer`다. 크기 상한은 요청 4 KiB, 초과 413이며 중복/알 수 없는 필드는 400이다.

| 입구·메서드·경로 | 입력 / 인증 | 성공 / 실패 |
|---|---|---|
| A GET `/_llmos/auth/start` | body 없음, 정확한 Host, 앱 expose/running 확인 | 200 중계 HTML/boot 쿠키; 미공개 404, 용량 초과 429 |
| C POST `/v1/llmos/app-web/codes` | JSON `app_id`, `transaction_id`; 기계 Bearer, Origin=C; transaction의 앱/A를 서버 조회 | 201 JSON `code`, `transaction_id`, `expires_in:30`, `exchange_url`; 무인증 401, 출처/권한 403, 무효 transaction 400, 미공개 404, 제한 429 |
| A POST `/_llmos/auth/exchange` | form-urlencoded `code`, `transaction_id`; Origin=C, boot 쿠키 | 303 고정 entry_path + 세션 쿠키; 코드/nonce/만료/사용됨 401 `invalid_exchange`, 잘못된 Origin 403 |
| A GET `/_llmos/auth/session` | 유효 세션 | 200 JSON `csrf_token`, `expires_in`, `app_id`; 없으면 401 |
| A POST `/_llmos/auth/logout` | 유효 세션, Origin=A, `X-LLMOS-CSRF` | 폐기 후 204, 쿠키 Max-Age=0; 무효 세션 401, CSRF 실패 403 |

exchange_url은 설정에서만 생성한다. start HTML은 고정 C 인증 화면으로 가는 링크를 제공하며 transaction id만 전한다. 인증 화면의 구현 경로는 `/app-auth`로 제안하며 제어 페이지의 일부다. C의 일반 API에 A의 CORS 권한을 주지 않는다. session 응답의 CSRF 토큰은 앱 브라우저 메모리에서 사용하되 중계가 앱 서버로 전달하지 않는다. 다른 앱을 선택하는 path/query/header는 받지 않는다. 잘못된 코드의 구체적 원인은 클라이언트에 구별해 주지 않는다.

## 5. 만료, 재사용, 폐기

코드는 CSPRNG 256비트 opaque 값이고 저장소에는 검증용 해시만 둔다. 앱 id, A, transaction/nonce, 기계 키 세대, 앱 실행 세대, 설정 세대에 결합한다. JWT 등 별도 서명 프로토콜을 만들지 않는다. 발급 후 30초, 정확히 만료 시각부터 거부한다. 서버 단조 시계를 사용하며 부팅/중계 재시작 시 전부 소실·무효화한다.

상태는 pending → issued → consumed 또는 expired/revoked이며 consumed에서 복귀하지 않는다. 한 transaction에는 하나의 코드만 발급하며 재발급은 새 start로 한다. 조건 검사와 소비, 세션 생성은 하나의 원자적 상태 전이여야 한다. 동시 교환 100개 중 최대 하나만 성공한다. 성공 응답을 잃어도 코드 재시도로 세션을 다시 발급하지 않으며 처음부터 시작한다. 프로세스/저장소 장애 시 fail-closed하고 부분 성공 상태를 복구해 자격을 부활시키지 않는다. 다중 중계 인스턴스는 이번 버전 미지원이다.

세션도 256비트 opaque 난수이며 서버는 검증용 값과 scope/세대/시각만 보관한다. 절대 8시간, 유휴 30분으로 제안하고 매 요청에서 확인한다. 유휴 갱신은 인증 성공한 실제 HTTP 요청만 인정하며 WS ping은 갱신하지 않는다. WS/SSE에는 만료 타이머와 연결 등록부를 두고 만료 시 종료한다. refresh token과 영구 로그인은 없다.

로그아웃은 해당 세션과 연결을 폐기한다. 앱 종료·재시작/업데이트·삭제·expose 해제·앱 허락 철회는 해당 앱의 모든 코드·세션·연결을 폐기한다. 기계 키 교체·제어 화면의 전체 로그아웃·중계 재시작은 전부 폐기한다. 호스트/프록시 설정 변경은 영향을 받는 세대 전부 폐기한 뒤 새 설정을 활성화한다. 폐기 응답은 새 요청 차단과 기존 연결 종료 확인 뒤에만 성공하며 실패 시 503, 접근은 계속 차단한다. 이미 완료된 요청을 되돌린다는 뜻은 아니다.

초기 한도 제안: 기계당 pending 256개, 앱당 세션 32개, 기계당 세션 256개. 초과 시 기존 세션을 임의 축출하지 않고 429/Retry-After: 30을 보낸다. peer IP당 start/발급 분당 20회를 제한하되 신뢰 프록시가 확인한 단일 client IP만 사용한다. 코드·nonce·쿠키·CSRF·Authorization은 로그에 기록하지 않고 앱 id, 결과, 세대, 비밀과 무관한 감사 id만 남긴다.

## 6. 중계, CSRF와 프록시 신뢰

중계는 세션으로 앱 하나를 선택한 뒤 expose와 실행 세대를 재확인한다. 앱 서버에는 예약 쿠키/CSRF, 기계·관리·L 토큰, 사용자 제공 내부 identity 헤더를 제거한다. 앱 자체 인증은 이 외부 접근 인증과 별개다. 공개 중계는 `llmos_local` 신뢰를 얻지 않는다. 앱 서버의 OS 호출은 기존 자기 L 토큰/소켓으로만 한다.

A 변경 요청은 Origin=A와 세션별 CSRF 토큰을 함께 요구한다. 단순 form도 토큰 검사가 필요하며 기존 앱은 fetch 헤더 또는 예약 form 필드 사용으로 이전한다. GET/HEAD는 부작용이 없어야 한다. 누락/null Origin은 브라우저 변경 요청에서 거부하며 CLI 호환을 이유로 쿠키 인증을 우회하지 않는다. CORS wildcard/Origin 반사/credential 공유를 금지한다. WS upgrade는 세션과 정확한 A Origin, 만료 검사를 적용하고 upgrade 이후에도 세대 철회를 적용한다. exec WS는 기존 미지원 상태다.

프록시는 외부 Host와 HTTPS scheme/port를 등록 origin과 대조하고 SNI와 Host 불일치를 거부한다. backend로 전달할 `Forwarded`는 프록시가 외부 값을 삭제하고 단일 값으로 다시 만든다. 애플리케이션은 peer_ips에 있는 직접 peer만 신뢰하고 복수 Forwarded, 상충하는 X-Forwarded-*는 거부한다. peer_ips는 정확한 주소 목록으로 제한하며 광범위 CIDR을 받지 않는다. loopback peer만으로 일반 요청을 L 권한으로 올리지 않는다. 다단 프록시는 별도 계약 전 미지원이다. backend 직접 접근은 OS ACL/방화벽으로 막고 앱 사용자도 소켓에 닿지 못하게 한다. 인증 응답 캐시와 요청 body 로그는 끈다. HTTP는 자격 없이 HTTPS 안내만 제공하며 POST 자격을 redirect하지 않는다.

## 7. 이전과 복구

1. 운영자가 앱별 도메인/DNS/TLS·단일 프록시와 한도를 준비하고 검증한다. 설정은 disabled 상태로 작성한다. 비신뢰 앱의 sibling host, 기존 서비스 워커, 제어 쿠키 사용 여부를 점검한다.
2. 앱의 root 상대 URL, 인증/CSRF, SSE/WS, Service Worker 의존성을 목록화한다. 워커 필수 앱은 이번 버전에서 이전 불가로 표시한다. `/apps/<id>/` mount는 유지하되 외부 host가 바뀐다.
3. C에 남은 앱 워커·캐시를 사용자 데이터 백업 후 제거하고 노출 의심 제어 키를 교체한다. 기존 앱 로그인·쿠키·Storage를 새 출처로 복사하지 않고 재로그인한다.
4. 시험 앱으로 전체 발급/교환/폐기와 외부 TLS 경로를 확인한 뒤 별도 구현 승인에 따라 앱 하나씩 활성화한다. 이전 C 앱 경로는 비밀 없는 안내/404로 닫고 POST를 새 호스트로 전달하지 않는다.
5. 실패 시 새 앱 ingress를 끄고 코드/세션/연결을 폐기한다. C와 L은 유지한다. 같은 출처 마운트나 익명 앱 공개로 자동 rollback하지 않는다. DNS/인증서 제거는 세션 폐기와 사용자 안내 후 운영자가 수행한다.

## 8. 검증 계획과 완료 증거

계약 CI는 문서 변경의 기존 회귀 검사일 뿐 아래 기능의 구현 증거가 아니다. 구현 PR에서는 Chromium/Firefox/WebKit, cross-site top-level POST, 쿠키 차단 모드, HTTPS 단일 프록시와 VM을 포함한다.

| 시험 | 수락 조건 |
|---|---|
| 호스트·설정 | 중복 host/포트 재사용/HTTP/임의 return URL 거부; DNS·TLS 장애 시 비공개; C/A/L 경로 혼용 없음 |
| 브라우저 결합 | 다른 브라우저 nonce, 교환 Origin 누락/null/다른 A, 탈취한 transaction만으로 로그인 실패; 정상 POST 성공; 쿠키 차단 시 안전 종료 |
| 수명·경합 | 29.999초 성공/30초 거부; 병렬 교환 최대 한 성공; 응답 유실·중계 재시작 후 replay 실패 |
| 세션 | idle/absolute 경계와 WS/SSE 만료; 로그아웃·키 교체·앱 재시작·expose 해제·허락 철회 후 HTTP/연결 모두 차단 |
| 쿠키 | 부모 Domain 주입 대조군과 별도 등록 도메인 격리 확인; 예약 쿠키 중복 거부; 앱 echo에서 중계 쿠키·코드 부재 |
| CSRF·WS | 다른 앱 form/fetch/upgrade가 부작용 없이 거부; 정상 앱 수정과 otp WS 유지; exec WS 미지원 |
| 프록시 | 위조/복수 Forwarded, Host/SNI 불일치, 비신뢰 peer와 직접 backend 차단; client IP 위조로 한도 우회 불가 |
| 장애·이전 | 메모리 한도·세션 폐기 실패 fail-closed; 구 워커가 인증을 가로채지 못함; 이전 POST 미전달; 복구 시 C만 유지 |

기존 mix test/contracts와 앱 header/access/cross-origin 회귀를 실행하고 브라우저·이미지 버전, commit SHA, 프록시 설정의 비밀 제거본, 앱 수신 헤더, 부작용 부재를 첨부한다. 시험에서 코드/키 원문을 보고서에 남기지 않는다.

## 9. 결정 필요 사항

승인된 앱별 호스트·일회용 코드 방향은 유지한다. 주인이 확정할 세부 제안은 (1) 비신뢰 앱별 별도 등록 도메인 공급 방식과 비용, (2) 최초 버전 HTTPS 단일 프록시만 지원, (3) 코드 30초/boot 120초/세션 8시간·유휴 30분 및 한도, (4) 무키 모드에서 앱 웹 인증 비활성, (5) Service Worker 필수 앱의 이전 보류다. 경로/필드도 이 v0 검토 후 고정한다. 외부 접속 활성화와 구현·머지는 이 PR의 권한에 포함되지 않는다.
