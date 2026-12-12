# 게이트 1: elixir_unikernel을 그대로 빌드해 QEMU/KVM에서 부팅

결과: **통과** (2026-12-13, linux-builder). 단, 업스트림 Asterinas 커널 빌드는 수정 한 줄이 있어야 된다.

## 환경

| 항목 | 값 |
|---|---|
| 호스트 | linux-builder: Ryzen 5 7600 (6코어 12스레드, AVX2·AVX-512), RAM 30 GB, Ubuntu 커널 6.8.0-147 |
| Docker | 29.9.3, buildx 0.38.1 |
| QEMU | 10.0.13. 호스트에 QEMU가 없고 sudo도 없어서 `llmos-qemu` 컨테이너(debian trixie) 안에서 `--device /dev/kvm --network host`로 실행 |
| 업스트림 | `bmalum/elixir_unikernel` 커밋 `480878f` (0.1.0), OTP 29.1.1, Elixir 1.20.4, Asterinas `ec5bb9e` |

## 재현

```sh
git clone https://github.com/bmalum/elixir_unikernel && cd elixir_unikernel
make release JOBS=6 && make initramfs && make m0-kernel   # 707초 (콜드, 캐시 없음)
make asterinas                                            # 아래 "발견 1" 때문에 그대로는 실패
make run-m0-app QEMU=/path/to/llm-os/scripts/qemu.sh      # 리눅스 커널
make run-m1-app QEMU=/path/to/llm-os/scripts/qemu.sh      # Asterinas
make run-m1     QEMU=/path/to/llm-os/scripts/qemu.sh      # IEx
```

llm-os 저장소에서는 같은 일을 `scripts/build.sh`가 한다 (업스트림은 `upstream/elixir_unikernel` 서브모듈).

## 측정 (KVM, 2 vCPU, 160 MB, 업스트림 샘플 앱)

| | 리눅스 6.1.155 | Asterinas ec5bb9e |
|---|---|---|
| 커널 진입 → `/init` (게스트 uptime) | 0.34 s | 0.42 s |
| 앱 시작 로그 `uniapp starting` (게스트 uptime) | 0.68 s | 1.46 s |
| QEMU 명령 실행 → 앱 시작 (호스트 시계, 컨테이너 기동 약 0.6~0.8초 포함) | 1.74 s | 2.21 s |
| 게스트 내부 TCP echo 8 MB | 94 MB/s | 252 MB/s |
| IEx 프롬프트, `IO.puts(1+2)` → `3`, `otp=29` | (생략) | 확인 |

업스트림 문서의 수치(TCG 기준 `/init`→앱 2.6초)는 KVM에서 약 1초로 줄어든다. 이미지 크기는 initramfs 9.6 MB + Asterinas 커널 6.1 MB.

## 발견한 문제

1. **업스트림 Asterinas 빌드가 지금은 실패한다.** `cargo osdk`가 만들어 내는 베이스 크레이트는 워크스페이스의 `Cargo.lock`을 쓰지 않고 의존성을 새로 푼다. 2026-11-06에 올라온 `unwinding` 0.2.11이 Asterinas가 고정한 nightly(`nightly-2026-07-21`)에서 컴파일되지 않아 `error: could not compile unwinding`으로 끝난다. 해결: `unwinding = "=0.2.10"`으로 고정하는 패치 `builder/asterinas-patches/9001-pin-unwinding-0.2.10.patch`. `scripts/build-asterinas.sh`가 업스트림 패치 9개 뒤에 이것을 적용한다. 서브모듈은 건드리지 않는다.
2. **업스트림 빌드 스크립트는 두 번째 실행에서 실패한다.** 패치 0002가 `test/` 아래에 새 파일을 만드는데 스크립트는 `kernel ostd Cargo.*`만 정리한다. 우리 래퍼가 체크아웃 전체를 되돌린 뒤 호출한다.
3. 샘플 앱의 TLS 클라이언트 프로브가 실패한다(`www.erlang.org`가 지금은 `*.netlify.app` 인증서를 낸다). 게스트 문제가 아니라 프로브 대상 호스트 문제이고, llm-os 앱은 이 프로브를 쓰지 않는다.
4. `-cpu Icelake-Server`는 AMD 호스트에서 `pcid/hle/rtm/la57` 경고를 낸다. 부팅에는 지장 없다. llm-os는 `-cpu host,+x2apic`을 쓴다(게이트 3 참조).
