# 제3자 구성 요소와 라이선스

llm-os 배포물(이 저장소, 그리고 이 저장소의 스크립트로 만드는 이미지: initramfs, Asterinas 커널, GRUB ISO/USB 이미지, 데이터 볼륨)에 들어가는 모든 구성 요소의 라이선스와 배포할 때의 의무를 모았다. 라이선스는 각 프로젝트의 1차 출처(저장소의 LICENSE, hex.pm·crates.io·pub.dev·Hugging Face가 공개한 메타데이터)에서 확인했다(2026-12-19).

- llm-os 자체 코드: **Apache-2.0** ([LICENSE](LICENSE), 고지는 [NOTICE](NOTICE)).
- 잠금 파일(`mix.lock`, `Cargo.lock`, `pubspec.lock`)에 고정된 패키지 하나하나의 목록: [licenses/dependencies.md](licenses/dependencies.md). `scripts/gen-licenses.sh`가 잠금 파일에서 다시 만든다. 잠금 파일을 바꾸면 이 스크립트를 다시 돌린다.
- **followups-agent는 llm-os 배포물에 포함되지 않는다.** 그 코드도 빌드 의존성도 이 저장소와 이미지에 없다. llm-os 위에서 도는 별도 앱이다([docs/apps/followups-agent.md](docs/apps/followups-agent.md)). 아래 [llm-os 위에서 도는 앱](#llm-os-위에서-도는-앱) 참고.

이 문서는 법률 자문이 아니다. 배포 전에 법무 검토를 받는다.

## 이미지에 들어가는 것

| 구성 요소 | 버전 | 라이선스 (SPDX) | 출처 | 이미지에서 | 배포할 때의 의무 |
|---|---|---|---|---|---|
| Asterinas 커널 | `ec5bb9e` + 패치(`upstream/elixir_unikernel/builder/asterinas-patches`, `builder/asterinas-patches`) | MPL-2.0 | https://github.com/asterinas/asterinas (`LICENSE-MPL`) | 커널 바이너리 `aster-nix-osdk-bin` | 고지. **MPL 파일의 소스(우리 패치 포함)를 받을 수 있는 방법을 알린다**: 고정 커밋 + 이 저장소의 패치. 패치는 MPL-2.0 |
| Asterinas가 링크하는 Rust crate | Asterinas `Cargo.lock` | MIT, Apache-2.0, BSD-3-Clause, 0BSD 등 (대부분 `MIT OR Apache-2.0`) | [licenses/dependencies.md](licenses/dependencies.md#rust-crates-of-the-asterinas-kernel) | 커널에 정적 링크 | 각 라이선스의 고지·저작권 표시 |
| Erlang/OTP | 29.1.1 (ERTS 17.1) | Apache-2.0 | https://github.com/erlang/otp | `beam.smp`, `/rel/lib` | 고지, LICENSE 사본, 변경 표시(`beam.smp`는 NIF 정적 링크로 다시 링크했다) |
| Elixir | 1.20.4 | Apache-2.0 | https://github.com/elixir-lang/elixir | `/rel/lib/elixir` 등 | 고지, LICENSE 사본 |
| elixir_unikernel | `480878f` (서브모듈) | Apache-2.0 | https://github.com/bmalum/elixir_unikernel | 빌드 단계, `/init`(패치 `builder/init-patches`) | 고지(그 NOTICE), 변경 표시(`/init` 부팅 화면 패치) |
| Hex 패키지 (`app/mix.lock`) | bandit 1.16.0, plug 1.20.6, mint 1.12.1 외 6개 | MIT, Apache-2.0 | [licenses/dependencies.md](licenses/dependencies.md#hex-packages-in-the-release-appmixlock) | `/rel/lib` | 고지, 저작권 표시, Apache는 LICENSE 사본 |
| llama.cpp, ggml | `e73bdeb` | MIT | https://github.com/ggml-org/llama.cpp | `beam.smp`에 정적 링크 | 저작권 표시와 MIT 전문 |
| Rust crate (`native/llmos_nif/Cargo.lock`) | rustler 0.39, candle 0.11.1, tokenizers 0.23.1 외 | 대부분 `MIT OR Apache-2.0`, 일부 Unicode-3.0, BSD, Zlib 등 | [licenses/dependencies.md](licenses/dependencies.md#rust-crates-linked-into-beamsmp-nativellmos_nifcargolock) | `beam.smp`에 정적 링크 | 각 라이선스의 고지·저작권 표시 |
| musl libc | 1.2.5 (Alpine 3.22) | MIT | https://musl.libc.org | `beam.smp`, `erl_child_setup`, `/init`에 정적 링크 | 저작권 표시와 MIT 전문 |
| OpenSSL | 3.5.10 (Alpine 3.22) | Apache-2.0 | https://github.com/openssl/openssl | `beam.smp`(crypto, ssl)에 정적 링크 | 고지, LICENSE 사본 |
| zlib | 1.4 (Alpine 3.22) | Zlib | https://zlib.net | `beam.smp`에 정적 링크 | 변경 시 표시(의무는 사실상 없음) |
| zstd | 1.6.0 (Alpine 3.22) | BSD-3-Clause OR GPL-2.0-only | https://github.com/facebook/zstd | `beam.smp`에 정적 링크 | **BSD-3-Clause를 고른다**: 저작권 표시 |
| libstdc++, libgcc | GCC 14.2.0 (Alpine 3.22) | GPL-3.0-or-later WITH GCC-exception-3.1 | https://gcc.gnu.org | `beam.smp`에 정적 링크(llama.cpp가 C++) | GCC 런타임 예외로 결합물에 GPL 의무 없음(일반 컴파일 과정 조건) |
| ca-certificates (Mozilla) | 20261020 (Alpine 3.22) | MPL-2.0 | https://curl.se/docs/caextract.html | `/etc/ssl/cacert.pem` | 파일 자체가 소스. 고지 |
| Flutter 엔진 (임베더, release 빌드) | Flutter 3.44.0, 엔진 `4c525dac` | BSD-3-Clause, 그리고 엔진에 든 제3자(Skia BSD-3-Clause, ICU Unicode-3.0, HarfBuzz MIT, FreeType FTL, libpng, zlib, BoringSSL 등) | https://github.com/flutter/flutter | `/opt/flutter/lib/libflutter_engine.so`, `icudtl.dat`, `LICENSE.embedder-archive.md` | 고지. 전문은 `flutter_assets/NOTICES.Z`(Flutter가 빌드할 때 만든다)와 `LICENSE.embedder-archive.md`에 이미 들어 있다 |
| Flutter 프레임워크, Dart SDK | Flutter 3.44.0 | BSD-3-Clause | https://github.com/flutter/flutter, https://github.com/dart-lang/sdk | AOT `app.so`에 컴파일 | 같음 (`NOTICES.Z`) |
| Dart 패키지 (`ui/flutter/pubspec.lock`) | Flutter SDK 패키지만(characters, collection, meta, vector_math 등) | BSD-3-Clause, MIT | [licenses/dependencies.md](licenses/dependencies.md) | `app.so` | 같음 (`NOTICES.Z`) |
| `flutter_fb` 임베더 | 이 저장소 `native/flutter_fb` | Apache-2.0 | 이 저장소 | `/opt/flutter/flutter_fb` | llm-os 자체 코드 |
| glibc (Debian bookworm) | 2.36 (`2.36-9+deb12uN`, 빌드 시점) | LGPL-2.1-or-later (일부 GPL-2.0-or-later 예외 포함) | https://sourceware.org/glibc, https://packages.debian.org/bookworm/libc6 | `/opt/flutter/lib`의 `ld-linux-x86-64.so.2`, `libc.so.6`, `libm.so.6`, `libdl.so.2`, `libpthread.so.0` | **LGPL: 그 버전의 소스를 함께 주거나 받을 수 있게 서면으로 제안한다.** 동적 링크이고 라이브러리 파일이 따로 있으므로 교체 가능 조건은 충족 |
| 나눔고딕 Regular, Bold | google/fonts `ofl/nanumgothic` (체크섬 고정) | OFL-1.1 | https://github.com/google/fonts/tree/main/ofl/nanumgothic | 홈 화면 에셋 `fonts/` (+`OFL-NanumGothic.txt`) | OFL 전문 동봉(이미 넣음). 폰트만 따로 팔지 않는다. 고치면 이름을 바꾼다 |

`/init`, `beam.smp`, `erl_child_setup`, `/rel`, `/etc/ssl/cacert.pem`, `/opt/flutter` 말고는 initramfs에 아무것도 없다. **BusyBox 같은 셸·도구는 들어 있지 않다**(2026-12-19 빌드의 rootfs: `dev etc init opt proc rel sys tmp`).

## 이미지와 함께 배포할 수 있는 것

| 구성 요소 | 버전 | 라이선스 | 출처 | 언제 | 의무 |
|---|---|---|---|---|---|
| GRUB | 2.12 (Alpine 3.22 `grub-2.12-r7`) | GPL-3.0-or-later | https://www.gnu.org/software/grub | `scripts/mkusb.sh`, `scripts/run-virtualbox.ps1`의 ISO/USB 이미지 | **GPL-3.0: 그 GRUB의 대응 소스(Alpine 3.22 aports의 grub 2.12-r7 소스와 패치)를 함께 주거나 받을 수 있게 한다.** 라이선스 고지 |
| Qwen2.5-0.5B-Instruct (GGUF Q4_K_M) | `models/SHA256SUMS`에 고정 | Apache-2.0 | https://huggingface.co/Qwen/Qwen2.5-0.5B-Instruct-GGUF | 데이터 볼륨(`mkmodel-volume.sh`) 또는 USB 이미지의 initramfs 사본(`mkusb.sh MODEL=`) | 고지, LICENSE 사본, 변경 표시(양자화는 Qwen 공식 GGUF) |
| Qwen2.5-7B-Instruct (GGUF, bartowski 양자화) | `models/SHA256SUMS`에 고정 | Apache-2.0 | https://huggingface.co/bartowski/Qwen2.5-7B-Instruct-GGUF (원본 https://huggingface.co/Qwen/Qwen2.5-7B-Instruct) | 데이터 볼륨 | 같음, 양자화는 제3자의 변경 |
| linux-min 커널(대안 커널, `builder/linux-min`, `scripts/build-linux-min.sh`) | Linux 6.18.68 (longterm, `LINUX_VERSION`) | GPL-2.0-only WITH Linux-syscall-note | https://github.com/torvalds/linux (`COPYING`) | linux-min 이미지를 배포할 때만 | **GPL-2.0: 커널의 대응 소스 전체(소스, `.config`, 패치)를 함께 주거나 3년간 서면 제안.** 시스템 호출 예외로 사용자 공간(BEAM, 앱)에는 GPL이 미치지 않는다 |

모델 가중치는 이 저장소에도 initramfs 기본 빌드에도 들어 있지 않다. 스크립트가 고정 리비전을 받아 체크섬을 확인한다.

## 배포물에 들어가지 않는 것

| 구성 요소 | 라이선스 | 왜 |
|---|---|---|
| OVMF(UEFI), SeaBIOS | BSD-2-Clause-Patent / LGPL-3.0 | 실행하는 호스트(QEMU, VirtualBox)의 것. llm-os가 배포하지 않는다 |
| QEMU, VirtualBox | GPL-2.0 등 | 호스트 도구 |
| seL4 커널, Microkit SDK, AtomVM | GPL-2.0-only / BSD-2-Clause / Apache-2.0 | `microkit/` 실험이 밖에서 받아 쓴다. 이미지에 없다([NOTICE](NOTICE)) |
| 빌드 컨테이너의 Alpine·Debian 패키지, Rust·Flutter 도구 | 여러 가지 | 빌드 환경일 뿐 결과물에 들어가지 않는다(위 표에 적은 정적 링크 라이브러리 제외) |
| followups-agent와 그 의존성 | 그 저장소가 정한다 | 별도 앱. 이 저장소와 이미지에 없다 |
| 데이터 볼륨에 사용자가 넣는 앱 | 앱마다 | 앱 배포자의 몫(아래) |

예제 앱 `examples/apps/hello`는 이 저장소의 일부(Apache-2.0)다. 그 패키지에는 hello 자신의 `.beam`과, 화면이 있으면 Flutter로 만든 `app.so`·에셋(나눔고딕 OFL-1.1, `NOTICES.Z`)만 들어간다. 컴파일에 쓰는 plug, mint 등은 llm-os의 것을 쓰므로 패키지에 넣지 않는다.

## 소스 제공 의무 요약

| 라이선스 | 해당 | 의무 | llm-os에서 어떻게 |
|---|---|---|---|
| MPL-2.0 | Asterinas 커널(패치 포함), ca-certificates | 파일 단위 카피레프트. 바이너리를 배포하면 MPL 파일의 소스를 받을 수 있게 알린다. 다른 파일(다른 라이선스)과 결합 가능 | 커널 소스는 고정 커밋(`ASTERINAS_REF`)에서 받고 패치는 이 저장소에 있다. 릴리스 노트에 그 링크를 적는다 |
| GPL-3.0-or-later | GRUB (ISO/USB 이미지) | 대응 소스 제공 | Alpine 3.22 aports의 `main/grub`(2.12-r7) 소스 링크를 릴리스에 적거나 소스 묶음을 함께 올린다 |
| GPL-2.0-only | linux-min 커널(배포할 때) | 대응 소스 전체, `.config` 포함 | linux-min을 릴리스할 때 소스 묶음을 함께 올린다 |
| LGPL-2.1-or-later | glibc (`/opt/flutter/lib`) | 소스 제공 또는 서면 제안, 라이브러리 교체 가능 | Debian bookworm `glibc` 소스 패키지 링크를 릴리스에 적는다. 교체는 파일만 바꾸면 된다 |
| GPL-2.0 (zstd 선택지) | zstd | BSD-3-Clause를 고르므로 해당 없음 | — |
| GCC 런타임 예외 | libstdc++, libgcc | 없음 | — |
| Apache-2.0, MIT, BSD, Zlib, Unicode, OFL | 나머지 | 고지, 저작권 표시, 라이선스 전문 동봉 | 이 문서와 [licenses/dependencies.md](licenses/dependencies.md), 이미지의 `/licenses`(아래 남은 일 1), Flutter `NOTICES.Z` |

**llm-os 자체 라이선스(Apache-2.0)와의 충돌: 없다.** Apache-2.0 코드와 MPL-2.0 파일은 같은 이미지에 함께 있을 수 있다(MPL은 파일 단위, 2.0의 "Secondary License" 규정과도 무관). GPL 구성 요소(GRUB, linux-min 커널)는 별개의 프로그램으로 함께 실려 있는 것(mere aggregation)이고, llm-os 코드는 그것과 링크되지 않는다. 정적 링크된 것은 모두 허용 라이선스이거나(musl, OpenSSL 3, zlib, zstd-BSD) GCC 런타임 예외 대상이다. OpenSSL 3은 Apache-2.0이라 옛 OpenSSL 라이선스의 GPL 비호환 문제도 없다.

## llm-os 위에서 도는 앱

llm-os는 다른 사람이 만든 앱을 패키지로 받아 실행한다([docs/apps/README.md](docs/apps/README.md)). 앱의 라이선스가 오픈소스가 아니어도(예: BSL 1.1 같은 소스 공개형 상용 라이선스, 또는 독점 라이선스) **llm-os 쪽 라이선스 때문에 앱이 공개되어야 하는 일은 없다.** 경계별로:

| 경계 | 앱에 미치는 영향 |
|---|---|
| 커널(Asterinas MPL-2.0, linux-min GPL-2.0) | 앱은 시스템 호출로 커널을 쓰는 사용자 공간 프로그램이다. MPL-2.0은 파일 단위라 MPL 파일을 고치지 않는 한 앱에 아무 의무가 없다. 리눅스는 COPYING의 시스템 호출 예외(Linux-syscall-note)가 사용자 공간 프로그램을 커널의 파생물로 보지 않는다고 명시한다 |
| BEAM 런타임(Erlang/OTP, Elixir: Apache-2.0)과 llm-os(Apache-2.0) | `otp` 앱은 같은 VM에서 이 라이브러리들을 부르고 링크하지만, Apache-2.0은 카피레프트가 없다. 앱이 Apache 코드를 **함께 배포할 때만**(예: 패키지에 Apache 라이브러리를 넣으면) 그 고지·LICENSE 사본 의무가 생긴다. llm-os가 이미 가진 라이브러리는 패키지에 넣지 않으므로 보통 해당 없다 |
| HTTP API(OpenAI 호환, `/v1/llmos/*`) | 네트워크/소켓 너머의 경계. 라이선스 영향 없음 |
| Flutter 화면(엔진·프레임워크 BSD-3-Clause, 폰트 OFL-1.1) | 앱의 `app.so`에는 Flutter 프레임워크가 컴파일되어 들어간다. BSD-3-Clause라 고지만 하면 되고, Flutter 빌드가 만드는 `NOTICES.Z`가 그 고지다. 앱이 넣는 폰트는 그 폰트의 라이선스를 따른다 |
| `exec` 앱(별도 프로세스) | 별개의 프로그램. llm-os의 어느 라이선스도 미치지 않는다. 앱이 정적으로 링크한 라이브러리의 라이선스는 앱 배포자의 몫이다(예: glibc를 정적 링크하면 LGPL 의무가 생긴다) |
| 앱과 이미지를 함께 배포 | 한 매체에 함께 싣는 것(aggregation)이라 서로의 라이선스가 섞이지 않는다. 다만 배포자는 이 문서의 llm-os 쪽 의무와 앱 쪽 의무를 각각 지킨다. llm-os의 Apache-2.0이 앱을 덮는다고 표시하지 않는다 |
| 상표 | Apache-2.0 6조: 앱이 llm-os나 그 구성 요소의 이름을 출처 설명 이상으로 쓰지 않는다 |

반대 방향도 있다. 앱의 라이선스가 llm-os에 영향을 주지 않으려면 앱 코드가 이 저장소에 들어오지 않아야 한다. 그래서 비공개·비오픈소스 앱은 앱 저장소에서 `scripts/build-app.sh`로 패키지만 만들고, 그 패키지는 데이터 볼륨에만 얹는다(이 저장소에 커밋하지 않는다).

## 남은 일

1. **이미지 안의 `/licenses`.** 지금 이미지에는 Flutter의 `NOTICES.Z`·`LICENSE.embedder-archive.md`·OFL 말고 라이선스 전문이 없다. 빌드에서 LICENSE, NOTICE, 이 문서, `licenses/dependencies.md`, Hex 패키지와 Rust crate의 LICENSE 파일(예: `cargo about`)을 모아 `/licenses`에 넣는다.
2. **소스 묶음.** 릴리스마다 GRUB·glibc(그리고 linux-min을 내면 그 커널)의 대응 소스 링크 또는 묶음을 릴리스 자산으로 올린다.
3. **버전 자동 기록.** musl, OpenSSL, zlib, zstd, GCC, glibc, GRUB 버전은 지금 손으로 적었다(빌드 이미지에서 `apk info -v`, `dpkg -l`로 확인). 빌드가 `build/out/locks/`에 함께 남기게 하고 `gen-licenses.sh`가 읽게 한다.
