# 게이트 2: Rustler NIF를 `beam.smp`에 정적 링크

결과: **통과** (2026-12-13). 리눅스 참조 커널과 Asterinas 양쪽 게스트에서 Elixir가 Rust 함수를 호출했다.

```
LLMOS nif loaded add(40,2)=42 echo="rust echo: 안녕 unikernel"
LLMOS nif info [{"crate_version", "0.1.0"}, {"llm", "true"}, {"llama", "true"}, {"compiled_avx2", "true"}, {"compiled_fma", "true"}, {"compiled_f16c", "true"}, {"threads", "2"}, {"cpu_avx2", "true"}, {"cpu_fma", "true"}, {"cpu_avx512f", "true"}]
```

## 어떻게 링크되는가

게스트에는 `dlopen`이 없으므로 "NIF 로드"는 빌드 때의 링크 한 번이 전부다. 업스트림 서브모듈은 수정하지 않는다.

1. `native/llmos_nif`(rustler 0.39)를 `crate-type = ["staticlib"]`, `--target x86_64-unknown-linux-musl`로 빌드해 `llmos_nif.a`를 만든다. rustler는 `<크레이트명>_nif_init` 심볼(`llmos_nif_nif_init`)을 내보낸다.
2. 업스트림 Dockerfile의 `otp-cross` 단계(크로스 빌드 트리와 오브젝트가 남아 있음)를 이미지 `llmos-otp-cross`로 빌드해 두고, 그 위에서 에뮬레이터만 다시 링크한다.

   ```sh
   make emulator TARGET=x86_64-alpine-linux-musl \
     STATIC_NIFS="…/asn1rt_nif.a …/crypto.a /nif/llmos_nif.a" LDFLAGS="-static -fuse-ld=lld …"
   ```

   `STATIC_NIFS`는 configure의 `--enable-static-nifs` 목록을 대체한다. ERTS의 `make_driver_tab`이 아카이브 파일명에서 `<이름>_nif_init`을 만들어 `erts_static_nif_tab`에 넣으므로 **아카이브 이름이 곧 심볼 이름**이어야 한다(`llmos_nif.a` ↔ `llmos_nif_nif_init`). `driver_tab.c`를 지우고 다시 만들게 해야 한다.
3. Elixir 쪽은 `:erlang.load_nif(~c"llmos_nif", 0)`. 정적 NIF는 `ERL_NIF_INIT`에 적힌 모듈 이름(`Elixir.LlmOs.Native`)으로 찾으므로 경로 인자는 이름표일 뿐이다. 빌드 호스트의 일반 `beam.smp`에는 이 항목이 없으니 `@on_load`는 실패해도 `:ok`를 돌려주고 결과만 `persistent_term`에 남긴다(`LlmOs.Native.loaded?/0`).

빌드 단계는 링크 후 `llvm-nm`으로 `llmos_nif_nif_init`이 `beam.smp`에 있는지, `file`/`readelf`로 정적 링크이고 `PT_INTERP`가 없는지 확인하고 아니면 실패한다.

## 알아 둘 것

- Rust `staticlib`(musl)에는 libc가 들어 있지 않고 `_Unwind_*`가 미해결로 남는다. `beam.smp` 링크 때 sysroot의 `libgcc_eh`가 채운다. `panic = "unwind"`를 유지했고 rustler가 NIF 경계에서 패닉을 잡는다.
- lld는 아카이브 순서를 가리지 않으므로 추가 라이브러리를 `LDFLAGS`에 실어도 된다(게이트 3의 llama.cpp가 이 방식).
- `RUSTFLAGS=-C target-cpu=x86-64-v3`(AVX2·FMA·F16C)로 빌드한다. `--target`을 명시해야 이 플래그가 빌드 스크립트와 proc macro에 새지 않는다. 게스트 CPU가 이 명령어들을 제공해야 하므로 QEMU는 `-cpu host,+x2apic`으로 띄운다(업스트림 기본값 `Icelake-Server`는 AMD 호스트에서 경고를 낸다).
- 크기: `beam.smp` 9.9 MB(업스트림) → 17.3 MB(candle 포함) → 24.9 MB(candle + llama.cpp), initramfs 9.6 MB → 15.8 MB.

## 재현

```sh
git clone --recurse-submodules <이 저장소> && cd llm-os
NIF_FEATURES="" scripts/build.sh initramfs      # add/echo만 든 NIF (게이트 2만 볼 때)
scripts/build.sh kernel-asterinas kernel-linux
scripts/boot-test.sh g2 60 "LLMOS nif loaded"   # Asterinas; KERNEL=linux 이면 리눅스 참조 커널
```

빌드 시간(linux-builder, JOBS=6): 업스트림 OTP·Elixir 단계 828초(한 번만, 이후 이미지 재사용), NIF + 재링크 + 릴리스 약 2~4분, 변경이 Elixir뿐이면 약 20초.
