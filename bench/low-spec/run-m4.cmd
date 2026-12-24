@echo off
rem run-m4.cmd MODEL [REPEAT]  (NucBoxG3, Docker Desktop; repository copy in the current directory)
rem Model side: llmos-lowspec, CPUs 0-1, 3 GB. Harness side: elixir:1.18, CPUs 2-3.
docker network create lowspec >nul 2>&1
docker rm -f lowspec-model >nul 2>&1
docker run -d --name lowspec-model --network lowspec --cpuset-cpus=0,1 --cpus=2 --memory=3g --memory-swap=3g ^
  -v lowspec-models:/models -v %CD%\bench\low-spec:/bench -v %CD%\out:/out llmos-lowspec sh -c "/venv/bin/pip install -q triton==2.3.1 >/dev/null 2>&1; /bench/run-m4-model.sh %1"
ping -n 61 127.0.0.1 >nul
docker run --rm --name lowspec-harness --network lowspec --cpuset-cpus=2,3 -v %CD%:/repo -v %CD%\out:/out ^
  elixir:1.18 sh /repo/bench/low-spec/run-m4-harness.sh %1 %2
echo M4_EXIT=%ERRORLEVEL%
docker logs lowspec-model > out\m4-model-%1.log 2>&1
docker rm -f lowspec-model >nul 2>&1
