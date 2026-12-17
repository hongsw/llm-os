# 음성 왕복 시험

[EVAL 13절 실험 1](../../docs/EVAL.md#실험-1-음성-왕복-시간표)의 시험 프로그램. 결과와 한계는 [exp1-voice-roundtrip.md](../../docs/gates/exp1-voice-roundtrip.md)에 있다.

| 파일 | 하는 일 |
|---|---|
| `setup.sh` | 파이썬 가상환경, 모델, 녹음을 작업 폴더 하나에 고정된 버전으로 받는다. root와 시스템 패키지는 쓰지 않는다 |
| `select_clips.py` → `clips.tsv` | 녹음 50개를 정해진 규칙으로 고르고 말이 끝난 시각을 표시한다. 녹음 자체는 저장소에 없다 |
| `guest.sh` | 이미지를 그대로 띄운다. 게스트 메모리를 파일로 받쳐 기존 서비스의 메모리를 밀어내지 않는다 |
| `roundtrip.py` | 측정. 턴마다 JSON 한 줄 |
| `speed.py` | 생성 속도만 비교. TTS가 쉴 때와 돌 때, 파일로 받친 메모리와 보통 메모리 |
| `report.py` | JSON에서 표와 폭포 그림을 만든다 |
| `phrases.py`, `test_phrases.py` | 구절 나누기와 재생 계산, 그 시험(`python3 -m unittest test_phrases`) |

KVM과 NVIDIA GPU, `uv`, `ffmpeg`, `llmos-qemu` 도커 이미지가 필요하다. 저장소를 `~/llmos-voice/repo`에 두고 그 `build/`에 커널, initramfs, `model.raw`, `model-7b.raw`를 준비한다([게이트 4의 재현](../../docs/gates/gate4-serving-chat.md#재현)).

```sh
tools/voice-roundtrip/setup.sh ~/llmos-voice
cd tools/voice-roundtrip
~/llmos-voice/venv/bin/python roundtrip.py ~/llmos-voice ~/llmos-voice/run.jsonl    # 세 구성 모두
~/llmos-voice/venv/bin/python report.py ~/llmos-voice/run.jsonl
```

일부만 돌리려면 `--configs 0.5b,gateway`처럼 고른다. 호스트의 가용 메모리가 게스트 크기 + 2 GB보다 적으면 부팅하지 않고 끝난다(7B는 12 GB). 도는 중에 가용 메모리가 4 GB 아래로 내려가면 게스트를 끈다.
