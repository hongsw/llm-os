# 음성 왕복 시험

[EVAL 13절](../../docs/EVAL.md#13-우선-실험-3개) 실험 1과 2의 시험 프로그램. 결과와 한계는 [exp1-voice-roundtrip.md](../../docs/gates/exp1-voice-roundtrip.md)와 [exp2-barge-in.md](../../docs/gates/exp2-barge-in.md)에 있다.

| 파일 | 하는 일 |
|---|---|
| `setup.sh` | 파이썬 가상환경, 모델, 녹음을 작업 폴더 하나에 고정된 버전으로 받는다. root와 시스템 패키지는 쓰지 않는다 |
| `select_clips.py` → `clips.tsv` | 녹음 50개를 정해진 규칙으로 고르고 말이 끝난 시각을 표시한다. 녹음 자체는 저장소에 없다 |
| `guest.sh` | 이미지를 그대로 띄운다. 게스트 메모리를 파일로 받쳐 기존 서비스의 메모리를 밀어내지 않는다 |
| `roundtrip.py` | 측정. 턴마다 JSON 한 줄 |
| `speed.py` | 생성 속도만 비교. TTS가 쉴 때와 돌 때, 파일로 받친 메모리와 보통 메모리 |
| `report.py` | JSON에서 표와 폭포 그림을 만든다. `--variant`로 한 가지만 고른다 |
| `compare.py` | `--variants`로 돌린 결과를 가지끼리 나란히 놓는다 |
| `phrases.py`, `test_phrases.py` | 구절 나누기와 재생 계산, 그 시험(`python3 -m unittest test_phrases`) |
| `test_defaults.py` | 기본값(침묵 0.3초, 첫 구절 그대로)과 옵션 가지의 시험(`python3 -m unittest test_defaults`) |
| `select_backchannels.py` → `backchannels.tsv`, `background.tsv` | 실험 2: 멈추면 안 되는 녹음(맞장구 7개, 배경 말소리 20개)을 정해진 규칙으로 고른다 |
| `barge.py` | 실험 2 측정. 답하는 중에 녹음을 겹쳐 틀고, 멈추면 연결을 끊고 곧바로 다음 요청을 보낸다 |
| `barge_report.py` | 실험 2의 표 |
| `cancel.py` | 말소리 없이 프롬프트 처리 중의 취소만 잰다: 멈출 때까지의 시간과 속도(`speed`), 바로 보낸 다음 요청(`next`), 취소 뒤 KV 캐시가 맞는지(`kv`) |
| `bargein.py`, `test_bargein.py` | 실험 2의 멈춤 규칙, 들은 만큼의 글, 끊긴 곳 판정과 그 시험(`python3 -m unittest test_bargein`) |

KVM과 NVIDIA GPU, `uv`, `ffmpeg`, `llmos-qemu` 도커 이미지가 필요하다. 저장소를 `~/llmos-voice/repo`에 두고 그 `build/`에 커널, initramfs, `model.raw`, `model-7b.raw`를 준비한다([게이트 4의 재현](../../docs/gates/gate4-serving-chat.md#재현)).

```sh
tools/voice-roundtrip/setup.sh ~/llmos-voice
cd tools/voice-roundtrip
~/llmos-voice/venv/bin/python roundtrip.py ~/llmos-voice ~/llmos-voice/run.jsonl    # 세 구성 모두
~/llmos-voice/venv/bin/python report.py ~/llmos-voice/run.jsonl
```

일부만 돌리려면 `--configs 0.5b,gateway`처럼 고른다. 호스트의 가용 메모리가 게스트 크기 + 2 GB보다 적으면 부팅하지 않고 끝난다(7B는 12 GB). 도는 중에 가용 메모리가 4 GB 아래로 내려가면 게스트를 끈다.

두 이미지를 비교할 때는 `barge.py`의 `--block`으로 묶음 하나씩 번갈아 돌린다. `cancel.py`는 `--build`로 이미지 폴더를 고른다.

실험 2는 ASR을 쓰지 않는다(다음 요청의 글은 녹음의 정답 문장).

```sh
~/llmos-voice/venv/bin/python select_backchannels.py ~/llmos-voice .    # 목록을 다시 만들 때만
~/llmos-voice/venv/bin/python barge.py ~/llmos-voice ~/llmos-voice/exp2.jsonl    # 0.5B와 게이트웨이
~/llmos-voice/venv/bin/python barge_report.py ~/llmos-voice/exp2.jsonl
```

턴 끝 침묵의 기본값은 0.3초다(2026-12-26부터, 그전 측정은 0.5초). 지연을 줄이는 가지를 같은 부팅 안에서 번갈아 재려면 `--variants base,short,quiet,both`를 준다(`quiet`: 기본값, 침묵 0.3초. `base`: 이전 기본 0.5초. `short`: 0.5초에 첫 구절을 아무 쉼표나 6자 넘은 띄어쓰기에서 끊음. `both`: 0.3초에 짧은 첫 구절). `--asr cpu`로 ASR을 하나만 쓸 수 있다. 결과는 `compare.py`로 본다.

기준 구성(3 GB, 2 vCPU)의 0.5B는 이름을 줄 때만 돈다: `--configs 0.5b,0.5b-2cpu,0.5b-2cpu-1t`(차례로 6 vCPU, 2 vCPU 2스레드, 2 vCPU 1스레드). 부팅마다 `LLMOS model_ready` 줄(`thread_cpus` 포함)이 `guest` 기록의 `boot_line`에 남는다.

7B는 `--configs 7b,0.5b,gateway`로 넣는다. 가용 메모리가 12 GB보다 적으면 7B 차례에서 멈춘다.
