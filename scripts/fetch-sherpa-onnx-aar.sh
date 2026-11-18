#!/usr/bin/env bash
# 在仓库根目录运行：bash scripts/fetch-sherpa-onnx-aar.sh
# 来源：GitHub 官方 v1.13.6 release，asset id 519088878（API 同时公布下列 SHA）。
set -euo pipefail
root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
output="$root/app_shell/android/app/libs/sherpa-onnx-1.13.6.aar"
sha=0012d9a28f15bd6fb966b62b70a75da3990512fdccce28b83098248ce4be1698
url=https://github.com/k2-fsa/sherpa-onnx/releases/download/v1.13.6/sherpa-onnx-1.13.6.aar
verify() {
    printf '%s  %s\n' "$sha" "$1" | sha256sum --check --status
}
if [[ -e "$output" ]]; then
    if verify "$output"; then
        printf '已校验并复用 sherpa-onnx 1.13.6 AAR：%s\n' "$output"
        exit 0
    fi
    printf '现有 AAR 校验失败，未覆盖文件；请检查并移走该文件后重试：%s\n' "$output" >&2
    exit 1
fi
mkdir -p -- "$(dirname -- "$output")"
# 临时文件与目标在同一文件系统；只有完整校验通过才原子重命名。
partial=$(mktemp "${output}.partial.XXXXXX")
trap 'rm -f -- "$partial"' EXIT
curl --fail --location --proto '=https' --proto-redir '=https' --output "$partial" "$url"
if ! verify "$partial"; then
    printf '下载 AAR 的 SHA-256 不匹配，拒绝安装。\n' >&2
    exit 1
fi
mv -- "$partial" "$output"
printf '已准备 sherpa-onnx 1.13.6 AAR：%s\n' "$output"
