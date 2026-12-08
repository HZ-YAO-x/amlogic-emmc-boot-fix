#!/bin/sh
# ============================================================
# install-autoscript.sh — 在目标设备上渲染 + 封装 + 安装 autoscript
# ------------------------------------------------------------
# 用法：
#   ./install-autoscript.sh <boot挂载点> <源script> <MMC_DEV> <MAC> <目标名...>
#
# 示例（把通用自启脚本装成三个名字，覆盖各种 u-boot 命名习惯）：
#   mount /dev/mmcblk2p1 /mnt
#   ./install-autoscript.sh /mnt ./autoscript-universal.script 1 fc:7c:02:8c:40:fc \
#       emmc_autoscript s905_autoscript aml_autoscript
#   umount /mnt
# ============================================================
set -e

MNT=${1:?需要 boot 分区挂载点}
SRC=${2:?需要源 script 路径}
DEVV=${3:-1}
MACV=${4:-}
shift 4 2>/dev/null || shift $#

if [ ! -d "$MNT" ]; then echo "挂载点不存在: $MNT"; exit 1; fi
if [ ! -f "$SRC" ]; then echo "源脚本不存在: $SRC"; exit 1; fi
if ! command -v mkimage >/dev/null 2>&1; then
  echo "缺少 mkimage，请安装： apt install u-boot-tools"
  exit 1
fi

TMPD=$(mktemp -d)
sed -e "s|<MMC_DEV>|$DEVV|g" -e "s|<设备MAC>|$MACV|g" "$SRC" > "$TMPD/render.script"

# 单行长度检查（老 u-boot 行缓冲上限约 512，留足余量）
MAXLEN=$(awk '{ if (length($0) > m) m = length($0) } END { print m }' "$TMPD/render.script")
echo "最长行字符数: $MAXLEN"
if [ "$MAXLEN" -gt 300 ]; then
  echo "警告：存在过长行，老 u-boot 可能截断，建议拆成多行嵌套 if"
fi

mkimage -A arm -O linux -T script -C none -n "autoscript" \
        -d "$TMPD/render.script" "$TMPD/render.bin" >/dev/null
MD5=$(md5sum "$TMPD/render.bin" | cut -d' ' -f1)
SIZE=$(wc -c < "$TMPD/render.bin")
echo "封装完成: $SIZE 字节, md5=$MD5"

for n in "$@"; do
  cp -f "$TMPD/render.bin" "$MNT/$n"
  chmod +x "$MNT/$n" 2>/dev/null || true
  echo "  已安装 $MNT/$n"
done

sync
echo "已 sync，可安全卸载。"
rm -rf "$TMPD"
