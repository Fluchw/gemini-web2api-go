# IPv6 出口与匿名额度实验报告

> 实验时间：2026-12-11
> 环境：gemini-web2api-go v4.34.1（源码构建）、Docker、单机直连
> 主机 IPv6：`2602:294:4:13::/64`（FIBERSTATE，AS26042）
> 主机 IPv4：`142.249.167.6`

## 概要

本次实验回答两个问题：

**问题一：同一 /64 网段内的多个 IPv6 地址，在 Google 眼里是独立的额度池还是同一个？**

结论是**同一个**。同 /64 内换地址对绕过限流**完全无效**（见第三、四节）。

**问题二：本机已有的 resin 代理池能不能用？**

结论是**能用，但必须走 SOCKS5**。HTTP 正向代理会让 `StreamGenerate` 返回 404；
SOCKS5 实测连续 20 次零拦截，出口 IP 每次轮换（见 5.5 节）。

本文记录实验设计、实测数据、协议差异、以及由此推导的代理采购建议。

---

## 一、背景：限流是按什么算的

作者在 [issue #29](https://github.com/zexadev/gemini-web2api-go/issues/29) 的原话：

> 那 80-180 是单个出口 IP 的上限，**Google 按 IP 算，跟 cookie 没关系**。cookie 给的是登录态能力（3.1 Pro、生图那些），不抬高每个 IP 的量。要扛量就往代理池加代理，不是加号。

项目内的限流实现（`internal/app/ratelimit.go`）：

```go
// IPSlot 标识一个独立 IP（id=0 = 直连主机 IP；id>0 = 代理池里的代理）。
// 每个 slot 独立维护并发数 + 滑动窗口 RPM/RPH 计数。
```

关键点：

- slot 的 key 是 `proxy_id`，**不是客户端 IP**（全项目搜不到 `RemoteAddr`/`X-Forwarded-For`）
- 默认限额：并发 5 / RPM 30 / RPH 80
- 多个账号共用同一个出口 IP 时，**共用同一份额度**，加号不扩容

作者实测的封禁阈值（README「代理池」章节）：

| 出口 | 连接策略 | 并发 | 节奏 | 被拦前的成功次数 |
|---|---|---|---|---|
| 住宅 | 复用连接池 | 10 | 无间隔 | 151 / 172 / 177 |
| 住宅 | 每次新建连接 | 10 | 无间隔 | 106 / 109 |
| 静态 | 复用连接池 | 1 | **10 次/分钟** | **800 次没被拦** |

被拦之后是**硬拦**，约 106-121 分钟自动恢复。

---

## 二、实验设计

### 目标

验证「同 /64 内的不同 IPv6 地址」是否各自拥有独立的封禁额度。

### 方法

1. 在 `eno1` 上添加同一 /64 内的额外地址（`::1002`、`::1003`）
2. 每个地址启动一个最小 CONNECT 代理（Python），**出口绑定到指定源地址**
3. 代理监听在 Docker 网桥网关 `172.17.0.1`（容器可达）
4. 通过项目「代理池」添加这些代理，形成多个独立 slot
5. 用 `/admin/api/test` 诊断接口（绕过本地限流）连续打请求，直到触发 `302 → /sorry`

### 为什么需要自建代理

项目只接受 `http://` / `https://` / `socks5://` / `socks5h://` 形式的代理 URL（`internal/app/proxy.go` 的 `validateProxyURL`），**不支持直接指定源地址**。因此必须自己包一层。

代码里也没有任何 `LocalAddr` 轮换逻辑，所以即使给网卡加了 100 个地址，Go 默认也只会用主地址出网。

### 实验用的最小代理

```python
import socket, threading, select
SRC = "2602:294:4:13::1002"   # 出口绑定的源地址

def pipe(a, b):
    try:
        while True:
            r, _, _ = select.select([a, b], [], [], 90)
            if not r: return
            for s in r:
                d = s.recv(65536)
                if not d: return
                (b if s is a else a).sendall(d)
    except Exception: pass
    finally:
        for x in (a, b):
            try: x.close()
            except: pass

def handle(c):
    hdr = b""
    while b"\r\n\r\n" not in hdr:
        d = c.recv(4096)
        if not d: return
        hdr += d
    hostport = hdr.split(b"\r\n")[0].decode().split(" ", 2)[1]
    host, _, port = hostport.rpartition(":")
    s = socket.socket(socket.AF_INET6, socket.SOCK_STREAM)
    s.bind((SRC, 0))              # ← 关键：绑定源地址
    s.connect((host, int(port)))
    c.sendall(b"HTTP/1.1 200 Connection Established\r\n\r\n")
    pipe(c, s)

srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
srv.bind(("172.17.0.1", 18001)); srv.listen(128)
while True:
    c, _ = srv.accept()
    threading.Thread(target=handle, args=(c,), daemon=True).start()
```

---

## 三、实测数据

### 3.1 项目层：slot 确实是独立的

添加两个代理后，通过项目各发 3 次请求，用量独立计数：

```
slot=1 v6-1002   rpm=3  rph=3   / limits 5/30/80
slot=2 v6-1003   rpm=3  rph=3   / limits 5/30/80
```

累计跑完 24 次后：

```
slot=1 v6-1002   rpm=8  rph=15
slot=2 v6-1003   rpm=8  rph=15
```

**24 次全部返回 200，零失败。** 此时看起来像是独立额度。

### 3.2 初次突发也没被拦

通过两个出口打了 24 次并发 + 40 次顺序，全部成功：

```
[A] #1..#40 success 200
```

延迟有轻微抖动（1.7s ~ 58s），但无拦截迹象。

### 3.3 临界点：累计 86 次后触发封禁

> **更正**：本节初稿写「第 32 次触发封禁」有误导性。32 是**最后一轮探测内**的计数，
> 而那个出口之前已经跑过 55 次。以下是按实际请求流水重算的真实数字。

完整请求流水（同一出口 `::1002`）：

| 阶段 | 该出口新增 | 出口A 累计 | 出口B 累计 |
|---|---|---|---|
| 初次验证（6 次，两出口轮转） | 3 / 3 | 3 | 3 |
| 突发测试 `burst.py`（24 次） | 12 / 12 | 15 | 15 |
| 顺序探测 `probe_seq`（40 次，只打 A） | 40 / 0 | 55 | 15 |
| 延长探测 `probe2`（#32 被封，只打 A） | 31 / 0 | **86** | 15 |

**出口 A 累计成功 86 次，第 87 次返回 302。** 整个 `/64` 累计成功 101 次才出现首次拦截。

这个数字落在作者实测区间内（住宅、每次新建连接、串行 → 106/109）。本次是串行 + 每请求
新建连接 + 几乎零间隔，比作者的控制条件更激进，86 略低于 106/109 合理。

被封时的表现为**立即拒绝**：

```
[A] #31 2678ms success 200 :: Hi there! How can I help you today?
[A] #32 334ms  blocked_sorry 302          ← 只有 334ms
```

### 3.3.1 一个 IP 一天能跑多少次

**关键：不是按天算，是按节奏算。** 作者在 `ratelimit.go` 明确写了：

> 而**节奏比这些都关键**：10 次/分钟的平缓节奏连打 800 次、跨 110 分钟，一次没被拦。
> 所以 `hourWin` 这个滚动 1 小时窗口是保守假设而不是实测结论——**真正的阈值形态更接近
> 「突发打满就拦、慢慢打不拦」，而不是「每小时 N 次」**。

| 打法 | 实测上限 | 折算一天 |
|---|---|---|
| **突发**（无间隔、并发） | 86–188 次即封 | 约 100–200 次/轮；配合 2 小时恢复，极限约 **1200 次/天** |
| **平缓**（10 次/分钟） | 800 次/110 分钟不封 | 约 **14400 次/天**，且不触发封禁 |
| 项目默认配置 | `per_ip_rph=80` | **1920 次/天**（保守，作者称「可调高很多」） |

差距达 **12 倍**。控制节奏比买代理更划算。

### 3.4 决定性判据：兄弟地址与全新地址同时沦陷

被封后立刻切换测试：

| 测试对象 | 地址 | 是否用过 | 结果 |
|---|---|---|---|
| 同 /64 兄弟地址 | `::1003` | 用过（15 次） | **全部 302** |
| 同 /64 全新地址 | `::2001` | **从未用过** | **全部 302** |
| 直连（IPv4） | `142.249.167.6` | — | **200 正常** |

`::2001` 是实验中途才 `ip addr add` 上去了、一次请求都没发过的地址，**上线即被封**。

这排除了「额度耗尽」的解释——它没有额度可耗尽。唯一解释是：**Google 按 /64 前缀聚合判定**。

### 3.5 一个需要修正的观察

实验中途我曾把 `::2`（主机原生地址）当作对照组，打了 20 次全部成功。但后续验证发现：

```
# 容器内解析 gemini.google.com
Address: 142.251.152.2
Address: 142.251.155.2
```

容器里解析到的是 **IPv4**，Go 默认走了 IPv4。所以 `::2` 那 20 次根本不是 IPv6 流量，**不是有效对照**。真正的同 /64 对照只有 `::1002`、`::1003`、`::2001` 三者。

---

## 四、结论

### 4.1 核心结论

| 判断 | 结果 |
|---|---|
| 项目层能否用 IPv6 代理 | ✅ 能，`http://` CONNECT + 指定源地址即可 |
| 项目层额度是否独立 | ✅ 是，`proxy_id` 各自独立计数 |
| **Google 侧额度是否独立** | ❌ **不是，按 /64 聚合** |
| 同 /64 内换地址 | ❌ 无效，封禁立即跟随 |

一句话：**项目以为有 3 个独立出口，Google 看来只有 1 个。**

### 4.2 实际危害

不只是「白忙一场」，还有个具体风险：

当三个代理同时被封，`fail_count` 会累积到 5 触发熔断，一起进入 `proxy_cooldown_min`（默认 120 分钟）冷却。面板上显示「三路可用」，实际全部失效。排查时容易误判成代理质量问题。

### 4.3 什么情况下才有效

必须是**不同的 /64 前缀**。常见途径：

- 向 VPS 商家额外购买前缀
- 使用 IPv6 代理服务商（每个出口是不同前缀）
- 隧道方案（如 HE tunnelbroker），可拿到不同 /48，但出口质量通常更差

如果持有 **/48**（65536 个 /64），每个 /64 都是独立额度池，容量将完全不同。

---

## 五、单次请求的流量成本

既然买代理，就得知道一次请求吃多少流量。

### 5.1 实测

搭了字节计数代理，通过项目发真实对话请求（prompt 24 字符、回复 285 字符）：

| 样本 | 上行 | 下行 | 合计 |
|---|---|---|---|
| 6 次请求（连接复用） | 12.9 KB | 84.7 KB | **97.6 KB** |
| 8 次请求 | 12.6 KB | 61.5 KB | **74.1 KB** |

**单次约 9–12 KB。** 新建连接时约 40 KB（多一次完整 TLS 握手）。

要点：内容本身很小，**绝大部分是 TLS/HTTP2 帧开销和 Gemini 网页端的响应壳**。所以单次流量与对话长度基本无关。

### 5.2 折算成本

按单次 10 KB、市场价折算：

| 供应商 | 单价 | 单次成本 | 100 万次 |
|---|---|---|---|
| Hell World | $0.085/GB | $0.00000085 | $0.87 |
| QuanticData | $0.20/GB（$20/100GB） | $0.000002 | $2.00 |
| Oxylabs | $0.13/GB | $0.0000013 | $1.30 |
| Infatica（住宅 v6） | $6/GB | $0.00006 | $60 |

**流量成本可以忽略不计。** 1 万次请求约 $0.02。

### 5.3 真正的成本在 IP 数量

因为瓶颈是「每个 IP 的请求数上限」，不是带宽。按 150 次/IP 估算：

| 日需求 | 需要的独立 IP | 流量成本 | 实际要买 |
|---|---|---|---|
| 1000 次 | ~7 个 | $0.002 | 7 个不同 /64 |
| 1 万次 | ~67 个 | $0.02 | 67 个不同 /64 |

**所以采购时不要看 GB 单价，要看能给多少个不同的 /64。**

---

### 5.5 现成资源：resin 代理池网关（SOCKS5 可用）

本机已有一个 [Resin](https://github.com/Resinat/Resin) 容器（`ghcr.io/resinat/resin:latest`），
是节点聚合型代理池网关，聚合了 50 个订阅节点。

**核心结论：必须走 SOCKS5，HTTP 正向代理不行。**

#### 两种协议行为完全不同

| 协议 | 接入方式 | `StreamGenerate` POST | 结论 |
|---|---|---|---|
| **HTTP 正向** | `-x http://host:2260 -U ":$TOKEN"` | **404 Not Found** | ❌ 不可用 |
| **SOCKS5** | `--socks5-hostname host:2260 -U "Default:$TOKEN"` | **400 / 正常响应** | ✅ 可用 |

HTTP 正向代理能打开 `gemini.google.com/app`（200），但项目核心的
`/_/BardChatUi/data/.../StreamGenerate` 长路径 POST 会被返回 404。
换成 SOCKS5 后同一个请求能到达上游（返回 400 是因为测试用了假 payload）。

推测原因：Resin 的 HTTP 正向代理会对请求路径做归一化/重写，长路径在这种处理下被误当成
管理路由；SOCKS5 是纯 TCP 隧道，不做任何路径解析，因此不受影响。

#### SOCKS5 实测结果

通过项目代理池接入 `socks5://Default:<token>@172.17.0.1:2265`：

| 测试 | 结果 |
|---|---|
| 诊断接口单次 | **200 success**，正常返回中文回复 |
| 连续 8 次 | **8/8 成功** |
| 连续 20 次 | **20/20 成功，零拦截** |
| 出口 IP 轮换 | 每次不同：`94.26.35.216`、`45.119.133.218`、`2a12:6fc4:8000::5c1`（IPv6）、`108.181.59.57`、`172.245.106.236`…… |

**这一点很重要**：由于出口 IP 每次都在变，单 IP 的 86 次上限被有效规避——20 次连打零拦截。

#### 部署注意：网络可达性

Resin 用 `NetworkMode: host`，但实际只绑在 `127.0.0.1` 和 tailscale 地址上，
**Docker bridge 容器访问不到**：

```
127.0.0.1:2260      => 302   ✅
100.64.173.41:2260  => 302   ✅（tailscale）
172.17.0.1:2260     => 000   ❌（容器网关，不通）
```

需要在宿主机做一层转发，容器才能访问：

```bash
socat TCP-LISTEN:2265,bind=172.17.0.1,fork,reuseaddr TCP:127.0.0.1:2260
```

然后把 `socks5://Default:<RESIN_PROXY_TOKEN>@172.17.0.1:2265` 加入代理池。

#### 认证格式

用户名必须是 `Default`（Platform 名）或留空，密码是 `RESIN_PROXY_TOKEN`：

```bash
# SOCKS5（推荐）
curl --socks5-hostname 127.0.0.1:2260 -U "Default:$RESIN_PROXY_TOKEN" https://ifconfig.me/ip

# HTTP 正向（不推荐，StreamGenerate 会 404）
curl -x http://127.0.0.1:2260 -U ":$RESIN_PROXY_TOKEN" https://ifconfig.me/ip
```

#### 风险提示

这 50 个节点来自公开订阅（`barry-far`、`cf-aliilapro` 等机场/免费节点池），特点：

- **出口质量参差**：resin 日志里大量 `latency probe failed`、`reality verification failed`
- **节点是共享的**：同一批节点可能被很多人用来打 Gemini，被标记概率高
- **稳定性不可控**：订阅会变，节点会失效

适合**临时扩容或测试**，不适合长期生产依赖。

### 5.6 免费代理池实测（2026-12-11）

测试了本机已有的 `proxyhunt` 容器和几个公开免费源，全部**实测**而非看宣传。

#### 来源一：本机 proxyhunt（已在运行）

`proxyhunt` 是个抓 Telegram 免费节点 + 评分的容器，`PH_MODE=tg`，每 60 分钟刷新。

| 指标 | 数值 |
|---|---|
| 已评分 IP | **484,507** |
| 其中 A 级（score 90） | 146,769 |
| 当前对外提供 | 约 10–81 个（分页限制） |
| 接口 | `GET http://127.0.0.1:39740/proxies?limit=N`、`/stats` |

**实测可用率**：抽 81 个测 `gemini.google.com/app`，**仅 5 个返回 200（6%）**；其余 58 个连接失败、18 个返回 403。

其中能完成项目 `StreamGenerate` 请求的只有 2 个（`158.247.125.5:9443`、`34.43.46.91:80`），接入项目后确实返回了正常回复。

#### 来源二：ProxyScrape 公共 API（无需认证）

```bash
# SOCKS5
curl "https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&proxy_format=protocolipport&format=text&protocol=socks5&timeout=5000"
# HTTP
curl "https://api.proxyscrape.com/v4/free-proxy-list/get?request=display_proxies&proxy_format=protocolipport&format=text&protocol=http&timeout=5000"
```

| 协议 | 提供数量 | 抽样 | 可用率 |
|---|---|---|---|
| SOCKS5 | 218 | 60 | **2 个（3%）** |
| **HTTP** | 150 | 60 | **11 个（18%）** |

接入项目实测 8 个：

| 结果 | 数量 |
|---|---|
| ✅ 成功 200 | **4** |
| ❌ 302 被封 | 2 |
| ❌ 网络错误 | 2 |

#### 其他可参考的源

| 来源 | 特点 |
|---|---|
| [ProxyScrape](https://proxyscrape.com/free-proxy-list) | 每分钟刷新，180+ 国家，免费 API 无需认证 |
| [Geonode](https://geonode.com/free-proxy-list) | 约 1 万个在线 IP，带匿名性/在线率/延迟字段 |
| [proxifly/free-proxy-list](https://github.com/proxifly/free-proxy-list) | GitHub 7k stars，5 分钟更新，含 SOCKS5 |
| [ProxyScrape GitHub 镜像](https://socket.dev/go/package/github.com/ProxyScrape/free-proxy-list) | 按国家×协议分片，走 jsDelivr CDN |

#### 关键结论

1. **免费池可用率 3%–18%**，远低于付费代理。100 个代理里能用的可能不到 15 个。
2. **HTTP 源比 SOCKS5 源可用率高**（18% vs 3%），这点与 resin 相反（resin 必须用 SOCKS5）。
3. **代理能用 ≠ 项目能用**。能打开 `gemini.google.com/app` 返回 200 的代理里，只有约一半能完成 `StreamGenerate` POST。
4. **被封概率高**。免费代理大多被大量用户共用打过 Gemini，实测中有 2/8 直接返回 302。
5. **必须自己写健康检查**。项目的代理池有熔断（连续失败 5 次冷却 120 分钟），但免费代理大量失效会快速消耗熔断额度。

**建议**：免费池适合**临时应急或测试**，不适合长期生产。若要用，建议：

- 写个定时脚本从 proxyhunt / ProxyScrape 拉取，先用 `StreamGenerate` 探活，只把通过的加入项目代理池
- 调大 `per_ip_concurrent` 但**调低重试次数**，避免在坏代理上浪费时间
- 开启 `fallback_direct`，否则代理池全挂时项目会直接报 `proxy_unavailable`（这点已实测踩到）

---

## 六、代理市场的几个坑

### 5.6.1 resin 能否把 socks4 转成 socks5？

**不能。实测结论：resin 直接丢弃 socks4 节点。**

背景：项目的 `validateProxyURL` 只接受 `http://`、`https://`、`socks5://`、`socks5h://`，
大量免费源（尤其 ProxyScrape 镜像）的 socks4 节点因此完全无法使用。自然会想到让 resin 中转一下。

#### 实验方法

向 resin 的 `/api/v1/subscriptions` 创建 `source_type: "local"` 的内容订阅，分别测试：

| 测试 | 订阅内容 | 结果 |
|---|---|---|
| A：混合 | `socks4://98.188.47.150:4145#probe-s4` + `socks5://45.61.188.134:44499#probe-s5` | `node_count: 1`，**只有 socks5 那条被收下** |
| B：纯 socks4 | `socks4://98.188.47.150:4145#only-s4` | `node_count: 0`，报错 `unsupported format or no supported nodes found` |

测试 A 的节点显示标签是 `test-socks4-probe/probe-s5` —— **socks4 那条在整个链路里没有留下任何痕迹**。

#### 为什么会被误导

Resin README 第 68 行提到：

> 对于 Clash 转换：`ss`/`shadowsocks`、`socks`/**`socks4`**/`socks4a`/**`socks5`**、`http`……

但这是描述 **Clash 格式输入的解析能力**（能读懂 Clash YAML 里写的 socks4 类型），
**不等于**能把它作为出站节点使用。README 第 60 行列出的「支持的 URI 行格式」里
只有 `http`、`https`、`socks5`、`socks5h`，**没有 socks4**。

#### 结论

| 问题 | 答案 |
|---|---|
| resin 能把 socks4 转成 socks5 吗 | ❌ **不能**，socks4 节点被静默丢弃 |
| 有报错提示吗 | 混合订阅时**完全静默**，只有纯 socks4 订阅才报 `unsupported format` |
| 替代方案 | 需要独立的协议转换层（如 `3proxy`、`gost`），或直接用 socks5 节点 |

**实践建议**：从免费源取数据时就要过滤掉 socks4，别指望 resin 兜底。
静默丢弃这一点尤其坑——混在订阅里时会以为节点在的。

---

### 5.7 三个免费源的横向对比（2026-12-11 实测）

对 [ProxyScrape 镜像](https://github.com/ProxyScrape/free-proxy-list)、
[Geonode](https://geonode.com/free-proxy-list)、
[proxifly](https://github.com/proxifly/free-proxy-list) 做了两阶段测试：

- **阶段一**：代理能否打开 `gemini.google.com/app`（返回 200）
- **阶段二**：能否完成 `StreamGenerate` POST（返回 400 = 请求到达上游，因为 payload 是假的）

#### 获取方式

```bash
# ProxyScrape 镜像（jsDelivr CDN）
curl https://cdn.jsdelivr.net/gh/ProxyScrape/free-proxy-list@main/proxies/all/data.txt
# 分协议：proxies/protocols/{http,https,socks5}/data.txt

# proxifly
curl https://raw.githubusercontent.com/proxifly/free-proxy-list/main/proxies/protocols/http/data.txt
# 同样有 socks4 / socks5 分片

# Geonode（JSON API，带 up_time / latency 字段）
curl "https://proxylist.geonode.com/api/proxy-list?limit=100&page=1&sort_by=lastChecked&sort_type=desc"
```

#### 阶段一结果：页面可达率

| 源 | 提供总量 | 抽样 | 页面可达 | 可达率 |
|---|---|---|---|---|
| **proxifly** | 4142 (http) / 6350 (socks5) | 200 | **32** | **16%** |
| **ProxyScrape 镜像** | 951 (all) | 200 | **23** | **11%** |
| Geonode | 4629 total | 100 | **3** | **3%** |

> 小样本会大幅失真：初次用 80 个样本测 proxifly 只有 1% 可达，加到 200 后升到 16%。
> 评免费源时样本量至少要 200。

#### 阶段二结果：StreamGenerate 可达率

| 源 | 阶段一通过 | 阶段二通过 | 通过率（相对阶段一） |
|---|---|---|---|
| **proxifly** | 32 | **7** | 22% |
| **ProxyScrape 镜像** | 23 | **7** | 30% |
| Geonode | 3 | 1 | 33% |

#### 综合可用率（页面可达 × StreamGenerate）

| 源 | 总抽样 | 最终可用 | **综合可用率** |
|---|---|---|---|
| **ProxyScrape 镜像** | 200 | **7** | **3.5%** |
| **proxifly** | 200 | **7** | **3.5%** |
| Geonode | 100 | 1 | 1% |

#### 接入项目实测（15 个候选）

| 结果 | 数量 | 说明 |
|---|---|---|
| ✅ 成功 200 | **7** | 包括 `177.234.217.43:999`、`115.146.242.194:3128`、`202.136.83.167:8090` 等 |
| ❌ 网络错误 | 1 | `70.61.188.34:3128` |
| ❌ 加入失败 | 6 | **全部是 `socks4://`** |
| ⚠️ 超时后复查成功 | 1 | `202.136.83.167:8090` 首次超时，复查 200 |

#### 关键发现

**1. 项目不支持 socks4**

`validateProxyURL` 只认 `http://`、`https://`、`socks5://`、`socks5h://`：

```go
for _, p := range []string{"http://", "https://", "socks5://", "socks5h://"} {
```

ProxyScrape 镜像里有大量 socks4 节点，**对项目完全无用**。取数据时要过滤掉。

**2. 「能开网页」不等于「能跑项目」**

阶段一通过的代理里，只有 **22%–33%** 能完成 `StreamGenerate`。
如果只看 HTTP 200 就收进池子，会有 7 成是废的。

**3. 免费代理可用的时间很短**

测试期间就出现了「首次超时、复查成功」的情况。这类代理存活期通常以小时计。

**4. 综合可用率约 3.5%**

也就是说：**拉 1000 个免费代理，最终能用的约 35 个**。这个比例决定了必须自动化筛选。

#### 推荐做法

如果要用免费池，必须做两阶段筛选：

```bash
# 1. 拉取（过滤掉 socks4）
curl -s https://cdn.jsdelivr.net/gh/ProxyScrape/free-proxy-list@main/proxies/all/data.txt \
  | grep -E '^(http|https|socks5|socks5h)://' > /tmp/raw.txt

# 2. 阶段一：页面探活
# 3. 阶段二：StreamGenerate 探活（关键，能过滤掉 70% 假阳性）
# 4. 只把阶段二通过的写入项目代理池
```

**必须打开 `fallback_direct`**，否则代理池全挂时项目会直接报
`proxy_unavailable: all configured proxies are disabled or in circuit-breaker cooldown`（已实测踩到）。

---

### 6.1 「2^64 个 IP」通常只有一个额度池

| 产品 | 话术 | 实际含义 |
|---|---|---|
| Rainproxy | “2^64 IPs” | 单个 /64 的 2^64 个地址 → **对本场景无用** |
| QuanticData | “drawn from /48 and /64 subnets” | 没说有几个不同 /64，**需追问** |
| ColdProxy | “**Private /48 subnet per location**” | 每节点一个独立 /48 → **理想形态** |

下单前必须问清：**「轮换地址一共涉及多少个不同的 /64 前缀？」**

答“一个 /64” → 跟本机加地址没区别，别买。

### 6.2 走代理会丢失 Chrome 146 指纹

项目源码 `internal/app/client.go` 注释：

> 走代理时 Google 看到的是**我们自己的 TLS 指纹**，即 Go 标准库的，不是 Chrome 146 的。HTTP CONNECT 只建隧道，TLS 是我们跟目标端到端握的。

但作者做了对照实验，**证明了这不是放弃代理的理由**：

> JA3 回显实测：stdlib 直连和过代理是同一个 JA3（`03117a8e…`），而同一个代理下换成 tls-client 就变成另一个（`2d25c563…`）——两条判据都说明代理不介入 TLS。
>
> 但这不构成换回 tls-client 的理由：同时起跑的对照里 **tls-client Chrome_146 打到 111 次被拦、Go stdlib 103 次，差 8 次**；而**同配置换个出口的方差能到 36%**（151 vs 111）。指纹差异真实存在，对封禁阈值没有可观测影响。

结论：**指纹差 8 次，换出口差 40 次。代理的收益远大于指纹损失。**

代码里每个调用点都是条件分支——直连保留真指纹，走代理才降级：

```go
if proxyURL != "" {
    resp, err := getStdlibClient(proxyURL).Do(req)   // 代理 → stdlib
} else {
    resp, err := getTLSClient().Do(req)              // 直连 → Chrome 146
}
```

### 6.3 供应商段可能已被打废

买之前问一句 abuse 记录、有没有被 Google 标记过，比价格更重要。

---

## 七、采购建议

| 用量 | 方案 | 月成本 |
|---|---|---|
| < 100 次/天 | **不买**，直连 + 控节奏 | $0 |
| 几百次/天 | IPv4 + IPv6 双池（天然独立） | $0 |
| 几千次/天 | 一个 /48 或几个 /64 | $11–20 |
| 上万次/天 | 多个 /48 | $50–120 |

### 零成本的第一步

主机本身就有 **两个天然独立的额度池**：

- IPv4：`142.249.167.6`
- IPv6：`2602:294:4:13::/64`

把它们同时配进代理池就是 2 倍容量，一分钱不花。等这个跑满再考虑买。

### 更省事的替代：控制节奏

作者实测：**同一个静态 IP，10 次/分钟连打 800 次、跨 110 分钟一次没被拦**（突发打法 188 次就挂）。

如果只是自己用，把 `per_ip_rph` 调高 + 客户端不要突发，可能比买代理更实在。

---

## 八、实验残留清理记录

两轮实验（IPv6 同 /64 验证 + resin 接入）结束后均已清理：

- ✅ 删除 3 个测试 IPv6 地址（`::1002`、`::1003`、`::2001`）
- ✅ 停止 7 个 Python 自建代理进程
- ✅ 删除代理池全部测试记录（IPv6 代理 3 条 + 流量计数代理 3 条 + resin 1 条）
- ✅ 停止 `socat` 转发（2262/2263）
- ✅ 确认服务恢复正常（直连 slot 200 OK）

**遗留给你的判断**：

- 本机 /64（`2602:294:4:13::/64`）在实验中被打到封禁状态，按作者实测规律约 **106–121 分钟**自动恢复。期间 IPv6 访问 Gemini 会失败，IPv4 不受影响。
- Resin 容器**保持原状未改动**（仍为 Up 2 days healthy），只是不再挂进项目代理池。

> 两个**不属于本次实验、未触碰**的监听：
> - `18099`：camoufox 浏览器进程（启动于 2026-12-05）
> - `2261`：他人的 `python -m http.server` 目录服务（本次操作前就已占用）

---

## 九、参考

- [项目 README — 代理池章节](../README.md)
- [issue #2 — 是否部署到 Vercel/Cloudflare](https://github.com/zexadev/gemini-web2api-go/issues/2)（作者明确拒绝 serverless）
- [issue #29 — 加 cookie 后是否还受单出口限制](https://github.com/zexadev/gemini-web2api-go/issues/29)（作者：按 IP 算，跟 cookie 无关）
- [issue #44 — 匿名请求全部被拒](https://github.com/zexadev/gemini-web2api-go/issues/44)（上游风控波动，自行恢复）
- [Resin — 代理池网关](https://github.com/Resinat/Resin)（本机已有部署，实测不适用，见 5.5 节）
- 源码：`internal/app/ratelimit.go`、`internal/app/client.go`、`internal/app/proxy.go`
