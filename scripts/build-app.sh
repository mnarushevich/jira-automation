#!/bin/zsh

set -euo pipefail

SCRIPT_DIR="${0:A:h}"
ROOT_DIR="${SCRIPT_DIR:h}"
APP_DIR="${ROOT_DIR}/dist/Jira Codex.app"
CONTENTS_DIR="${APP_DIR}/Contents"
MACOS_DIR="${CONTENTS_DIR}/MacOS"

cd "${ROOT_DIR}"

mkdir -p "${ROOT_DIR}/.build-cache/clang"
export CLANG_MODULE_CACHE_PATH="${ROOT_DIR}/.build-cache/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="${ROOT_DIR}/.build-cache/clang"

swift build \
  --configuration release \
  --product JiraCodex \
  --disable-sandbox \
  --scratch-path "${ROOT_DIR}/.build"

rm -rf "${APP_DIR}"
mkdir -p "${MACOS_DIR}"

cp "${ROOT_DIR}/.build/release/JiraCodex" "${MACOS_DIR}/JiraCodex"
cp "${ROOT_DIR}/Packaging/Info.plist" "${CONTENTS_DIR}/Info.plist"
cp "${ROOT_DIR}/Packaging/PkgInfo" "${CONTENTS_DIR}/PkgInfo"

codesign --force --deep --sign - "${APP_DIR}"

echo "Built ${APP_DIR}"
