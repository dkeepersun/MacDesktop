#!/bin/bash
# 远程桌面长时间稳定性测试（DKS-273）。参数原样转给 scripts/soak.py，用法见 scripts/soak.sh --help。
# 不在 scripts/verify.sh 里运行；自测是 python3 scripts/test_soak.py。
set -euo pipefail

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
exec python3 "$script_dir/soak.py" "$@"
