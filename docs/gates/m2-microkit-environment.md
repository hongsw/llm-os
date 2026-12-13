# M2 Microkit x86-64 실행 환경 기록

상태: 부분 통과 · 2026-12-14 · 실행 호스트: `linux-builder` (Linux x86_64)

## 고정 입력

| 항목 | 값 |
|---|---|
| Microkit SDK | 2.4.0, 공식 `microkit-sdk-2.4.0-linux-x86-64.tar.gz` |
| SDK SHA-256 | `10bc305713965a01e52b6c7567cea4952b0cc4dde4befa2e6e72b8dce2715f6b` |
| SDK 경로 | `~/.local/llm-os-microkit/microkit-sdk-2.4.0` |
| 보드/config | `x86_64_generic` / `debug` |
| 컴파일러 | Ubuntu GCC 15.2.0 (`x86_64-linux-gnu-gcc`, `x86_64-linux-gnu-ld`) |
| Rust 준비 | rustup stable 1.100.1, `x86_64-unknown-none` target |
| 에뮬레이터 | Ubuntu 24.04 일회성 Docker container의 `qemu-system-x86_64` |

SDK 출처와 x86-64 QEMU 부팅 형식은 [Microkit 2.4.0 공식 설정 문서](https://docs.sel4.systems/projects/microkit/setting-up.html) 및 SDK 내 `doc/microkit_user_manual.pdf`를 따른다. 설치물은 호스트 전역이 아닌 사용자 홈의 전용 경로와 일회성 컨테이너에만 둔다.

## 실제 실행한 최소 분리 도메인 검증

SDK의 `example/domains`를 다음처럼 빌드했다.

```sh
make MICROKIT_SDK="$HOME/.local/llm-os-microkit/microkit-sdk-2.4.0" \
  MICROKIT_BOARD=x86_64_generic MICROKIT_CONFIG=debug BUILD_DIR=build
```

QEMU 실행 명령은 다음과 같다.

```sh
qemu-system-x86_64 \
  -cpu qemu64,+fsgsbase,+pdpe1gb,+xsaveopt,+xsave \
  -m 1G -display none -serial stdio \
  -kernel build/sel4_32.elf -initrd build/loader.img
```

시리얼 로그에서 `MON|INFO: Microkit Monitor started!`, `emitter: starting to emit events...`, `collector: Waiting for an event`, 반복되는 `collector: Got an event`와 `emitter: done emitting events`를 확인했다. 생성된 `report.txt`에는 emitter와 collector가 서로 다른 TCB/CSpace/VSpace를 갖고, emitter CNode slot 10만 collector notification에 `Write` capability를 갖는 것으로 기록됐다. 따라서 **별도 protection domain 간 허가된 notification 전달은 통과**했다.

## 아직 통과하지 않은 항목

- **실제 가상 장치 IRQ:** 이번 실행은 SDK `domains` 예제의 notification이며 virtio/serial IRQ는 아직 연결하지 않았다. `x86_64_generic`에서 serial 또는 virtio 장치의 I/O-port/MMIO·IRQ capability를 가진 Rust driver PD를 추가하고, QEMU 입력/장치 이벤트로 `microkit_irq_ack` 뒤 service PD로 전달해야 한다.
- **권한 제거 음성 시험:** capability가 없는 system description을 별도 이미지로 빌드해 Microkit의 거부 로그와 정상 이미지의 CapDL diff를 기록해야 한다.
- **Rust 드라이버:** Rust target은 설치됐지만 `libmicrokit` ABI를 링크한 driver ELF는 아직 추가되지 않았다.
- **Gleam recovery:** AtomVM 또는 ERTS-musl이 Microkit L2에서 아직 포팅되지 않아, 같은 guest에서 Gleam child crash/restart를 검증하지 못했다. 이 항목은 M2.3/M2.7 런타임 이식 게이트를 선행해야 한다.

이 문서는 성공을 과장하지 않는다. 현재 증명된 것은 seL4 Microkit x86-64 QEMU 부팅과 capability가 부여된 두 PD의 notification이며, IRQ·Rust·Gleam 항목은 후속 실증 PR의 차단된 작업이다.
