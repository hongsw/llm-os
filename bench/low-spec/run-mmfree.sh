#!/bin/sh
# run-mmfree.sh: the MatMul-free LM CPU attempt. Each step's outcome goes to
# /out/mmfree.log; a failure is a result, not an error of this script.
set -u
O=/out; L=$O/mmfree.log
step() { echo "=== $*" | tee -a $L; }
step "1. import mmfreelm as installed (no triton)"
/venv/bin/python -c "import torch, mmfreelm; print('ok', torch.__version__)" >>$L 2>&1; echo "exit $?" | tee -a $L
if ! /venv/bin/python -c "import mmfreelm" 2>/dev/null; then
  step "2. pip install triton==2.3.1 (the version torch 2.3.1 pairs with) and retry"
  /venv/bin/pip install --no-cache-dir triton==2.3.1 >>$L 2>&1; echo "pip exit $?" | tee -a $L
  /venv/bin/python -c "import torch, mmfreelm; print('ok', torch.__version__)" >>$L 2>&1; echo "exit $?" | tee -a $L
fi
step "3. speed run (float32, 2 threads), 3 cold starts"
timeout 3600 python3 /bench/speed.py --label mmfree370m-torchcpu --out $O/speed.jsonl --server-log $O/server-mmfree.log \
  --load-timeout 600 --gen-timeout 1800 -- /venv/bin/python /bench/mmfree-server.py --model /models/MMfreeLM-370M --threads 2 \
  >>$L 2>&1; echo "exit $?" | tee -a $L
tail -60 $O/server-mmfree.log >>$L 2>/dev/null
step "4. speed run with the pure-PyTorch kernels (mmfree_cpu.py), float32, 2 threads, 3 cold starts"
timeout 5400 python3 /bench/speed.py --label mmfree370m-torchcpu-patched --out $O/speed.jsonl --server-log $O/server-mmfree-cpu.log \
  --load-timeout 600 --gen-timeout 3000 -- /venv/bin/python /bench/mmfree-server.py --model /models/MMfreeLM-370M --threads 2 --cpu-patch \
  >>$L 2>&1; echo "exit $?" | tee -a $L
tail -30 $O/server-mmfree-cpu.log >>$L 2>/dev/null
echo MMFREE_DONE
