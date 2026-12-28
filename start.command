#!/bin/bash
set -u
umask 077
cd "$(dirname "$0")"

# 按优先级探测 Python 3.12+：先版本化命令，再 unversioned python3，最后兜底 brew opt 绝对路径。
find_python() {
  local cand
  for cand in \
    "$(command -v python3.15 2>/dev/null)" \
    "$(command -v python3.14 2>/dev/null)" \
    "$(command -v python3.13 2>/dev/null)" \
    "$(command -v python3.12 2>/dev/null)" \
    "$(command -v python3 2>/dev/null)" \
    /opt/homebrew/opt/python@3.15/bin/python3.15 \
    /opt/homebrew/opt/python@3.14/bin/python3.14 \
    /opt/homebrew/opt/python@3.13/bin/python3.13 \
    /opt/homebrew/opt/python@3.12/bin/python3.12; do
    [ -n "$cand" ] || continue
    if "$cand" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 12) else 1)' 2>/dev/null; then
      printf '%s\n' "$cand"
      return 0
    fi
  done
  return 1
}

PYTHON_BIN="$(find_python)"
if [ -z "$PYTHON_BIN" ]; then
  echo "错误：未找到 Python 3.12 或更高版本。请先安装，例如：brew install python@3.15" >&2
  exit 127
fi
exec "$PYTHON_BIN" server.py --launcher
