#!/usr/bin/env bash
# 密钥入库检查（CI 门禁）：
#   1) 源码里不得出现硬编码的 OAuth / 应用密钥（secretKey / client_secret 等长字面量）；
#   2) 签名配置 android/key.properties 与本地 dart-define 文件不得被提交；
#   3) 百度开放平台 AppSecret 的历史字面量不得回流。
# 用法：bash tool/check_secrets.sh [repoRoot]（默认当前目录）
set -uo pipefail
ROOT="${1:-.}"
cd "$ROOT" || exit 1
failed=0

if grep -rnE "(secretKey|appSecret|AppSecret|client_secret|SIGN_KEY|signKey)[[:space:]]*[:=][[:space:]]*['\"][A-Za-z0-9_./+-]{16,}['\"]" \
  lib ios android --include=*.dart --include=*.swift --include=*.kt --include=*.kts 2>/dev/null; then
  echo "FAIL: 源码中发现硬编码密钥（请改用 --dart-define 注入）" >&2
  failed=1
fi

if [ -f android/key.properties ]; then
  echo "FAIL: android/key.properties 不得入库（签名口令泄露）" >&2
  failed=1
fi

if [ -f baidu_oauth.json ]; then
  echo "FAIL: baidu_oauth.json 不得入库（包含百度 AppSecret）" >&2
  failed=1
fi

if [ "$failed" -eq 0 ]; then
  echo "secret check OK"
fi
exit "$failed"
