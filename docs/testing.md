# 本地构建与隔离验证

隔离测试使用 Linux x86_64、OpenWrt 25.12.7 x86/64、独立 SDK 和两台 QEMU 虚拟机。所有地址均为实验数据。下述隔离测试不连接现网设备、PVE 网桥或正式软件源，安装和卸载在虚拟机副本内进行。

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
python3 -u tests/modules.py dist
python3 -u tests/integration.py dist
python3 -u tests/failures.py dist
```

- `tests/run.sh` 运行前端与 ucode 用例，在新网络命名空间内用 veth 验证心跳。传入模板目录后还会复制模板，用隔离的 chroot 运行进程超时和 netifd 测试。超时用例故意杀死挂起的子进程，日志中可能出现 `Killed`，应核对最终退出码和对应断言。
- `tests/qemu.py` 为每台机器创建独立的临时 ext4 磁盘和网络命名空间。两张虚拟网卡只连接一对 Unix 套接字，控制走串口。无 TAP、宿主网桥、NAT、端口转发及共享目录。本地测试包仅由来宾离线安装。退出时销毁虚拟机和临时磁盘。
- `tests/modules.py` 先只启用集群，保留管理 LAN 的 DHCP 配置，预设受控接口、服务和脚本探针。对比配置文件校验和、内核接口、地址、IPv4/IPv6 路由与规则。随后单独打开脚本、服务、接口控制，检查启动退备、升主、停止时的实际动作。
- `tests/integration.py` 验证共享网关、角色脚本和业务开关切换。在同一集群中让一台关闭所有业务的节点抢占主机，确认另一台真实退备。测试前后均检查网关资源及路由。验证新装时的协议提示后，仅在来宾内重启网络。检查备机动态接口、默认路由和 DNS，使用实际 dnsmasq 查询验证转发，角色互换后检查撤销和重建。没有模拟正式固件 sysupgrade。

## 4. 验证记录

2026-12-29 在 `958df34` 基础上验证角色切换精简。执行 `tests/run.sh`（含隔离 OpenWrt 根文件系统）及原生 LuCI 表单测试。新用例覆盖入选后服务消失、网络快照失败、UCI 待提交、区域迁移、归属记录读写异常、备机动态接口冲突以及缺少 ULA 时的 IPv4 连通和 DHCP 重载请求。重载请求用替身记录，本轮未重测实际租约、双机虚拟机和物理路由器。

### 既有版本验证范围

| 层次 | 验证内容 |
|---|---|
| LuCI | 28 项 Node.js 用例覆盖多节点展示、5 秒轮询、折叠与恢复、详情、页面开关与子选项联动、未启用时预填、网关分组与 UCI 绑定、ULA 校验、保护接口只能取消勾选、轮询故障、脚本权限和 DHCP 编辑。使用模拟 RPC 与表单 |
| 决策与执行 | 四个业务模块的 16 种组合、四节点模拟、启动与过期边界、排名、阻止升主、可选及延迟抢占、双主收敛、候选覆盖与取消、切主等待 1 秒期间接收退备请求、双向切换均先处理网络再执行脚本和服务、3 秒保护、超时脚本及其子进程退出、45 秒限时下完成 11 秒重启、1 秒启动超时后继续执行、服务失败与 STOP |
| 网络命名空间 | 双地址心跳源选择、桥及 VLAN 的 FDB 动态学习与接管、新增时的并发学习、静态绑定保护、退备清理、策略路由冲突避让、受控接口权限、未提交 UCI 保护、配置漂移和设备丢失修复、netifd 异常重启、旧版备机路由迁移、同名动态接口和相同 Metric 路由保护、连续切换和重复清理 |
| 两台 OpenWrt 虚拟机 | 离线安装、默认关闭、启动检查、主备切换、管理回程、备机默认路由及 DNS、在两端分别接管后获取实际 DHCPv4 租约、静态 ULA 连通、切换前后收到同一链路本地地址发出的 RA、配置自愈且不重放脚本、延迟抢占和独立卸载 |
| 独立业务模块 | 只开启集群时，启动、接管、不抢占重入、延迟抢占、检查和 STOP 均未改动业务状态。不同模块组合共同选举。关闭网关会释放归属明确的资源，重新启用时检查共享地址和 MAC |
| 故障注入 | 基础 LAN 的 DHCP 冲突阻止启动，运行中相同冲突仅告警。双向阻断 UDP 29025 后形成双主，恢复后按排名收敛。强制关闭主虚拟机后备机接管 |

额外回归测试使用 jsdom 加载 OpenWrt 模板内的原生 LuCI 表单、控件、校验和 UCI 模块。设备 RPC、文件与配置应用均使用模拟数据。准备好独立的 Node.js 测试目录和 jsdom 31.3.0 后，在仓库根目录执行以下命令。最后一个参数可替换为已解包的 APK 的 `www` 目录。

```sh
NODE_PATH="$PWD/build/ui-dom/node_modules" node tests/luci-native.cjs "$ROUTERHA_LAB/root" package/luci-app-routerha/htdocs
```

该用例覆盖页面开关全开及全关时各八种子开关组合、隐藏字段保留、服务增删和排序、跨页重置、脚本冲突和部分写入失败、修改后恢复原值、只保存脚本及配置应用。另用隔离的 OpenWrt rpcd 核验两份脚本的读写、清空与再次写入。使用 Bootstrap 主题和模拟配置检查桌面与窄屏布局，未在实机浏览器中保存配置。

## 5. 实机验证范围

在两台使用网桥和 VLAN 的 OpenWrt AP 上验证了 0.3.0-r6 的共享 IPv4、固定网关 MAC、管理地址回程和延迟抢占。两台设备的管理接口 Metric 为 100，共享接口为 10。逐台升级时，备机成功接管，原主恢复后按配置抢占。未在这次实机验证中启用受控业务接口、服务或补充脚本。AP 结果不能用来估计 PPPoE、IPv6 或其他应用的恢复时间。

## 6. 正式发布

`package/version.mk` 统一定义两个包的版本。运行本地回归测试后推送形如 `v0.3.0-r8` 的新标签。[项目工作流](../.github/workflows/release.yml)先运行 LuCI 测试，再调用锁定到同一提交的 [openwrt-feed 构建工具和工作流](https://github.com/JerryFecl3/openwrt-feed)。手动触发只构建，推送标签才发布。发布包和清单使用独立项目密钥签名，仓库只保留[公钥](../keys/routerha-public.pem)。

下载同一 Release 的 `manifest.json` 和 `manifest.sig` 后，在仓库根目录执行

```sh
openssl dgst -sha256 -verify keys/routerha-public.pem -signature manifest.sig manifest.json
```

校验成功后，再按清单核对两个 APK 的 SHA256。聚合源验证签名、版本、架构和文件清单后追加软件源签名，生成各架构索引。订阅设备无需再导入本项目公钥。

0.3.0-r9 另做了双向抢占测试。旧主的 `backup.sh` 先检查 `ha-lan` 已消失，再等待 6 秒。新主报告 `MASTER OK` 后，从旧主每秒探测一次共享 IPv4 地址，共 4 次。两个方向都在脚本结束前收到回复，分别收到 3 包和 4 包。第一组丢失首包，原因未确定。判断客户端恢复时间需要实际探测，不能只看执行结果。

0.3.0-r8 在两台隔离虚拟机上从 r7 同时升级核心和 LuCI。一台只开启集群，另一台全部关闭。升级后核对了开关、角色、UCI 配置、两个补充脚本和网络状态。再单独启用服务控制，将测试服务的 `start_timeout` 设为 45 秒，确认 11 秒后启动完成，停止 RouterHA 时正常退备。另用模拟时钟验证了两组命令分别耗尽预算后互不影响。

0.3.0-r2 的 FDB 回归用例在隔离网桥上由 veth 对端发出带共享 MAC 的 ARP 帧。旧版会在升主时遇到 `File exists`，新版立即将端口动态项替换为本地永久项。另用两台隔离虚拟机以 `br0.1` 为基础接口，从 r1 更新执行器后验证备机接管、原主抢占和网关连通性。`offload` 标志由模拟数据覆盖，硬件转发仍需实机验证。

在 0.3.0-r1 的一次网关测试中，从主虚拟机进程退出到备机报告 MASTER、执行成功且共享接口已上线约 2.6 秒。心跳失效从最后一包开始计时，观测还受 0.5 秒轮询和虚拟机调度影响。这个数值不代表业务恢复上限。只开启集群时仅计角色变化，不验证业务就绪时间。

IPv6 测试把 RA 通告间隔缩短到 3～5 秒，分别在对端用 nftables 计数器确认收到共享设备链路本地地址发出的 RA。没有验证默认路由有效期、终端选路或 NAT66。

## 5. 留给共同实战验证

- 真实 LuCI 页面、桌面与手机布局、rpcd 授权、保存与应用，以及真实设备断电后的启动顺序。
- 目标 x86 与 ARM 硬件，PVE 多 MAC、DSA、交换机学习、VLAN 和实际客户端的 ARP / IPv6 邻居缓存行为。
- PPPoE、DHCPPlus、运营商 IPv6、NAT66、IPTV、第三方服务脚本及终端真实断流时长。动态租约和连接状态仍不在同步范围内。
- 实战前另行确认恢复入口、配置备份、既有主备机制退出顺序、回退方案与维护时间。
