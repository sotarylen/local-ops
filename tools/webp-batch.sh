#!/usr/bin/env bash
# 批量把图片转换为 WebP：供「总控台」批处理任务（kind=task）使用的非交互脚本。
#
# 脚本不读取标准输入，全部设置通过命令行参数传入；逐文件输出进度行，
# 可直接在总控台「日志中心」查看实时进度与失败原因。
#
# 退出码：0 全部成功（或没有可处理的图片）、1 存在失败项、2 参数或环境错误、
#         130 用户取消（SIGINT/SIGTERM，与总控台任务取消协议一致）。

set -uo pipefail

DIR=''
OUT_DIR=''
ENGINE='auto'
QUALITY=85
MAX_WIDTH=2560
NICE_LEVEL=19
DELETE_SOURCE=0
DRY_RUN=0
ENGINE_KIND=''
ENGINE_PATH=''
CURRENT_OUT=''
LAST_DIR=''
START_EPOCH=$(date +%s)

die() {
  printf '错误: %s\n' "$1" >&2
  exit "${2:-2}"
}

usage() {
  cat <<'USAGE'
用法: webp-batch.sh [选项]

把「待处理目录」（含子目录）下的 jpg/jpeg/png/bmp/tif/tiff 转换为 WebP。
图片只缩小不放大；单个文件失败不会中断整批处理。

选项:
  -d, --dir <目录>        待处理目录（默认: 当前工作目录）
  -o, --out <目录>        输出根目录，按源文件相对路径镜像存放
                          （默认: 与每张源图同级的 webp/ 子目录）
  -e, --engine <引擎>     转换引擎: auto | cwebp | magick（默认 auto，优先 cwebp）
  -q, --quality <1-100>   转换质量，越大越清晰、文件越大（默认 85）
  -w, --max-width <像素>  最大宽度，超出则等比缩小；0 表示不缩放（默认 2560）
  -D, --delete-source     转换成功后删除源文件（默认保留）
      --keep-source       保留源文件（默认）
      --dry-run           只列出将处理的文件与输出位置，不执行转换
      --nice <0-20>       以指定 nice 值运行（默认 19 = 最低优先级，给其他应用让道；
                          0 表示不调整）。通过 exec 重新拉起，PID 与进程组不变
  -h, --help              显示本帮助

引擎: cwebp 由 brew install webp 提供；magick 由 brew install imagemagick 提供。
      macOS 自带的 sips 不支持写 WebP，不能作为转换引擎。

示例:
  bash tools/webp-batch.sh --dir ~/Pictures/Processing --quality 80 --delete-source
  bash tools/webp-batch.sh -d ./assets -e magick -w 1600

总控台: 「添加批处理任务」→「选择脚本」选中本脚本，再在命令末尾追加参数；
        卡片的工作区文件夹会作为默认的待处理目录。
USAGE
}

# 展开 ~ 前缀（本脚本不使用 eval，避免路径被二次解析）。
expand_tilde() {
  case "$1" in
    '~') printf '%s' "$HOME" ;;
    '~/'*) printf '%s/%s' "$HOME" "${1:2}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# $1 值 $2 最小值 $3 最大值 $4 选项名
require_int() {
  case "$1" in
    ''|*[!0-9]*) die "$4 必须是整数，当前值: $1" ;;
  esac
  if [ "${#1}" -gt 9 ] || [ "$1" -lt "$2" ] || [ "$1" -gt "$3" ]; then
    die "$4 必须在 $2-$3 之间，当前值: $1"
  fi
}

# 优先 PATH，其次 Homebrew 常见目录（Finder 启动的进程往往没有完整 PATH）。
find_bin() {
  local found=''
  found=$(command -v "$1" 2>/dev/null) && [ -n "$found" ] && {
    printf '%s' "$found"
    return 0
  }
  for prefix in /opt/homebrew/bin /usr/local/bin; do
    if [ -x "$prefix/$1" ]; then
      printf '%s' "$prefix/$1"
      return 0
    fi
  done
  return 1
}

# $1 源文件 → 输出文件
target_for() {
  local base=''
  if [ -n "$OUT_DIR" ]; then
    base="${1#"$DIR"/}"
    printf '%s/%s.webp' "$OUT_DIR" "${base%.*}"
  else
    base="${1##*/}"
    printf '%s/webp/%s.webp' "${1%/*}" "${base%.*}"
  fi
}

file_size() {
  local size=0
  size=$(stat -f%z "$1" 2>/dev/null) || size=0
  printf '%s' "$size"
}

human_size() {
  local bytes=$1
  if [ "$bytes" -ge 1048576 ]; then
    printf '%d.%d MB' "$((bytes / 1048576))" "$(((bytes % 1048576) * 10 / 1048576))"
  elif [ "$bytes" -ge 1024 ]; then
    printf '%d.%d KB' "$((bytes / 1024))" "$(((bytes % 1024) * 10 / 1024))"
  else
    printf '%d B' "$bytes"
  fi
}

# $1 源文件 $2 输出文件；失败原因走 stderr，由调用方统一展示。
convert_one() {
  if [ "$ENGINE_KIND" = 'cwebp' ]; then
    if [ "$MAX_WIDTH" -gt 0 ]; then
      "$ENGINE_PATH" -quiet -q "$QUALITY" -resize "$MAX_WIDTH" 0 -resize_mode down_only -mt "$1" -o "$2"
    else
      "$ENGINE_PATH" -quiet -q "$QUALITY" -mt "$1" -o "$2"
    fi
  else
    if [ "$MAX_WIDTH" -gt 0 ]; then
      "$ENGINE_PATH" "$1" -resize "${MAX_WIDTH}x>" -quality "$QUALITY" -strip "$2"
    else
      "$ENGINE_PATH" "$1" -quality "$QUALITY" -strip "$2"
    fi
  fi
}

# 总控台中止任务时按进程组发信号：立即收尾并按 130 退出。
on_signal() {
  if [ -n "$CURRENT_OUT" ]; then
    rm -f "$CURRENT_OUT"
  fi
  printf '\n已取消: 收到中断信号，停止处理剩余文件。\n' >&2
  exit 130
}

collect_images() {
  find "$DIR" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \
    -o -iname '*.bmp' -o -iname '*.tif' -o -iname '*.tiff' \) -print0 2>/dev/null
}

# 支持 --option=value 与 --option value 两种写法。
args=()
for arg in "$@"; do
  case "$arg" in
    --*=*) args+=("${arg%%=*}" "${arg#*=}") ;;
    *) args+=("$arg") ;;
  esac
done
# 保存规范化后的原始参数：下面的解析循环会用 shift 消耗位置参数，
# 而 nice 重新拉起时必须以最初的参数重建命令行（否则选项全部丢失）。
ORIGINAL_ARGS=()
if [ "${#args[@]}" -gt 0 ]; then
  ORIGINAL_ARGS=("${args[@]}")
  set -- "${args[@]}"
else
  set --
fi

while [ $# -gt 0 ]; do
  case "$1" in
    -d|--dir) [ $# -ge 2 ] || die "选项 $1 缺少参数"; DIR="$2"; shift 2 ;;
    -o|--out) [ $# -ge 2 ] || die "选项 $1 缺少参数"; OUT_DIR="$2"; shift 2 ;;
    -e|--engine) [ $# -ge 2 ] || die "选项 $1 缺少参数"; ENGINE="$2"; shift 2 ;;
    -q|--quality) [ $# -ge 2 ] || die "选项 $1 缺少参数"; QUALITY="$2"; shift 2 ;;
    -w|--max-width) [ $# -ge 2 ] || die "选项 $1 缺少参数"; MAX_WIDTH="$2"; shift 2 ;;
    -D|--delete-source) DELETE_SOURCE=1; shift ;;
    --keep-source) DELETE_SOURCE=0; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    --nice) [ $# -ge 2 ] || die "选项 $1 缺少参数"; NICE_LEVEL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) die "未知选项: $1（用 --help 查看用法）" ;;
    *) die "多余的参数: $1（用 --help 查看用法）" ;;
  esac
done

# 最低优先级运行：exec 重新拉起自己，PID 与进程组不变，
# 总控台的运行令牌 / 进程组身份校验因此不受影响。
# WEBP_BATCH_NICE=1 是防循环标记；重新拉起前先探测 nice 是否真的可用。
require_int "$NICE_LEVEL" 0 20 '--nice'
NICE_APPLIED=0
if [ "$NICE_LEVEL" -gt 0 ]; then
  if [ "${WEBP_BATCH_NICE:-0}" = '1' ]; then
    NICE_APPLIED=1   # 已由本脚本重新拉起，优先级已生效
  elif [ -f "$0" ] && command -v nice >/dev/null 2>&1 \
       && nice -n "$NICE_LEVEL" true 2>/dev/null; then
    if [ "${#ORIGINAL_ARGS[@]}" -gt 0 ]; then
      exec env WEBP_BATCH_NICE=1 nice -n "$NICE_LEVEL" /bin/bash "$0" "${ORIGINAL_ARGS[@]}"
    fi
    exec env WEBP_BATCH_NICE=1 nice -n "$NICE_LEVEL" /bin/bash "$0"
  else
    printf '警告: 无法设置调度优先级（nice 不可用），改以默认优先级运行。\n' >&2
  fi
fi

trap on_signal INT TERM

if [ -z "$DIR" ]; then
  DIR='.'
fi
DIR=$(expand_tilde "$DIR")
if [ ! -d "$DIR" ]; then
  die "待处理目录不存在或不可访问: $DIR"
fi
DIR=$(cd "$DIR" && pwd -P) || die "无法进入待处理目录: $DIR"

if [ -n "$OUT_DIR" ]; then
  OUT_DIR=$(expand_tilde "$OUT_DIR")
  mkdir -p "$OUT_DIR" || die "无法创建输出目录: $OUT_DIR"
  OUT_DIR=$(cd "$OUT_DIR" && pwd -P) || die "无法进入输出目录: $OUT_DIR"
fi

require_int "$QUALITY" 1 100 '--quality'
require_int "$MAX_WIDTH" 0 100000 '--max-width'

if [ "$DELETE_SOURCE" -eq 1 ] && [ "$DIR" = '/' ]; then
  die '拒绝在根目录上执行删除源文件操作，请改用具体的图片目录'
fi

case "$ENGINE" in
  auto)
    if ENGINE_PATH=$(find_bin cwebp); then
      ENGINE_KIND='cwebp'
    elif ENGINE_PATH=$(find_bin magick); then
      ENGINE_KIND='magick'
    elif ENGINE_PATH=$(find_bin convert); then
      ENGINE_KIND='magick'
    else
      die '未找到可用的转换引擎，请先安装: brew install webp 或 brew install imagemagick'
    fi
    ;;
  cwebp)
    if ENGINE_PATH=$(find_bin cwebp); then
      ENGINE_KIND='cwebp'
    else
      die '未找到 cwebp，请先安装: brew install webp'
    fi
    ;;
  magick)
    if ENGINE_PATH=$(find_bin magick); then
      ENGINE_KIND='magick'
    elif ENGINE_PATH=$(find_bin convert); then
      ENGINE_KIND='magick'
    else
      die '未找到 ImageMagick（magick/convert），请先安装: brew install imagemagick'
    fi
    ;;
  *) die "--engine 只能是 auto / cwebp / magick，当前值: $ENGINE" ;;
esac

files=()
if printf '' | sort -z >/dev/null 2>&1; then
  while IFS= read -r -d '' img; do files+=("$img"); done < <(collect_images | sort -z)
else
  while IFS= read -r -d '' img; do files+=("$img"); done < <(collect_images)
fi
TOTAL=${#files[@]}

printf '待处理目录: %s\n' "$DIR"
if [ -n "$OUT_DIR" ]; then
  printf '输出目录:   %s（按源文件相对路径镜像）\n' "$OUT_DIR"
else
  printf '输出方式:   与源图同级的 webp/ 子目录\n'
fi
printf '转换引擎:   %s（%s）\n' "$ENGINE_KIND" "$ENGINE_PATH"
printf '质量:       %s\n' "$QUALITY"
if [ "$NICE_APPLIED" -eq 1 ] && [ "$NICE_LEVEL" -ge 19 ]; then
  printf '调度优先级: nice %s（最低，给其他应用让道）\n' "$NICE_LEVEL"
elif [ "$NICE_APPLIED" -eq 1 ]; then
  printf '调度优先级: nice %s（数值越大优先级越低）\n' "$NICE_LEVEL"
elif [ "$NICE_LEVEL" -eq 0 ]; then
  printf '调度优先级: 未调整（--nice 0）\n'
else
  printf '调度优先级: 未调整（nice 不可用）\n'
fi
if [ "$MAX_WIDTH" -gt 0 ]; then
  printf '最大宽度:   %s px（只缩小，不放大）\n' "$MAX_WIDTH"
else
  printf '最大宽度:   不缩放\n'
fi
if [ "$DELETE_SOURCE" -eq 1 ]; then
  printf '源文件:     转换成功后删除\n'
else
  printf '源文件:     保留\n'
fi

if [ "$TOTAL" -eq 0 ]; then
  printf '在 %s 下未找到任何图片（支持 jpg/jpeg/png/bmp/tif/tiff）\n' "$DIR"
  exit 0
fi
printf '图片数量:   %s\n\n' "$TOTAL"

if [ "$DRY_RUN" -eq 1 ]; then
  index=0
  for img in "${files[@]}"; do
    index=$((index + 1))
    printf '[%d/%d] %s -> %s\n' "$index" "$TOTAL" "$img" "$(target_for "$img")"
  done
  printf '（--dry-run: 未执行转换）\n'
  exit 0
fi

SUCCESS=0
FAILED=0
SRC_BYTES=0
OUT_BYTES=0
INDEX=0
WIDTH=${#TOTAL}

for img in "${files[@]}"; do
  INDEX=$((INDEX + 1))
  percent=$((INDEX * 100 / TOTAL))
  out=$(target_for "$img")
  out_parent=${out%/*}
  if [ "$out_parent" != "$LAST_DIR" ]; then
    if ! mkdir -p "$out_parent"; then
      FAILED=$((FAILED + 1))
      printf '[%*d/%d] %3d%%  失败 %s（无法创建输出目录: %s）\n' "$WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$out_parent"
      continue
    fi
    LAST_DIR=$out_parent
  fi
  CURRENT_OUT=$out
  err=$(convert_one "$img" "$out" 2>&1)
  status=$?
  if [ "$status" -eq 0 ] && [ -s "$out" ]; then
    src_bytes=$(file_size "$img")
    out_bytes=$(file_size "$out")
    SRC_BYTES=$((SRC_BYTES + src_bytes))
    OUT_BYTES=$((OUT_BYTES + out_bytes))
    note=''
    if [ "$DELETE_SOURCE" -eq 1 ]; then
      if rm -f "$img"; then note='（源文件已删除）'; else note='（源文件删除失败）'; fi
    fi
    SUCCESS=$((SUCCESS + 1))
    printf '[%*d/%d] %3d%%  完成 %s -> %s%s\n' "$WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$out" "$note"
  else
    rm -f "$out"
    if [ "$status" -ne 0 ]; then
      reason=$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-160)
    else
      reason='输出文件为空'
    fi
    if [ -z "$reason" ]; then reason='转换失败'; fi
    FAILED=$((FAILED + 1))
    printf '[%*d/%d] %3d%%  失败 %s（%s）\n' "$WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$reason"
  fi
  CURRENT_OUT=''
done

ELAPSED=$(( $(date +%s) - START_EPOCH ))
printf '\n处理结束: 成功 %d，失败 %d，耗时 %d 秒\n' "$SUCCESS" "$FAILED" "$ELAPSED"
if [ "$SUCCESS" -gt 0 ]; then
  printf '体积统计: 源 %s -> 输出 %s' "$(human_size "$SRC_BYTES")" "$(human_size "$OUT_BYTES")"
  if [ "$SRC_BYTES" -gt 0 ] && [ "$OUT_BYTES" -lt "$SRC_BYTES" ]; then
    printf '（减少 %d%%）' "$(( (SRC_BYTES - OUT_BYTES) * 100 / SRC_BYTES ))"
  elif [ "$SRC_BYTES" -gt 0 ] && [ "$OUT_BYTES" -gt "$SRC_BYTES" ]; then
    printf '（增大 %d%%）' "$(( (OUT_BYTES - SRC_BYTES) * 100 / SRC_BYTES ))"
  fi
  printf '\n'
fi

if [ "$FAILED" -gt 0 ]; then
  printf '有 %d 个文件转换失败，原因见上面的「失败」行。\n' "$FAILED"
  exit 1
fi
printf '全部转换完成。\n'
exit 0
