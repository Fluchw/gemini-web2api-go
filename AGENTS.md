# AGENTS.md — gemini-web2api-go 部署与运维约定

> 本项目把 Google Gemini 网页端反代成 OpenAI 兼容 API。上游：
> [zexadev/gemini-web2api-go](https://github.com/zexadev/gemini-web2api-go)。
> 本文只记录**本部署实例特有的**环境、约定与踩坑；功能说明看 `README.md`。

## 一、本实例的关键信息

| 项 | 值 |
|---|---|
| 源码 | `/opt/gemini-web2api-go` |
| 镜像 | `gemini-web2api:local`（从源码构建） |
| 容器 | `gw2a`，`restart=unless-stopped` |
| 数据卷 | `gw2a-data` → `/data` |
| 管理面板 | `http://127.0.0.1:8083/admin`，token `gw2a-admin-dev` |
| API key | 存在 `/tmp/gw2a-key`（面板「设置」页可查完整值） |
| 备份 | `/opt/gw2a-backup/` |

### 绑定地址（三个）

```
127.0.0.1       本机
100.64.173.41   tailscale
142.249.167.6   公网网卡（由 iptables 白名单限制来源 IP）
```

**重建容器时三个都要带**，漏一个会导致对应入口不可用。`deploy.sh` 里是
`BIND_ADDRS` 数组，改绑定改那里。

## 二、部署

```bash
cd /opt/gemini-web2api-go
./deploy.sh              # 完整部署
./deploy.sh --check      # 只检查，不部署
./deploy.sh --no-backup  # 跳过备份
```

九阶段：同步闸 → 语法守卫 → 数据备份 → 构建 → 重建 → 等待就绪 →
一致性验证 → 模型与配置 → 完成。

### 为什么必须用脚本而不是手工 docker run

踩过的坑：

| 坑 | 后果 |
|---|---|
| `docker restart` | **不会用新镜像**，改了代码还在跑旧的 |
| 漏 `-p` | 某个入口直接不可用 |
| 漏 `-v gw2a-data:/data` | 历史记录写入容器临时层，重建即丢 |
| 构建失败仍起容器 | 跑的是上一次的镜像，且没人发现 |

脚本在最后会验证：容器镜像名、数据卷挂载、监听地址数量、管理 API 可登录。
**「容器里跑的是不是这次构建的代码」由 git 版本 + 镜像名双重确认。**

### 构建环境限制

宿主机 `HOME=/opt` 只读，buildx 写缓存会 `permission denied`：

```bash
export DOCKER_CONFIG=/tmp/.dockercfg-module   # 所有 docker 命令都要
```

## 三、模型配置（已按实测调整）

### 当前只有两个模型，都走匿名 Auto

```go
"gemini-3.6-flash":      { Mode: 1, AnonMode: 6, UpstreamAliases: ["4 Hydrogen", "3.5 Flash-Lite"] }
"gemini-3.5-flash-lite": { Mode: 6, AnonMode: 6, UpstreamAliases: ["4 Hydrogen"] }
```

### 为什么两个都改成 `AnonMode: 6`

原来 `gemini-3.5-flash-lite` 是 `AnonMode: 1`（匿名固定 3.5 Flash-Lite），
但匿名下上游 Auto 常返回 **4 Hydrogen**，开 `strict_model` 时这被判成降级并回 **429**。
那其实是「请求轻量版却拿到更强版」的假失败。

实测数据（匿名，简单问题 `hi`）：

| 配置 | 结果分布 |
|---|---|
| `AnonMode: 6`（Auto） | **4 Hydrogen 17/20，3.5 Flash-Lite 3/20** |

所以两个模型走 Auto 后行为基本一致，且都能拿到 4 Hydrogen。

**注意 `mode` 在匿名/登录下的语义不同**（源码 `ModelConfig.AnonMode` 注释）：

| mode | 匿名时实际返回 |
|---|---|
| 1 | **固定 3.5 Flash-Lite** |
| 6 | 网页 Auto（随机 4 Hydrogen 或 3.5 Flash-Lite） |

登录态下 mode 1 → 4 Hydrogen，与匿名完全不同。改配置时务必区分。

### `strict_model_require_upstream`（本实例新增）

```json
{
  "strict_model": true,
  "strict_model_require_upstream": "4 Hydrogen"
}
```

非空时**只接受上游自报这个名字**的结果，其余当降级重试（受 `retry_attempts` 约束）。
典型用法就是填 `"4 Hydrogen"` —— Auto 偶尔给 3.5 Flash-Lite 时自动重试直到拿到。

生效时日志可见：

```
[strict_model] 匿名出口被降级成 3.5 Flash-Lite，原地重试
```

**代价**：Auto 落到 3.5 Flash-Lite 的概率约 15%，每次多一次重试，平均耗时 +15%。
极端情况重试 3 次仍失败（概率约 0.3%）会返回 429。

生产实测（100 并发，限额充足）：**98/100 成功，全部为 4 Hydrogen**。

## 四、出口代理：接 Resin

本实例通过 resin 的 `g2a` 平台出网，不用直连。

### 代理池配置

```
socks5h://g2a.:HwcpCVvQGMqq6RdJReDnKBK74PIRfO98Sq9ZX3jYb30@172.17.0.1:2260
```

### 三个必须记住的点

**1. 必须用空账号 `g2a.`（带点），不能用随机账号名**

| 写法 | 行为 | 租约 |
|---|---|---|
| `g2a.某个名字` | 固定到某节点 7 天 | **每请求新增一条租约**，会撑爆 `state.db` |
| **`g2a.`** | 每次重新选节点 | **不建租约** ✅ |

实测 20 次请求 → 20 个不同出口，租约数零增长。

**2. Go 不接受完全空的用户名**

```
socks connect tcp ...: invalid username/password
```

必须写 `g2a.:TOKEN@...`（`g2a.` 后面什么都不跟）。
`curl` 的 `socks5h://:TOKEN@...` 这种写法 Go 标准库不认。

**3. 容器访问 `172.17.0.1:2260` 需要防火墙放行**

resin 是 host 网络监听 `*:2260`，但 iptables 白名单只允许 tailscale 和 127.0.0.1，
docker bridge 流量会被 DROP。需要给 2260 加 `172.17.0.0/16` 白名单
（规则在 `/opt/iptables-persist/whitelist.rules`，见 resin 项目 AGENTS.md）。

**不要用 socat 转发绕过** —— 多一个进程、多一跳，且 socat 的 `backlog` 默认 5，
并发一高就 `connection refused`。直接用防火墙白名单。

### 为什么 g2a 比 Default 好

| 平台 | 探测目标 | 生产可路由节点 |
|---|---|---|
| `Default` | gstatic/generate_204 | ~845 |
| **`g2a`** | **gemini.google.com/app（二次探测）** | **~500-585** |

差的那 ~300 个节点对 gstatic 正常、对 Gemini 返回 403/302，用 Default 会大量失败。

## 五、限流与并发（自动调整）

gemini-web2api 的限流是**按出口 slot** 算的。接 resin 时只看到**一个** slot
（`resin-g2a`），所以 `per_ip_*` 实际是**整个池子的总限额**。

### 自动调整服务

```
/opt/resin-deploy/auto_concurrency.py
resin-auto-concurrency.service   # 每 5 分钟跑一次
```

换算逻辑（按实测标定）：

```python
conc = clamp(nodes * 0.5, 10, 500)    # 节点数一半
rpm  = clamp(conc * 6,   60, 6000)
rph  = clamp(conc * 120, 200, 100000)
```

### 实测依据（对 g2a 平台直压 gemini.google.com/app）

| 并发 | 成功 | 成功率 |
|---|---|---|
| 50 | 41 | 82% |
| 100 | 83 | 83% |
| 200 | 166 | 83% |
| 300 | 229 | 76% |
| 500 | 419 | **84%** |

**成功率在 80% 上下持平到 500 并发**，说明节点池（~565）完全撑得住。
失败构成里 302 随并发线性增长，那是**节点被临时封**，不是并发压垮了网关 ——
限流再低也救不了。

当前生产值（约 585 节点）：`concurrent=293 / rpm=1758 / rph=35160`。

### 改公式后必须重启服务

`systemd` 加载的是启动时那份代码。改 `auto_concurrency.py` 后必须：

```bash
systemctl restart resin-auto-concurrency.service
```

否则服务会用旧公式把你手动设的值改回去（踩过：设了 300 被改回 29，
排查了半天以为是代码没生效）。

## 六、故障排查

| 现象 | 原因 | 处理 |
|---|---|---|
| 大比例 `302` | 节点被 Google 封 | 换 resin 平台 / 等二次探测剔除 |
| 大比例 `429` | **gw2a 自己的限流**（不是上游） | 检查 `per_ip_concurrent` 是否被自动服务改回低位 |
| `proxy_unavailable` | resin 代理全熔断 | 检查 resin 容器与 g2a 平台节点数 |
| `invalid username/password` | 代理 URL 用空用户名 `://:token@` | 改成 `://g2a.:token@` |
| 请求走直连不走 resin | 代理池里那条被熔断（`fail_count>=5`） | 面板看 `last_error`，必要时重置 |
| 模型名报错 `retired` | 用了已下线的模型名 | 见第三节 |

### 排查顺序

```bash
# 1. 容器本身
docker ps --filter name=gw2a

# 2. 服务健康
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer $(cat /tmp/gw2a-key)" http://127.0.0.1:8083/v1/models

# 3. 代理池状态（看是不是全熔断了）
curl -s -b /tmp/adm.cookie http://127.0.0.1:8083/admin/api/proxies

# 4. 请求记录里的真实出口与错误
curl -s -b /tmp/adm.cookie "http://127.0.0.1:8083/admin/api/requests?limit=20"

# 5. resin 侧
curl -s -H "Authorization: Bearer saber520" http://127.0.0.1:2260/api/v1/platforms
```

**看请求记录时重点看 `upstream_model` 字段** —— 它是上游自报的真实模型，
和请求的 `model` 不一定一致。API 响应体里看不到这个字段，只有面板/管理 API 有。

## 七、已知限制

- **`/v1/chat/completions` 响应里没有真实模型**，`model` 字段回显的是请求名。
  想知道真实的查 `/admin/api/requests`，或开 `strict_model` 让它报错。
- **token 数是 tiktoken 估算**（`cl100k_base`），不是 Gemini 真 tokenizer，
  中文偏差 ±20%。
- **输入上限 128000 UTF-8 字节**（中文约 4.2 万字），挂 cookie 可到 16 万。
  超了会先尝试转附件，再超才报错。
- **`max_tokens` / `temperature` 等采样参数被静默忽略** —— 上游网页端没有对应旋钮。

## 八、代码改动记录

本实例对源码做过以下修改（都已提交到 `main`）：

| 提交 | 内容 |
|---|---|
| `cb8aac6` | 两个 flash 模型统一走 `AnonMode: 6`；新增 `strict_model_require_upstream`；修测试签名 |
| 更早 | 匿名降级改「原地重试」（不换出口、不冷却）；新增 `deploy.sh` |

**注意**：这些改动是本地提交，**没有推到上游 fork**。要推的话先确认远端：

```bash
git remote -v   # 上游项目默认指 zexadev/gemini-web2api-go
```

## 九、与 Resin 的接口

```
gw2a 容器 (172.17.0.5)
    │ socks5h://g2a.:TOKEN@172.17.0.1:2260
    ↓
resin 容器 (host 网络，*:2260)
    │ g2a 平台的 585 个节点（通过 Gemini 二次探测）
    ↓
gemini.google.com
```

依赖关系：**resin 不启动 → gw2a 所有请求失败**（`proxy_unavailable`）。
重启顺序无所谓（都有 `unless-stopped`），但排查时先确认 resin 活着。
