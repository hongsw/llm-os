# Low-spec model bench (docs/low-spec-models.ko.md). Built and run on the
# NucBoxG3 (Intel N100, AVX2, no AVX-512) under Docker Desktop / WSL2:
#
#   docker build -t llmos-lowspec bench/low-spec
#   docker run --rm --cpuset-cpus=0,1 --cpus=2 --memory=3g --memory-swap=3g \
#     -v lowspec-models:/models -v %CD%\out:/out llmos-lowspec /bench/run-speed.sh
#
# Engines are built inside the image with -march=native, so build it on the
# machine that runs it. Pinned versions:
#   llama.cpp  b13171 (the same release docs/perf-nucboxg3.md used)
#   bitnet.cpp microsoft/BitNet 0b341e582afbf9e1011f24744b554c96a3477eb5
#   matmulfreellm ridgerchu/matmulfreellm 8222c153636c04bc322f1c99d927ff4499c40a06
FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
      build-essential cmake git ca-certificates curl clang lld python3 python3-venv python3-pip \
      python3-numpy procps time && rm -rf /var/lib/apt/lists/*

# llama.cpp (Qwen2.5-0.5B-Instruct Q4_K_M)
RUN git clone --depth 1 -b b13171 https://github.com/ggml-org/llama.cpp /src/llama.cpp && \
    cmake -S /src/llama.cpp -B /src/llama.cpp/build -DCMAKE_BUILD_TYPE=Release -DGGML_NATIVE=ON \
      -DLLAMA_CURL=OFF -DLLAMA_BUILD_TESTS=OFF && \
    cmake --build /src/llama.cpp/build -j4 --target llama-server llama-cli

# bitnet.cpp, I2_S kernels (what setup_env.py -q i2_s does on x86_64, minus the
# model download and conversion: the official GGUF is used as is)
RUN git clone --recursive https://github.com/microsoft/BitNet /src/BitNet && \
    cd /src/BitNet && git checkout 0b341e582afbf9e1011f24744b554c96a3477eb5 && \
    git submodule update --init --recursive && \
    python3 utils/codegen_tl2.py --model bitnet_b1_58-3B --BM 160,320,320 --BK 96,96,96 --bm 32,32,32 && \
    cmake -B build -DBITNET_X86_TL2=OFF -DCMAKE_C_COMPILER=clang -DCMAKE_CXX_COMPILER=clang++ \
      -DLLAMA_BUILD_TOOLS=ON -DLLAMA_BUILD_EXAMPLES=ON -DLLAMA_BUILD_COMMON=ON \
      -DLLAMA_BUILD_SERVER=ON -DCMAKE_BUILD_TYPE=Release && \
    cmake --build build -j4 --config Release --target llama-server llama-cli

# MatMul-free LM, CPU attempt: CPU-only PyTorch, transformers of the model's era
RUN python3 -m venv /venv && \
    /venv/bin/pip install --no-cache-dir torch==2.3.1 --index-url https://download.pytorch.org/whl/cpu && \
    /venv/bin/pip install --no-cache-dir "transformers==4.40.2" einops ninja "numpy<2" safetensors setuptools && \
    git clone https://github.com/ridgerchu/matmulfreellm /src/matmulfreellm && \
    cd /src/matmulfreellm && git checkout 8222c153636c04bc322f1c99d927ff4499c40a06 && \
    /venv/bin/pip install --no-cache-dir --no-deps --no-build-isolation -e .

COPY *.py *.sh /bench/
RUN chmod +x /bench/*.sh
WORKDIR /out
