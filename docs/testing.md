# 本地构建与隔离验证

本轮在 Linux x86_64 上使用 OpenWrt 25.12.7 x86/64、独立 SDK 和两台 QEMU 虚拟机。所有地址均为实验数据。没有连接现网设备、PVE 网桥或正式软件源执行测试。安装和卸载仅在虚拟机副本内进行。

## 1. 构建

准备官方 25.12.7 x86/64 SDK 的独立可写副本，另备 LuCI 同分支的 `po2lmo` 主机工具。可以在 LuCI 源码的 `modules/luci-base/src` 下运行 `make po2lmo`，把产物目录加入 PATH。使用已初始化的 SDK 时需选中两个包并关闭 `CONFIG_SIGNED_PACKAGES`。

```sh
tools/build.sh build/sdk
(cd dist && sha256sum -c SHA256SUMS)
```

脚本在 SDK 的 `package/routerha-suite` 临时放入两个包，运行 `make defconfig` 和各自的编译目标，结束时移除临时源码。已有同名目录时拒绝覆盖。使用 `NO_DEPS=1` 跳过依赖编译，保留包元数据中的安装依赖。精简 SDK 可能会报告缺少其他 feed 的定义，实际安装时必须具备相应依赖。两个本地 APK 均未签名。不要在生产设备上放宽签名验证。

## 2. 测试环境

主机需要 Bash、Node.js、Python 3、ucode、util-linux、iproute2、GNU coreutils、e2fsprogs、QEMU x86 系统模拟器和可用的非特权用户、挂载、PID 与网络命名空间。宿主内核要支持 veth、bridge、VLAN、MACVLAN 和策略路由。缺少隔离能力应停止测试。

准备临时目录 `ROUTERHA_LAB`，默认 `/tmp/routerha-lab`。实验依赖提前备齐，测试期间不下载软件。

- 放入 `openwrt-25.12.7-x86-64-generic-kernel.bin` 和同一版本的根文件系统目录 `root/`。保留默认串口 shell，确保内核与 kmod ABI 匹配。使用无真实凭据的干净模板。
- 模板中包含 procd、netifd、ubus、fw4、nft、dnsmasq、odhcpd、LuCI、rpcd 和两个包声明的运行依赖，不预装 RouterHA。使用对应版本的官方 APK 离线补齐 `kmod-macvlan`、`ip-full`、`ip-bridge`、`iputils-arping`、`coreutils-timeout`、`ucode-mod-socket` 等包及其依赖。确认 `ip` 支持 JSON 输出，存在 `/usr/libexec/timeout-coreutils`。
- 主机端的 ucode 需要 fs、uci、uloop、socket 等模块。也可以设置 `UCODE` 指向一个可执行脚本，用模板中的 musl 加载器、库和模块运行同版本解释器。

```sh
export ROUTERHA_LAB=/tmp/routerha-lab
# 仅当本机没有所需 ucode 模块时创建该包装脚本
cat >"$ROUTERHA_LAB/ucode" <<'SH'
#!/bin/sh
r="$ROUTERHA_LAB/root"
exec "$r/lib/ld-musl-x86_64.so.1" --library-path "$r/lib:$r/usr/lib" \
    "$r/usr/bin/ucode" -L "$r/usr/lib/ucode/*.so" "$@"
SH
chmod +x "$ROUTERHA_LAB/ucode"
export UCODE="$ROUTERHA_LAB/ucode"
```

## 3. 复现

在仓库根目录执行。每个 APK 目录只放同一版本的一对软件包。

```sh
tests/run.sh "$ROUTERHA_LAB/root"
python3 -u tests/election_only.py dist
python3 -u tests/integration.py dist
python3 -u tests/failures.py dist
# 可选，另备一对较低版本的本地测试包
python3 -u tests/failures.py dist --from-directory build/0.1.0-r1
```

- `tests/run.sh` 运行前端与 ucode 用例，在新网络命名空间内用 veth 验证心跳。传入模板目录后还会复制模板，用隔离的 chroot 运行进程超时和 netifd 测试。超时用例故意杀死挂起的子进程，日志中可能出现 `Killed`，应核对最终退出码和对应断言。
- `tests/qemu.py` 为每台机器创建独立的临时 ext4 磁盘和网络命名空间。两张虚拟网卡只连接一对 Unix 套接字，控制走串口。无 TAP、宿主网桥、NAT、端口转发及共享目录。本地测试包仅由来宾离线安装。退出时销毁虚拟机和临时磁盘。
- `tests/election_only.py` 只启用仅选举模式，使用现有管理口，保留基础 LAN 的 DHCP 配置，省略共享网关，预设受控接口、服务和脚本探针。对比配置文件校验和、内核接口、地址、IPv4/IPv6 路由及规则，检查探针与网络归属记录均未生成。`tests/integration.py` 另外覆盖正常模式及两个模式间的往返切换。
- 升级用例从本地 0.1.0-r1 升至 0.2.0-r1，验证无 `mode` 的旧配置继续运行在正常模式，保留资源归属和脚本。没有模拟正式固件 sysupgrade。

## 4. 本轮通过范围

| 层次 | 验证内容 |
|---|---|
| LuCI | 15 项 Node.js 用例覆盖多节点展示、5 秒轮询、折叠与恢复、详情、模式切换与标识、轮询故障、权限、配置、脚本和 DHCP 编辑。使用模拟 RPC 与表单 |
| 决策与执行 | 四节点模拟、启动与过期边界、排名、阻止升主、可选及延迟抢占、双主收敛、候选覆盖与取消、3 秒保护、超时脚本及其子进程退出、服务失败与 STOP |
| 网络命名空间 | 双地址心跳源选择、桥及 VLAN 的 FDB、策略路由冲突避让、受控接口权限、未提交 UCI 保护、配置漂移和设备丢失修复、netifd 异常重启、重复清理 |
| 两台 OpenWrt 虚拟机 | 离线安装、默认关闭、启动检查、主备切换、管理回程、备机默认路由、实际 DHCPv4 租约、静态 ULA 连通、切换前后收到同一链路本地地址发出的 RA、配置自愈且不重放脚本、延迟抢占、升级和独立卸载 |
| 仅选举及模式切换 | 启动、接管、不抢占重入、延迟抢占、检查、保护期、STOP 均未改动业务状态。使用同一集群标识时两种模式互相忽略。正常主机切入仅选举时实际退备，切回时缺少共享 MAC 会阻止启动 |
| 故障注入 | 基础 LAN 的 DHCP 冲突阻止启动，运行中相同冲突仅告警。双向阻断 UDP 29025 后形成双主，恢复后按排名收敛。强制关闭主虚拟机后备机接管 |

在 0.2.0-r1 的一次正常模式测试中，从主虚拟机进程退出到备机报告 MASTER、执行成功且共享接口已上线约 3.7 秒。心跳失效从最后一包开始计时，观测还受 0.5 秒轮询和虚拟机调度影响。这个数值不代表业务恢复上限。仅选举模式只计角色变化，不验证业务就绪时间。

IPv6 测试把 RA 通告间隔缩短到 3～5 秒，分别在对端用 nftables 计数器确认收到共享设备链路本地地址发出的 RA。没有验证默认路由有效期、终端选路或 NAT66。

## 5. 留给共同实战验证

- 真实 LuCI 页面、桌面与手机布局、rpcd 授权、保存与应用，以及真实设备断电后的启动顺序。
- 目标 x86 与 ARM 硬件，PVE 多 MAC、DSA、交换机学习、VLAN 和实际客户端的 ARP / IPv6 邻居缓存行为。
- PPPoE、DHCPPlus、运营商 IPv6、NAT66、IPTV、第三方服务脚本及终端真实断流时长。动态租约和连接状态仍不在同步范围内。
- 实战前另行确认恢复入口、配置备份、既有主备机制退出顺序、回退方案与维护时间。
