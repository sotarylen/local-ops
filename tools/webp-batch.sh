#!/usr/bin/env bash
# 批量把图片转换为 WebP：供「总控台」批处理任务（kind=task）使用的非交互脚本。
#
# 脚本不读取标准输入，全部设置通过命令行参数传入；逐文件输出进度行，
# 可直接在总控台「日志中心」查看实时进度与失败原因。
#
# 引擎路由（--engine auto）：
#   - 需要缩放（--max-width > 0）且 vips 可用时：宽度超过上限的图走 vips
#     thumbnail（大倍率缩小时 libjpeg 可直接降采样，速度和内存更优）；宽度本就
#     不超限的图走 cwebp（纯转码更快、输出更小）。
#   - 不需要缩放时：优先 cwebp，没有 cwebp 再用 vips copy。
#   - 主引擎失败时按 cwebp -> vips -> magick 自动回退（例如 cwebp 不支持 CMYK
#     JPEG、vips 不支持 BMP，最终由 ImageMagick 兜底）。
#   - 抽样验证：auto 模式下默认每批抽 3 个 vips 输出，用同参数 cwebp 结果做基准；
#     解码失败或体积超过基准 150%（WEBP_BATCH_VIPS_MAX_RATIO_PCT 可调）时，
#     该文件自动回退为 cwebp 输出。
#
# 退出码：0 全部成功（或没有可处理的图片）、1 存在失败项、2 参数或环境错误、
#         130 用户取消（SIGINT/SIGTERM，与总控台任务取消协议一致）。

set -uo pipefail

DIR=''
OUT_DIR=''
ENGINE='auto'
QUALITY=82
EFFORT=4
MAX_WIDTH=2560
LOSSLESS=0
METADATA='none'
VERIFY=3
VERIFY_MAX_PCT=${WEBP_BATCH_VIPS_MAX_RATIO_PCT:-150}
NICE_LEVEL=19
DELETE_SOURCE=0
DRY_RUN=0
ENGINE_KIND=''
ENGINE_PATH=''
CWEBP_PATH=''
VIPS_PATH=''
VIPSHEADER_PATH=''
DWEBP_PATH=''
MAGICK_PATH=''
CURRENT_TMP=''
CURRENT_BASELINE=''
LAST_DIR=''
START_EPOCH=$(date +%s)
CW_ARGS=()
WIDTHS=()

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
  -e, --engine <引擎>     转换引擎: auto | cwebp | vips | magick（默认 auto）
                          需要缩放时优先 vips，纯转码优先 cwebp；
                          主引擎失败会自动换引擎，只有显式指定引擎时才不换
  -q, --quality <1-100>   转换质量，越大越清晰、文件越大（默认 82）
  -w, --max-width <像素>  最大宽度，超出则等比缩小；0 表示不缩放（默认 2560）
      --effort <0-6>      编码投入程度，越大越慢、压缩越好（默认 4）
      --lossless          使用无损 WebP（文件显著变大，--quality 语义变为压缩强度）
      --metadata <none|all>
                          是否保留 EXIF/ICC/XMP 等元数据（默认 none = 剥离）
      --verify <0-100>    auto 模式下每批抽样多少个 vips 输出与 cwebp 对比，
                          0 表示关闭（默认 3）。抽样只在计划走 vips 的
                          文件里等距选取，避免抽样点全落在 cwebp 文件上
  -D, --delete-source     转换成功后删除源文件（默认保留）
      --keep-source       保留源文件（默认）
      --dry-run           列出将处理的文件、输出位置与计划引擎（会先读图片宽度），
                          不执行转换，也不创建输出目录
      --nice <0-20>       以指定 nice 值运行（默认 19 = 最低优先级，给其他应用让道；
                          0 表示不调整）。通过 exec 重新拉起，PID 与进程组不变
  -h, --help              显示本帮助

引擎: cwebp 由 brew install webp 提供；vips 由 brew install vips 提供；
      magick 由 brew install imagemagick 提供。macOS 自带的 sips 不能写 WebP。
      回退阈值可用环境变量 WEBP_BATCH_VIPS_MAX_RATIO_PCT 调整（默认 150，即 1.5 倍）。

示例:
  bash tools/webp-batch.sh --dir ~/Pictures/Processing --quality 80 --delete-source
  bash tools/webp-batch.sh -d ./assets -e vips -w 1600 --verify 5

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

engine_path() {
  case "$1" in
    cwebp) printf '%s' "$CWEBP_PATH" ;;
    vips) printf '%s' "$VIPS_PATH" ;;
    magick) printf '%s' "$MAGICK_PATH" ;;
    *) printf '' ;;
  esac
}

# 生成本次转换的 cwebp 参数（不含输入/输出文件名）。
build_cwebp_args() {
  CW_ARGS=(-quiet -q "$QUALITY" -m "$EFFORT" -metadata "$METADATA" -mt)
  if [ "$LOSSLESS" -eq 1 ]; then
    CW_ARGS+=(-lossless)
  fi
  if [ "$MAX_WIDTH" -gt 0 ]; then
    CW_ARGS+=(-resize "$MAX_WIDTH" 0 -resize_mode down_only)
  fi
}

# $1 引擎 $2 源文件 $3 输出文件；失败原因走 stderr，由调用方统一展示。
convert_with() {
  local kind="$1" src="$2" dst="$3" path='' suffix=''
  path=$(engine_path "$kind")
  if [ -z "$path" ]; then
    printf '未找到引擎 %s\n' "$kind" >&2
    return 127
  fi
  case "$kind" in
    cwebp)
      build_cwebp_args
      "$path" "${CW_ARGS[@]}" "$src" -o "$dst"
      ;;
    vips)
      suffix="Q=$QUALITY,effort=$EFFORT,keep=$METADATA"
      if [ "$LOSSLESS" -eq 1 ]; then
        suffix="$suffix,lossless"
      fi
      if [ "$MAX_WIDTH" -gt 0 ]; then
        "$path" thumbnail "$src" "$dst[$suffix]" "$MAX_WIDTH" \
          --height 1000000 --size down --no-rotate
      else
        "$path" copy "$src" "$dst[$suffix]"
      fi
      ;;
    magick)
      local margs=("$src")
      if [ "$MAX_WIDTH" -gt 0 ]; then
        margs+=(-resize "${MAX_WIDTH}x>")
      fi
      margs+=(-quality "$QUALITY" -define "webp:method=$EFFORT")
      if [ "$LOSSLESS" -eq 1 ]; then
        margs+=(-define webp:lossless=true)
      fi
      if [ "$METADATA" = 'none' ]; then
        margs+=(-strip)
      fi
      "$path" "${margs[@]}" "$dst"
      ;;
  esac
}

# 与 convert_with 的 cwebp 分支完全同参，用于抽样基准与回退输出。
cwebp_baseline() {
  build_cwebp_args
  "$CWEBP_PATH" "${CW_ARGS[@]}" "$1" -o "$2"
}

# 总控台中止任务时按进程组发信号：收尾并按 130 退出。
# 注意 bash 会等当前前台子进程结束后才执行 trap；若调用方只对脚本单个
# PID 发 TERM（而不是对进程组），取消会延迟到当前图片转换完成。
on_signal() {
  if [ -n "$CURRENT_TMP" ]; then
    rm -f "$CURRENT_TMP"
  fi
  if [ -n "$CURRENT_BASELINE" ]; then
    rm -f "$CURRENT_BASELINE"
  fi
  printf '\n已取消: 收到中断信号，停止处理剩余文件。\n' >&2
  exit 130
}

collect_images() {
  find "$DIR" -type f \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \
    -o -iname '*.bmp' -o -iname '*.tif' -o -iname '*.tiff' \) -print0
}

# 分块调用 vipsheader 读取宽度：一次读全部可能撞上 ARG_MAX；任何一块里
# 有文件读不了（例如本机 vips 没有 BMP 加载器）时，只对该块逐个补齐，
# 不把整批结果丢掉。宽度未知的文件按「需要缩放」处理（vips 优先，
# 失败后仍会回退到 cwebp / magick）。
probe_widths() {
  WIDTHS=()
  if [ -z "${VIPSHEADER_PATH}" ] || [ "${#files[@]}" -eq 0 ]; then
    return 1
  fi
  local total=${#files[@]} chunk=128 start=0 end=0 i=0
  local line='' n=0 w=''
  local batch=()
  while [ "$start" -lt "$total" ]; do
    end=$((start + chunk))
    if [ "$end" -gt "$total" ]; then
      end=$total
    fi
    batch=()
    n=0
    while IFS= read -r line; do
      case "$line" in
        ''|*[!0-9]*) batch=(); n=0; break ;;
      esac
      batch+=("$line")
      n=$((n + 1))
    done < <("${VIPSHEADER_PATH}" -f width "${files[@]:start:end-start}" 2>/dev/null)
    if [ "$n" -eq $((end - start)) ]; then
      WIDTHS+=("${batch[@]}")
    else
      i=$start
      while [ "$i" -lt "$end" ]; do
        w=$("${VIPSHEADER_PATH}" -f width "${files[$i]}" 2>/dev/null | head -n 1)
        case "$w" in
          ''|*[!0-9]*) w='' ;;
        esac
        WIDTHS+=("$w")
        i=$((i + 1))
      done
    fi
    start=$end
  done
  return 0
}


width_for() {
  if [ "${#WIDTHS[@]}" -gt "$1" ]; then
    printf '%s' "${WIDTHS[$1]}"
  fi
}

# auto 模式的主引擎：需要缩放且 vips 可用时优先 vips；本来就不超限的图
# 走 cwebp（纯转码更快、输出更小）。
choose_primary() {
  if [ "$MAX_WIDTH" -gt 0 ] && [ -n "$VIPS_PATH" ]; then
    if [ -n "$1" ] && [ "$1" -le "$MAX_WIDTH" ] && [ -n "$CWEBP_PATH" ]; then
      printf 'cwebp'
    else
      printf 'vips'
    fi
  elif [ -n "$CWEBP_PATH" ]; then
    printf 'cwebp'
  elif [ -n "$VIPS_PATH" ]; then
    printf 'vips'
  else
    printf 'magick'
  fi
}

build_chain() {
  case "$1" in
    cwebp) CHAIN='cwebp vips magick' ;;
    vips) CHAIN='vips cwebp magick' ;;
    *) CHAIN='magick' ;;
  esac
}

# 抽样位置均匀分布；字符串形式便于 bash 3.2 下做包含判断。
is_sample() {
  case "$SAMPLE_LIST" in
    *" $1 "*) return 0 ;;
  esac
  return 1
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
    --effort) [ $# -ge 2 ] || die "选项 $1 缺少参数"; EFFORT="$2"; shift 2 ;;
    --lossless) LOSSLESS=1; shift ;;
    --metadata) [ $# -ge 2 ] || die "选项 $1 缺少参数"; METADATA="$2"; shift 2 ;;
    --verify) [ $# -ge 2 ] || die "选项 $1 缺少参数"; VERIFY="$2"; shift 2 ;;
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
# 探测失败通常是权限问题（继承的 nice 已经高于请求值，只有 root 能提回）。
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
    printf '警告: 无法设置调度优先级（nice 不可用或权限不足），保持当前优先级运行。\n' >&2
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

require_int "$QUALITY" 1 100 '--quality'
require_int "$MAX_WIDTH" 0 100000 '--max-width'
require_int "$EFFORT" 0 6 '--effort'
require_int "$VERIFY" 0 100 '--verify'
require_int "$VERIFY_MAX_PCT" 10 10000 'WEBP_BATCH_VIPS_MAX_RATIO_PCT'
case "$METADATA" in
  none|all) ;;
  *) die "--metadata 只能是 none / all，当前值: $METADATA" ;;
esac

if [ "$DELETE_SOURCE" -eq 1 ] && [ "$DIR" = '/' ]; then
  die '拒绝在根目录上执行删除源文件操作，请改用具体的图片目录'
fi

# dry-run 不落盘：只把相对路径拼成绝对路径用于预览，不创建目录。
# 参数校验放在 mkdir 之前，非法参数不会留下空输出目录。
if [ -n "$OUT_DIR" ]; then
  OUT_DIR=$(expand_tilde "$OUT_DIR")
  if [ "$DRY_RUN" -eq 0 ]; then
    mkdir -p "$OUT_DIR" || die "无法创建输出目录: $OUT_DIR"
  fi
  if [ -d "$OUT_DIR" ]; then
    OUT_DIR=$(cd "$OUT_DIR" && pwd -P) || die "无法进入输出目录: $OUT_DIR"
  else
    case "$OUT_DIR" in
      /*) ;;
      *) OUT_DIR="$PWD/$OUT_DIR" ;;
    esac
  fi
fi

# 引擎发现：auto 需要知道谁可用；显式引擎则必须在场。
CWEBP_PATH=$(find_bin cwebp) || CWEBP_PATH=''
VIPS_PATH=$(find_bin vips) || VIPS_PATH=''
VIPSHEADER_PATH=$(find_bin vipsheader) || VIPSHEADER_PATH=''
DWEBP_PATH=$(find_bin dwebp) || DWEBP_PATH=''
MAGICK_PATH=$(find_bin magick) || MAGICK_PATH=''
if [ -z "$MAGICK_PATH" ]; then
  MAGICK_PATH=$(find_bin convert) || MAGICK_PATH=''
fi

case "$ENGINE" in
  auto)
    if [ -z "$CWEBP_PATH" ] && [ -z "$VIPS_PATH" ] && [ -z "$MAGICK_PATH" ]; then
      die '未找到可用的转换引擎，请先安装: brew install webp / brew install vips / brew install imagemagick'
    fi
    ;;
  cwebp)
    if [ -z "$CWEBP_PATH" ]; then
      die '未找到 cwebp，请先安装: brew install webp'
    fi
    ENGINE_KIND='cwebp'
    ENGINE_PATH=$CWEBP_PATH
    ;;
  vips)
    if [ -z "$VIPS_PATH" ]; then
      die '未找到 vips，请先安装: brew install vips'
    fi
    ENGINE_KIND='vips'
    ENGINE_PATH=$VIPS_PATH
    ;;
  magick)
    if [ -z "$MAGICK_PATH" ]; then
      die '未找到 ImageMagick（magick/convert），请先安装: brew install imagemagick'
    fi
    ENGINE_KIND='magick'
    ENGINE_PATH=$MAGICK_PATH
    ;;
  *) die "--engine 只能是 auto / cwebp / vips / magick，当前值: $ENGINE" ;;
esac

# 目录遍历错误不能静默吞掉：总控台以退出码判定任务成败，部分文件被跳过
# 却报成功属于假成功，因此 stderr 单独收集，结束前报告并置退出码 1。
FIND_ERRORS=0
FIND_ERROR_SAMPLE=''
FIND_ERR=$(mktemp "${TMPDIR:-/tmp}/webp-batch.finderr.XXXXXX") || die '无法创建临时文件'
files=()
while IFS= read -r -d '' img; do files+=("$img"); done < <(collect_images 2>"$FIND_ERR")
if [ -s "$FIND_ERR" ]; then
  FIND_ERRORS=$(wc -l < "$FIND_ERR" | tr -d ' ')
  FIND_ERROR_SAMPLE=$(head -n 3 "$FIND_ERR")
fi
rm -f "$FIND_ERR"
TOTAL=${#files[@]}

# a.jpg 与 a.png 会映射到同一个 a.webp：后者静默覆盖前者，配合
# --delete-source 还会删掉两份源图。发现重复目标直接拒绝。
if [ "$TOTAL" -gt 1 ]; then
  dup=$(for img in "${files[@]}"; do target_for "$img"; printf '\n'; done | sort | uniq -d | head -n 1)
  if [ -n "$dup" ]; then
    die "多个源文件会写到同一个输出: ${dup}（请先改名，或用 --out 分开处理）"
  fi
fi

printf '待处理目录: %s\n' "$DIR"
if [ -n "$OUT_DIR" ]; then
  printf '输出目录:   %s（按源文件相对路径镜像）\n' "$OUT_DIR"
else
  printf '输出方式:   与源图同级的 webp/ 子目录\n'
fi
if [ "$ENGINE" = 'auto' ]; then
  printf '转换引擎:   auto'
  if [ -n "$VIPS_PATH" ] && [ "$MAX_WIDTH" -gt 0 ]; then
    printf '（需要缩放时优先 vips，纯转码优先 cwebp）'
  fi
  printf '\n'
else
  printf '转换引擎:   %s（%s）\n' "$ENGINE_KIND" "$ENGINE_PATH"
fi
printf '质量:       %s（effort %s，%s）\n' "$QUALITY" "$EFFORT" \
  "$([ "$LOSSLESS" -eq 1 ] && printf '无损' || printf '有损')"
printf '元数据:     %s\n' "$([ "$METADATA" = 'all' ] && printf '保留' || printf '剥离')"
if [ "$ENGINE" = 'auto' ] && [ -n "$VIPS_PATH" ] && [ "$VERIFY" -gt 0 ] && [ -n "$CWEBP_PATH" ]; then
  printf '抽样验证:   vips 输出每批 %s 个对比 cwebp（抽样数 0 = 关闭，体积阈值 %s%%）\n' \
    "$VERIFY" "$VERIFY_MAX_PCT"
fi
if [ "$NICE_APPLIED" -eq 1 ] && [ "$NICE_LEVEL" -ge 19 ]; then
  printf '调度优先级: nice %s（最低，给其他应用让道）\n' "$NICE_LEVEL"
elif [ "$NICE_APPLIED" -eq 1 ]; then
  printf '调度优先级: nice %s（数值越大优先级越低）\n' "$NICE_LEVEL"
elif [ "$NICE_LEVEL" -eq 0 ]; then
  printf '调度优先级: 未调整（--nice 0）\n'
else
  printf '调度优先级: 未调整（无法应用 nice）\n'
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
  if [ "$DRY_RUN" -eq 1 ]; then
    printf '（--dry-run: 未执行转换）\n'
  fi
  exit 0
fi
printf '图片数量:   %s\n\n' "$TOTAL"

# 只有 auto 才需要预读宽度做分流；显式引擎不做额外探测。dry-run 也先探测，
# 让计划里直接标出每个文件将由哪个引擎处理。
if [ "$ENGINE" = 'auto' ] && [ "$MAX_WIDTH" -gt 0 ] && [ -n "$VIPS_PATH" ]; then
  probe_widths || WIDTHS=()
fi

if [ "$DRY_RUN" -eq 1 ]; then
  index=0
  for img in "${files[@]}"; do
    index=$((index + 1))
    if [ "$ENGINE" = 'auto' ]; then
      planned=$(choose_primary "$(width_for $((index - 1)))")
    else
      planned=$ENGINE
    fi
    printf '[%d/%d] %s -> %s（%s）\n' "$index" "$TOTAL" "$img" "$(target_for "$img")" "$planned"
  done
  printf '（--dry-run: 未执行转换）\n'
  exit 0
fi

VERIFIED_TOTAL=0
SAMPLE_LIST=' '
if [ "$ENGINE" = 'auto' ] && [ "$VERIFY" -gt 0 ] && [ "$TOTAL" -gt 0 ] && [ -n "$CWEBP_PATH" ]; then
  # 抽样只在「计划走 vips」的文件里等距选取：若按全部文件均分，混合批次里
  # 抽样点可能全部落在 cwebp 文件上，vips 输出就完全没被验证。
  vips_candidates=()
  i=0
  for img in "${files[@]}"; do
    if [ "$(choose_primary "$(width_for "$i")")" = 'vips' ]; then
      vips_candidates+=("$i")
    fi
    i=$((i + 1))
  done
  nv=${#vips_candidates[@]}
  VERIFIED_TOTAL=$VERIFY
  if [ "$VERIFIED_TOTAL" -gt "$nv" ]; then
    VERIFIED_TOTAL=$nv
  fi
  k=1
  while [ "$k" -le "$VERIFIED_TOTAL" ]; do
    pos=$(( (k * nv - 1) / VERIFIED_TOTAL ))
    SAMPLE_LIST="$SAMPLE_LIST${vips_candidates[$pos]} "
    k=$((k + 1))
  done
fi

SUCCESS=0
FAILED=0
SRC_BYTES=0
OUT_BYTES=0
INDEX=0
FIELD_WIDTH=${#TOTAL}
CWEBP_USED=0
VIPS_USED=0
MAGICK_USED=0
FALLBACKS=0
VIPS_VERIFIED=0
VIPS_FALLBACK=0
VIPS_SKIPPED=0
VERIFY_RATIO_SUM=0
VERIFY_RATIO_N=0

for img in "${files[@]}"; do
  INDEX=$((INDEX + 1))
  INDEX0=$((INDEX - 1))
  percent=$((INDEX * 100 / TOTAL))
  out=$(target_for "$img")
  out_parent=${out%/*}
  if [ "$out_parent" != "$LAST_DIR" ]; then
    if ! mkdir -p "$out_parent"; then
      FAILED=$((FAILED + 1))
      printf '[%*d/%d] %3d%%  失败 %s（无法创建输出目录: %s）\n' "$FIELD_WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$out_parent"
      continue
    fi
    LAST_DIR=$out_parent
  fi

  width=$(width_for "$INDEX0")
  if [ "$ENGINE" = 'auto' ]; then
    primary=$(choose_primary "$width")
    build_chain "$primary"
  else
    primary=$ENGINE
    CHAIN=$ENGINE
  fi

  # 临时文件必须保留 .webp 后缀：vips 依据扩展名决定输出格式。
  tmp="$out.part.$$.webp"
  CURRENT_TMP=$tmp
  used=''
  err=''
  for kind in $CHAIN; do
    if [ -z "$(engine_path "$kind")" ]; then
      continue
    fi
    err=$(convert_with "$kind" "$img" "$tmp" 2>&1)
    if [ $? -eq 0 ] && [ -s "$tmp" ]; then
      used=$kind
      break
    fi
    rm -f "$tmp"
  done

  if [ -z "$used" ]; then
    rm -f "$tmp"
    CURRENT_TMP=''
    reason=$(printf '%s' "$err" | tr '\n' ' ' | cut -c1-160)
    if [ -z "$reason" ]; then reason='转换失败'; fi
    FAILED=$((FAILED + 1))
    printf '[%*d/%d] %3d%%  失败 %s（%s）\n' "$FIELD_WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$reason"
    continue
  fi

  if ! mv -f "$tmp" "$out"; then
    rm -f "$tmp"
    CURRENT_TMP=''
    FAILED=$((FAILED + 1))
    printf '[%*d/%d] %3d%%  失败 %s（无法写入输出: %s）\n' "$FIELD_WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$out"
    continue
  fi
  CURRENT_TMP=''

  note=''
  if [ "$used" != "$primary" ]; then
    FALLBACKS=$((FALLBACKS + 1))
    note="（主引擎 $primary 失败，已回退 ${used}）"
  fi

  # 抽样验证只针对 auto 选出的 vips 输出：vips 在个别图片/版本上可能输出异常，
  # 用同参数 cwebp 做基准，解码失败或体积明显偏大时直接换用基准文件。
  if [ "$ENGINE" = 'auto' ] && is_sample "$INDEX0"; then
    if [ "$used" != 'vips' ]; then
      # 计划走 vips 的抽样点最终由别的引擎产出，没有可比对象。
      VIPS_SKIPPED=$((VIPS_SKIPPED + 1))
    elif [ -n "$CWEBP_PATH" ]; then
      baseline="$out.baseline.$$"
      CURRENT_BASELINE=$baseline
      if cwebp_baseline "$img" "$baseline" >/dev/null 2>&1; then
        base_size=$(file_size "$baseline")
        out_size=$(file_size "$out")
        anomalous=0
        if [ "$base_size" -gt 0 ] && [ -n "$DWEBP_PATH" ]; then
          if ! "$DWEBP_PATH" -quiet "$out" -o /dev/null >/dev/null 2>&1; then
            anomalous=1
          fi
        fi
        ratio=0
        if [ "$base_size" -gt 0 ]; then
          ratio=$(( out_size * 100 / base_size ))
          if [ "$anomalous" -eq 0 ] && [ "$ratio" -gt "$VERIFY_MAX_PCT" ]; then
            anomalous=1
          fi
        fi
        if [ "$anomalous" -eq 1 ] && [ "$base_size" -gt 0 ]; then
          if mv -f "$baseline" "$out"; then
            # 产物已经是 cwebp 的，统计里按 cwebp 计。
            used='cwebp'
            VIPS_FALLBACK=$((VIPS_FALLBACK + 1))
            note="${note}（vips 抽样异常，已回退 cwebp）"
          else
            rm -f "$baseline"
          fi
        else
          rm -f "$baseline"
          VIPS_VERIFIED=$((VIPS_VERIFIED + 1))
          if [ "$ratio" -gt 0 ]; then
            VERIFY_RATIO_SUM=$((VERIFY_RATIO_SUM + ratio))
            VERIFY_RATIO_N=$((VERIFY_RATIO_N + 1))
          fi
        fi
      else
        rm -f "$baseline"
        VIPS_SKIPPED=$((VIPS_SKIPPED + 1))
      fi
      CURRENT_BASELINE=''
    fi
  fi

  case "$used" in
    cwebp) CWEBP_USED=$((CWEBP_USED + 1)) ;;
    vips) VIPS_USED=$((VIPS_USED + 1)) ;;
    magick) MAGICK_USED=$((MAGICK_USED + 1)) ;;
  esac

  src_bytes=$(file_size "$img")
  out_bytes=$(file_size "$out")
  SRC_BYTES=$((SRC_BYTES + src_bytes))
  OUT_BYTES=$((OUT_BYTES + out_bytes))


  if [ "$DELETE_SOURCE" -eq 1 ]; then
    if rm -f "$img"; then
      note="${note}（源文件已删除）"
    else
      note="${note}（源文件删除失败）"
    fi
  fi
  SUCCESS=$((SUCCESS + 1))
  printf '[%*d/%d] %3d%%  完成 %s -> %s%s\n' "$FIELD_WIDTH" "$INDEX" "$TOTAL" "$percent" "$img" "$out" "$note"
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
  printf '引擎使用: cwebp %d，vips %d，magick %d\n' "$CWEBP_USED" "$VIPS_USED" "$MAGICK_USED"
  if [ "$FALLBACKS" -gt 0 ]; then
    printf '引擎回退: %d 个文件在主引擎失败后自动换引擎\n' "$FALLBACKS"
  fi
  if [ "$VIPS_VERIFIED" -gt 0 ] || [ "$VIPS_FALLBACK" -gt 0 ] || [ "$VIPS_SKIPPED" -gt 0 ]; then
    printf 'vips 抽样: 通过 %d，异常回退 %d' "$VIPS_VERIFIED" "$VIPS_FALLBACK"
    if [ "$VIPS_SKIPPED" -gt 0 ]; then
      printf '，跳过 %d（计划 vips 但最终走了回退引擎）' "$VIPS_SKIPPED"
    fi
    if [ "$VERIFY_RATIO_N" -gt 0 ]; then
      printf '（通过项平均体积为 cwebp 基准的 %d%%）' "$((VERIFY_RATIO_SUM / VERIFY_RATIO_N))"
    fi
    printf '\n'
  fi
fi

if [ "$FAILED" -gt 0 ]; then
  printf '有 %d 个文件转换失败，原因见上面的「失败」行。\n' "$FAILED"
  exit 1
fi
if [ "$FIND_ERRORS" -gt 0 ]; then
  printf '警告: 遍历 %s 时有 %d 条错误，部分文件可能被跳过（视为失败，避免静默漏处理）：\n' \
    "$DIR" "$FIND_ERRORS" >&2
  printf '%s\n' "$FIND_ERROR_SAMPLE" >&2
  exit 1
fi
printf '全部转换完成。\n'
exit 0
