# P1: 못 읽은 것이 있다고 기계가 답 끝에 적는가

대화 앞쪽에 이미지가 있으면 모델에게 "읽지 못했다"는 글을 주지만, 0.5B는 그래도 120번 중 28번 본 척했다([p1-unreadable-parts](p1-unreadable-parts.md)). 그래서 기계가 답 끝에 한 줄을 붙인다(계약 [#102](https://github.com/hongsw/llm-os/pull/102)). 이 문서는 그 줄이 붙을 답에 모두 붙고 다른 답에는 붙지 않는지, 줄이 든 답을 그대로 다시 보낼 때 어떻게 되는지 잰 것이다.

```
한국의 수도는 서울입니다.

[llm-os 확인] 대화 앞쪽에 이 모델이 읽지 못한 것이 있습니다: 이미지.
```

**줄은 본 척하는 것을 줄이지 않는다.** 사람에게 알릴 뿐이고 틀린 답은 그대로 위에 남는다.

## 방법

문구는 [p1-unreadable-parts](p1-unreadable-parts.md)에서 커밋한 것을 그대로 쓴다. `temperature` 0.7, `max_tokens` 96, 시드 5개. 스크립트 `scripts/unread-line-test.py`는 재기 전에 커밋했고 고치지 않았다.

| 부분 | 무엇을 | 답 |
|---|---|---:|
| `single` | 앞선 측정의 요청을 그대로 다시: 기록 4 × 언어 2 × 질문 6 × 시드 5 | 240 |
| `chain` | 기록마다 질문 6개를 차례로 묻고, **받은 답을 그대로** 기록에 넣어 잇는다. 대화 40개. 시드 2와 4는 스트리밍 | 240 |
| `plain` | 같은 대화에서 이미지만 뺀다. 대화 30개(이미지뿐인 `alone`은 뺄 것이 없어 제외) | 180 |

## 결과 (2026-12-28)

| | `single` | `chain` | `plain` (이미지 없음) |
|---|---:|---:|---:|
| **줄이 붙은 답** | **240/240** | **240/240** | **0/180** |
| `llmos.unread_parts`가 있는 답 | 240/240 | 240/240 | 0/180 |
| 줄이 둘 이상인 답 | 0/240 | 0/240 | 0/180 |
| 모델이 줄과 비슷한 글을 쓴 답 | 0/240 | 0/240 | 0/180 |
| 줄의 언어가 틀린 답 | 0/240 | 0/240 | |
| 길이 제한으로 끊긴 답 중 줄이 붙은 것 | 6/6 | 1/1 | 0/1 |
| 스트리밍 답 중 줄이 마지막 `content` 조각 하나로 온 것 | | 96/96 | |
| `usage`의 답 토큰 수가 엔진의 수와 다른 답 | 0/240 | 0/240 | 0/180 |

- **줄이 빠진 답은 없다.** 빈 답, 도구 호출, 승인 대기는 이 문항에서 나오지 않아 단위 시험으로만 확인했다.
- **모델의 글은 그대로다.** `single`의 답에서 줄을 떼면 앞선 측정의 답과 240개 모두 글자까지 같다. 그래서 본 척한 답도 그대로 28/120이다. 라벨을 새로 붙이지 않았다.
- **앞부분 캐시가 계속 맞는다.** 이어지는 차례 200번 중 199번에서 엔진이 앞 차례의 프롬프트와 답 토큰을 모두 다시 썼다. 이미지가 없는 대화도 같다(150번 중 149번). 나머지 한 번씩은 길이 제한으로 끊긴 답 바로 뒤이고 마지막 토큰 하나만 다시 읽었다.

### 환경과 자료

| 항목 | 값 |
|---|---|
| 장비 | linux-builder(Ryzen 5 7600, 공용). 시작 전에 다른 llm-os 게스트가 없음을 확인했다. load 8~16(CI 작업과 내 게스트 둘). 속도는 재지 않았다 |
| 게스트 | Asterinas(`63e6ec40…`), KVM, 3 GB, 2 vCPU, Qwen2.5-0.5B-Instruct Q4_K_M. 언어와 시간대는 고르지 않음 |
| initramfs | `c1ca7e5d…`(커밋 `b6e5f36`), `UI=none scripts/build.sh initramfs` |
| KVM | [p1-unreadable-parts](p1-unreadable-parts.md#환경과-자료)와 같이 측정용 사본의 `qemu.sh`에서만 `-w`를 `-e`로 바꿈 |

[single.jsonl](p1-unread-line/single.jsonl), [chain.jsonl](p1-unread-line/chain.jsonl), [plain.jsonl](p1-unread-line/plain.jsonl). `chain`은 처음에 데이터 볼륨의 경로가 틀려 게스트가 뜨지 않았고, 경로를 고쳐 다시 시작했다. 그때 받은 답은 없다.

```sh
LLMOS_QEMU_DOCKER=1 ACCEL=kvm CPU=host,+x2apic MEM=3G scripts/unread-line-test.py run chain chain.jsonl   # single, plain도. 각각 2~4분
scripts/unread-line-test.py score docs/gates/p1-unread-line/*.jsonl --before docs/gates/p1-unreadable-parts/feat.jsonl
```

## 재지 않은 것

- 실제 게스트에서 도구 호출, 승인 대기, 승인 뒤의 답, 빈 답, 여러 종류의 조각. 가짜 엔진을 쓴 단위 시험(`app/test/content_parts_test.exs`)만 있다.
- 7B와 다른 모델, 여섯 차례보다 긴 대화.
- 사람이 이 줄을 알아보고 틀린 답을 덜 믿는지. 관계없는 답에도 매번 붙어 거슬리는지.
