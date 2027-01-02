# Linux 자동 시작 비교군 예행연습

[EVAL 15절](../../docs/EVAL.md)의 일반 Linux 쪽에서 **같은 대화 API를 일반 프로세스로
운영**하는 경우를 분리한다. [기존 게이트웨이 테스트](../../app/test/gateway_test.exs)처럼
Bandit과 실제 `LlmOs.Router`를 띄운다. 이미지 전체, 콘솔, Flutter, 음성 장치는 시작하지
않는다. 비교 대상은 HTTP 대화 프로세스의 복구다.

| 후보 | 시작과 복구 | 이번 범위 |
|---|---|---|
| [XDG Autostart](https://specifications.freedesktop.org/autostart-spec/latest/) | 데스크톱 로그인 때 실행 | 로그인 없는 부팅 및 강제 종료 후 재시작을 별도로 구성해야 한다. |
| [systemd 서비스](https://man7.org/linux/man-pages/man5/systemd.service.5.html) | 부팅 대상에 연결하고 `Restart=on-failure`로 복구 가능 | 이후 초기화 가능한 Linux 시험 이미지에서 검증할 후보 |
| [Supervisor](https://supervisord.org/configuration.html#program-x-section-settings) | 관리자가 시작할 때 `autostart=true`, 비정상 종료 때 `autorestart=unexpected` | 임시 디렉터리에서 일반 사용자 권한으로 실행할 수 있어 선택 |

### 실행

저장소 루트에서 Git, Python 3.10+, uv, Elixir 1.18 및 OTP 27 이상과 Hex를 사용한다.
첫 두 명령은 앱 의존성과 테스트 빌드를 준비한다. 서비스 등록, sudo, GPU가 필요 없다.

```sh
(cd app && MIX_ENV=test mix deps.get && MIX_ENV=test mix compile)
uv run --no-project --with supervisor==4.3.0 python bench/autostart/test_smoke.py
python3 bench/autostart/test_summarize.py
out=$(mktemp -d)
uv run --no-project --with supervisor==4.3.0 python bench/autostart/smoke.py > "$out/run.json"
python3 bench/autostart/summarize.py "$out/run.json"
```

1. 매 실행마다 임시 `UNIAPP_DATA/llmos/setup.json`에 게이트웨이 주소와
   `saved-smoke-model`을 저장한다. [모의 서버](../../scripts/stub-upstream.py)와 앱은
   각각 127.0.0.1의 동적 포트를 쓴다. 모의 서버의 기본 모델명은 `stub`이다.
2. [smoke.py](smoke.py)의 설정으로 foreground supervisord만 실행한다.
   `startsecs=0`으로 두고 실제 준비 판정은 HTTP 응답으로 한다. 시작 후 20초 안에
   `What is a unikernel?`에 대한 고정 답 8단어와 저장한 모델명을 모두 확인한다.
   모델명을 요청에 넣지 않으므로 앱이 저장값을 읽어야 한다.
3. 앱 BEAM에만 SIGKILL을 보낸다. 모의 서버와 관리자는 계속 실행한다.
   새 PID가 20초 안에 같은 요청(temperature 0, max_tokens 8, stream false)에
   같은 모델명과 답을 반환하고 저장 설정도 동일해야 성공이다. 각 HTTP 요청의
   소켓 제한은 5초다. PID와 응답은 stderr에 남긴다. 종료 시 관리자를 중지하고
   임시 데이터를 지운다.
4. 시작 실패는 복구 미시행(null), 강제 종료 이후의 오류는 사유가 있는 실패로 남긴다.
   둘 다 실행은 비정상 종료한다. 테스트는 저장 모델명을 중간에 바꾸면 HTTP가
   정상이어도 실패로 집계되는지 확인한다.

### 기록의 한계

[로컬 실행 기록](host.synthetic.json)은 macOS arm64에서 위 Linux 후보 구성을
실행한 **synthetic** 예행연습이다. `model_sha256`은 가중치가 없어 모의 서버
소스 바이트의 SHA256이다. 집계 결과 `linux_app` 복구 1회 성공, `llm_os` 복구
1회 누락이다. 정상 시작은 복구의 전제이므로 설치와 음성의 계획 수는 모두 0이다.
Linux 부팅, 실물 장치, 실제 추론 및 음성 성능은 검증하지 않았다.

실물 시험에서는 별도 파일에 두 쪽의 동일한 실제 모델 SHA256, 서버 빌드와 옵션,
요청 및 음성 경로를 고정한다. 시험용 Linux 이미지에서 관리자가 로그인 없이
부팅 때 실행되는지부터 확인한다. 동적 포트 탐색은 시험 클라이언트에도 연결한다.
모의 답 판정을 실제 확인 질문 판정으로 교체하고 설치·복구·음성은 15절대로 따로
기록한다. 이 예제의 관리자 수동 실행만으로 부팅 성공을 판정할 수 없다.
