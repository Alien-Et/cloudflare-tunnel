# Cloudflare Tunnel (KernelSU / Magisk 模块)

中文 | [English](README_EN.md)

把 Cloudflare Tunnel 跑在手机上：开机自启、后台常驻、WebUI 全程管理。

## 特性

- **三种模式**：Token / 账号证书 / 本地配置，WebUI 一键切换
- **协议固定 HTTP/2**：QUIC 在部分网络下会被 NAT 掐断导致 1033；DNS 可选自动 / 阿里 / 腾讯 / Google / Cloudflare / 自定义，带测速和自动回退
- **多隧道**：每个隧道独立 yml + 凭据 + 守护进程，WebUI 增删启停、域名增删，可同时运行
- **浏览器授权**：WebUI 里调起系统浏览器完成 Cloudflare 登录，cert.pem 自动落盘；已授权后再点会提示无需重复登录，换账号用「重新授权」（二次确认后清掉旧证书再走登录）
- **独立 DNS**：二进制内置 resolv.conf 路径 `/data/adb/cloudflared/resolv.conf`，不跟系统 DNS 走，自动探测回退
- **无 bind mount**：Android 交叉编译版直接读系统 CA 证书，不改挂载表，不掉 root
- **防系统冻结**：启动时自动移出应用 cgroup，WebUI 启动后切后台不会被系统冻结（修复 502/1033）
- **自动守护**：进程退出 5 秒后拉起，看门狗只认 metrics `/ready`，空闲不误杀；日志 1MB 轮转
- **凭据外置**：`/data/adb/cloudflared/`，升级模块不丢配置
- **删域名同步删 CF 记录**：WebUI 删除域名时同步调 Cloudflare API 删掉 DNS 记录
- **隧道页 + 云端对账**：独立的「隧道」导航集中管理本地隧道，每张卡片默认只显示名字和域名，点「详情」在原地展开完整 UUID、目标、配置路径、PID 和源站 Host，每一项都能一键复制；可同步 Cloudflare 云端隧道，标出**云端孤儿**（CF 有本地没有，会占用隧道名）和**本地死记录**（本地有 CF 没有），一键清理
- **DNS 记录自动纠正**：重建隧道后域名上还挂着旧 UUID 时，`route dns` 会因记录已存在（1003）失败；模块检测到这种情况会用 API 把记录改指到当前隧道，而不是静默失败留下 1033/1036
- **删除确认层**：点「删除」先弹底部确认层，逐条列出会一起删掉的本地配置、Cloudflare 隧道（不可恢复）和域名 DNS 记录，确认后才执行；删隧道前先 `cleanup` 断掉残留连接再重试（解决 1022），删除成功后同步清掉指向本隧道的 DNS 记录
- **主域名**：概览页直接显示当前账号的根域名（zone），来源是 `zone-info` 查 Cloudflare API 后按 zoneID 缓存，轮询不产生额外请求，换账号自动失效
- **局域网反代**：目标地址支持 `127.0.0.1:端口`、局域网 `IP:端口` 或纯端口；WebUI 可扫本网段在线设备、再扫常用端口并标注服务名，优先用 root 管理器自带的 busybox `nc`（比系统 toybox 快 2~3 倍），扫不到就手填
- **四架构**：arm64 / arm / x86_64 / x86

## 安装

1. 从 [Releases](https://github.com/Alien-Et/cloudflare-tunnel/releases) 下载对应架构的 zip
2. 在 KernelSU / Magisk / APatch 里安装
3. 重启（或手动执行 `sh /data/adb/modules/cloudflare-tunnel/files/ctl.sh start`）
4. 打开模块 WebUI 配置

## 三种模式

### Token（推荐）

Cloudflare Zero Trust → Networks → Tunnels → Create a tunnel → Cloudflared，复制 token 粘贴到 WebUI。

### 账号证书

WebUI 点「浏览器授权」，或电脑上 `cloudflared tunnel login` 后把 cert.pem 粘贴进来。授权后在 WebUI 里新建隧道（填名字、端口，域名可选），自动生成配置并建 CNAME；一个账号可建多个隧道同时运行，每个隧道卡片可单独启停、加/删域名。

### 本地配置

导入 credentials json 和 config.yml，直接运行。

## 网络设置

- **DNS**：默认自动（8 个候选并行测速，挑最快的两个，掉线重启时自动重新探测回退）。国内建议阿里/腾讯；Google/Cloudflare 在国内多数网络不可用，测速会标红。
- **代理 / VPN**：开 Clash 类客户端（fake-ip 网段 `198.18.0.1/16`）时，`argotunnel.com` 会被解析成假地址并接管 TLS，隧道连不上边缘、所有域名 1033。把 `argotunnel.com` 设为直连、并在 `fake-ip-filter` 里加入即可；排查步骤见 `docs/05.故障排查.md`。
- **不做 DoH/DoT 转发**：cloudflared 2026.12 已移除 `proxy-dns`，模块不引入额外转发器；DNS 通过 Go 标准库补丁直接读模块自己的 resolv.conf，不碰系统 `/etc`。

设置保存在 `cloudflared.env`，改完点「重启」生效。

## 局域网反代

隧道目标默认是 `127.0.0.1:5244`，也可以指向局域网里的其他设备：

- 目标地址框直接填 `192.168.1.10:8080`，也可以只填端口（等于 `127.0.0.1:端口`）
- 点「扫描」自动识别当前 WiFi 网段（`192.168.1.x`、`10.0.0.x` 等都行，不会被代理/VPN 网段带偏），列出在线设备；选中一台再扫常用端口（约 60 个，自动标注服务名），点端口即填入
- 没扫到想要的端口就在 `IP:` 后面手写
- **域名可选**：新建时可以先不填域名，此时 ingress 用 catch-all 直接转发到目标，之后随时点「+ 域名」补上。注意没有域名就没有任何外部入口，光建隧道访问不到，卡片上会提示「未绑定域名」
- **源站 Host**：目标设备按域名分流（路由器、NAS 等）时，转发回去可能形成回环并报 1000，这时在「源站 Host」里填设备的 IP（如 `192.168.31.1`），cloudflared 会用这个 Host 访问源站；一般情况留空即可
- 扫描优先调用 KernelSU / Magisk / APatch 自带的 busybox `nc -z`，没有则回落系统 toybox

## 目录

- 模块目录：`/data/adb/modules/cloudflare-tunnel/`
- 数据目录：`/data/adb/cloudflared/`

## 二进制与构建

用打过补丁的 Go 标准库交叉编译 cloudflared：

- `GOOS=android`，`crypto/x509` 自动读 `/system/etc/security/cacerts`（系统根证书）和 `/data/misc/keychain/certs-added`（用户证书）
- `patches/go-resolv-path.patch` 把 `net` 包的三处 `/etc/resolv.conf` 改成 `/data/adb/cloudflared/resolv.conf`
- 不需要 mount namespace / bind mount，不掉 root

本地构建：

```bash
GOROOT=$(go env GOROOT)
patch -p0 -d "$GOROOT/src/net" < patches/go-resolv-path.patch
GOOS=android GOARCH=arm64 CGO_ENABLED=0 go build -trimpath -ldflags '-s -w' -o bin/cloudflared-android ./cmd/cloudflared
```

## CI 与版本

- **打标签触发**：`git push origin v1.0.1` → 构建 1.0.1 并发布 Release
- **定时构建**：每天 4 次检查 cloudflared 官方最新版本；有新版本才构建，版本号取最新标签 patch +1；无新版本则跳过
- **手动触发**：Actions 页面 `workflow_dispatch`，同样 patch +1
- **versionCode**：主版本×10000 + 次版本×100 + 修订号（1.0.1 → 10001）
- cloudflared 已编译版本用 `cf-<版本>` 标签去重（如 `cf-2026.12.0`），不占用 `v*` 序列
- **Go 版本跟随上游**：构建前读 cloudflared 自身 `go.mod` 的 go 版本装 Go（`GOTOOLCHAIN=local` 禁止自动换工具链），并在产物里校验 `resolv.conf` 路径补丁存在，缺了就 fail
- **按架构更新**：Release 里每个架构各有一份 `update-<架构>.json`，包内 `module.prop` 的 `updateJson` 指向自己那份，arm / x86 设备不会下到 arm64 包；另保留一份 `update.json` 指向 arm64，兼容早期已安装的版本

## 许可

- 模块脚本与 WebUI：MIT
- cloudflared 二进制：Apache-2.0（来自 [cloudflare/cloudflared](https://github.com/cloudflare/cloudflared)）
