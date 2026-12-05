#!/bin/bash
# install.sh —— 仓颉 SDK 安装脚本（Linux）
# 由 .github/actions/setup-cangjie/action.yml 调用，
# 通过环境变量 INPUT_OS / INPUT_VERSION / INPUT_URL_OVERRIDE / INPUT_SHA_OVERRIDE 传参。
#
# 本文件必须以 LF 行尾入库（CRLF 的 shell 脚本在 Linux 上会报 "bad interpreter"），
# 仓库根的 .gitattributes 已用 `*.sh text eol=lf` 保证。

set -euo pipefail

INPUT_OS="${INPUT_OS:-linux}"
INPUT_VERSION="${INPUT_VERSION:-1.2.0}"
INPUT_URL_OVERRIDE="${INPUT_URL_OVERRIDE:-}"
INPUT_SHA_OVERRIDE="${INPUT_SHA_OVERRIDE:-}"

# 内置下载源表：objectKey 是官方对象存储的文件 ID，与版本一一对应，
# 所以按 "${OS}_${VERSION}" 整条列举，而不是用变量拼 key。
# 维护方式：抓 https://cangjie-lang.cn/download/<version> 的前端 JS chunk 搜文件名，
#          可同时得到 objectKey 与 sha256；再用 HEAD 核对 Content-Length。
case "${INPUT_OS}_${INPUT_VERSION}" in
  linux_1.2.0)
    DEFAULT_URL="https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-linux-x64-1.2.0.tar.gz&objectKey=6ab1e26eece1f87ff5befa73"
    DEFAULT_SHA="8c5fd944cd9cc51ee63d4a240e3ecc4f540345dae1468e8b47c927ecf2ba998f"
    ;;
  linux_1.1.0)
    DEFAULT_URL="https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-linux-x64-1.1.0.tar.gz&objectKey=69e9d50c21f5a8178d6fd219"
    DEFAULT_SHA="5ce7e8c8523aad9cf5965f818249e1a39f10788963aef7c5852697a3ac964060"
    ;;
  linux-arm64_1.2.0)
    DEFAULT_URL="https://cangjie-lang.cn/v1/files/auth/downLoad?nsId=142267&fileName=cangjie-sdk-linux-aarch64-1.2.0.tar.gz&objectKey=6ab1e26eece1f87ff5befa72"
    DEFAULT_SHA="40e3962472d6d1b181e685198b193b904a385ac8dbbdff8aa9c52c4bb6f6e0f1"
    ;;
  *)
    DEFAULT_URL=""
    DEFAULT_SHA=""
    ;;
esac

url="${INPUT_URL_OVERRIDE:-$DEFAULT_URL}"
sha="${INPUT_SHA_OVERRIDE:-$DEFAULT_SHA}"

if [ -z "$url" ]; then
  echo "::error::未在内置表中找到 ${INPUT_OS} / ${INPUT_VERSION} 的 SDK 下载地址；请用 url-override 覆盖，或在 install.sh 的内置表中补充该组合"
  exit 1
fi

mkdir -p "$RUNNER_TEMP/cangjie-sdk"
echo "==> 下载仓颉 SDK: $url"
curl -fL --retry 3 --retry-delay 2 -o "$RUNNER_TEMP/cangjie-sdk.tar.gz" "$url"

if [ -n "$sha" ]; then
  echo "==> 校验 SHA-256: $sha"
  # macOS 自带 shasum（无 sha256sum），两者 -c 的输入格式一致
  if command -v sha256sum >/dev/null 2>&1; then
    echo "$sha  $RUNNER_TEMP/cangjie-sdk.tar.gz" | sha256sum -c -
  else
    echo "$sha  $RUNNER_TEMP/cangjie-sdk.tar.gz" | shasum -a 256 -c -
  fi
else
  echo "::warning::平台 ${INPUT_OS} 未配置 SHA-256，跳过校验"
fi

echo "==> 解压到: $RUNNER_TEMP/cangjie-sdk"
tar -xzf "$RUNNER_TEMP/cangjie-sdk.tar.gz" -C "$RUNNER_TEMP/cangjie-sdk"

# 用 envsetup.sh 定位 SDK 根目录（GNU find 与 BSD find 都支持 -maxdepth）
CANGJIE_HOME="$(dirname "$(find "$RUNNER_TEMP/cangjie-sdk" -maxdepth 2 -name envsetup.sh | head -n1)")"
if [ -z "$CANGJIE_HOME" ]; then
  echo "::error::解压后未找到 envsetup.sh"
  exit 1
fi

echo "CANGJIE_HOME=$CANGJIE_HOME" >> "$GITHUB_ENV"
echo "$CANGJIE_HOME/bin"           >> "$GITHUB_PATH"
echo "$CANGJIE_HOME/tools/bin"     >> "$GITHUB_PATH"

case "$INPUT_OS" in
  linux)
    lib_dir="$CANGJIE_HOME/runtime/lib/linux_x86_64_cjnative"
    ;;
  linux-arm64)
    lib_dir="$CANGJIE_HOME/runtime/lib/linux_aarch64_cjnative"
    ;;
esac

if [ -n "${lib_dir:-}" ]; then
  # 已有 LD_LIBRARY_PATH 时追加，避免留下结尾的冒号（空项在某些 libloader 下会告警）
  new_ld="$lib_dir:$CANGJIE_HOME/tools/lib"
  if [ -n "${LD_LIBRARY_PATH:-}" ]; then
    new_ld="$new_ld:$LD_LIBRARY_PATH"
  fi
  echo "LD_LIBRARY_PATH=$new_ld" >> "$GITHUB_ENV"
fi

echo "cangjie-home=$CANGJIE_HOME" >> "$GITHUB_OUTPUT"
echo "==> 已安装到: $CANGJIE_HOME"
"$CANGJIE_HOME/bin/cjc" --version || true
