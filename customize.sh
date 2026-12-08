#!/system/bin/sh

ui_print "*******************************"
ui_print "   Cloudflare Tunnel"
ui_print "*******************************"

BIN="$MODPATH/bin/cloudflared-android"
A="${ARCH:-$(getprop ro.product.cpu.abi)}"
BUILTIN=$(cat "$MODPATH/bin/.arch" 2>/dev/null)
case "$A" in
  arm64|arm64-v8a) A=arm64 ;;
  arm|armeabi-v7a|armeabi) A=arm ;;
  x86_64) A=x86_64 ;;
  x86|i386|i686) A=x86 ;;
  *) A=unknown ;;
esac

if [ ! -f "$BIN" ]; then
  ui_print "! 缺少内置二进制 cloudflared-android"
fi
if [ "$BUILTIN" != "$A" ] && [ "$A" != "unknown" ]; then
  ui_print "! 架构提示：包内为 [$BUILTIN]，设备为 [$A]"
fi
ui_print "- 使用内置 $A 二进制（Android 交叉编译版）"
ui_print "- DNS 走 /data/adb/cloudflared/resolv.conf，CA 走系统证书"

set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$BIN" 0 0 0755
set_perm "$MODPATH/files/ctl.sh" 0 0 0755
set_perm "$MODPATH/service.sh" 0 0 0755
set_perm "$MODPATH/uninstall.sh" 0 0 0755

mkdir -p /data/adb/cloudflared/tunnels
chmod 700 /data/adb/cloudflared
if [ ! -f /data/adb/cloudflared/cloudflared.env ]; then
  printf 'MODE=token\nCURRENT=\nPROTOCOL=http2\nDNS_MODE=auto\nDNS1=\nDNS2=\n' > /data/adb/cloudflared/cloudflared.env
fi
# 迁移旧版：补上新字段
for k in PROTOCOL DNS_MODE DNS1 DNS2; do
  grep -q "^${k}=" /data/adb/cloudflared/cloudflared.env || printf '%s=\n' "$k" >> /data/adb/cloudflared/cloudflared.env
done
grep -q '^PROTOCOL=$' /data/adb/cloudflared/cloudflared.env && sed -i 's/^PROTOCOL=$/PROTOCOL=http2/' /data/adb/cloudflared/cloudflared.env
grep -q '^DNS_MODE=$' /data/adb/cloudflared/cloudflared.env && sed -i 's/^DNS_MODE=$/DNS_MODE=auto/' /data/adb/cloudflared/cloudflared.env

ui_print "- 安装完成，打开 WebUI 配置模式与凭据"
