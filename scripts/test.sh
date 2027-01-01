#!/bin/zsh
# Builds once, runs the test groups side by side, then the speed test alone so nothing competes with it.
cd "${0:A:h}/.."
swift build --build-tests 2>&1 | grep -E "error:" | cut -c1-240
[[ ${pipestatus[1]} == 0 ]] || { echo "build failed"; exit 1 }
run() { swift test --skip-build "$@" 2>&1 | grep -E "✘|↳   |Test run with|64 bands|3D:|bass:" | cut -c1-240; return ${pipestatus[1]} }
pids=()
run --filter EngineTests --skip fastEnough & pids+=$!
run --filter CoreTests & pids+=$!
run --filter EffectTests & pids+=$!
bad=0
for p in $pids; do wait $p || bad=1; done
run --filter fastEnough || bad=1
exit $bad
