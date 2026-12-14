# 项目交接文档 (HANDOFF)

> **给接手这个项目的模型/开发者看的。**
> 本文档描述的是**经实测验证的当前状态**，不是计划。
> 最后验证时间：2026-12-14，全量测试 **14/14 通过**。
> **手机扫码 + 摇杆控制坦克已在真实手机上跑通。**
>
> 先读本文档，再读 `README.md`（README 面向玩家和设计说明，本文档面向实现者）。

---

## 0. 一句话现状

**局域网坦克原型已完成，并且真机验证通过：手机扫码 → 打开手柄页面 → 摇杆控制坦克。**
联机同步经过多进程实测（最多 4 人），手机手柄与扫码链路已在真机上跑通。

下一步：音效、手感打磨。

---

## 1. 环境

| 项 | 值 |
|---|---|
| 项目根目录 | `D:\GameDev2` |
| Godot | `D:\Godot\Godot_v4.7.2-stable_win64.exe`（编辑器） |
| Godot 控制台版 | `D:\Godot\Godot_v4.7.2-stable_win64_console.exe`（跑 headless 测试用，**必须用这个，否则看不到输出**） |
| 渲染器 | GL Compatibility |
| 语言 | 纯 GDScript，无第三方依赖 |
| 版本控制 | **没有 git 仓库**（`git init` 尚未执行） |

> ⚠️ 没有版本控制。动手前建议先 `git init` + 首次提交，否则改坏了没法回退。

---

## 2. 已完成（附验证方式）

### 2.1 确定性战斗模拟 `scripts/sim.gd`（511 行）

纯逻辑，不碰节点/渲染/网络。**这是整个联机正确性的唯一真相来源。**

- 固定 60Hz tick，`TICK_RATE = 60`
- 坦克：转向 + 前后移动（非平移）、HP 100、弹药 5 发、装填 0.55s、弹药回复 3.2s/发
- 子弹：速度 620、伤害 34、**反弹 2 次**、寿命 1.9s
- 回合：先到 15 杀 或 180 秒
- 地图：按种子生成，**中心对称**（180° 旋转对称，非镜像）

**确定性保障手段**（改动时必须保持）：
- 所有浮点经 `_q()` 量化到 1/64
- 输入量化到 `-1 / 0 / 1` 三档（`_quantize_axis`）
- 随机只用 `RandomNumberGenerator` + 显式 seed

**状态指纹**：`state_hash()` —— 所有同步测试都靠它。

### 2.2 联机层 `scripts/net.gd`（286 行）

架构：**主机权威 + 确定性锁步（Host-Authoritative Lockstep）**

- `ENetMultiplayerPeer`，默认端口 `8910`，`MAX_PLAYERS = 4`
- RPC 通道分工：
  - `_c2s_hello` / `_c2s_input` / `_s2c_lobby` / `_s2c_start` / `_s2c_tick` / `_s2c_match_finished` / `_s2c_back_to_lobby` / `_s2c_in_progress`
- **tick 包必须用 `reliable`**（见 §5 教训 1，不可改回 unreliable）
- 主机永不等待：某玩家该 tick 没包就垫"无输入"继续跑
- 客户端不做本地预测，只重放主机下发的输入

### 2.3 主控制器 `scripts/main.gd`（531 行）

- 大厅 UI（开服 / 加入 / 单人练习 / 开始对局）
- 三态主循环：`OFFLINE` / `HOST` / `CLIENT`
- 测试钩子 `freeze_at_tick`：主循环精确停在指定 tick（见 §5 教训 5）

**主机的顺序不能动**：`取输入快照 → sim.step() → 广播快照`。顺序错了客户端会错一帧。

### 2.4 渲染层 `scripts/arena_view.gd`（211 行）

**只读 sim 状态**，绝不修改。改画面不会破坏同步。

含视觉插值、命中闪烁、无敌护盾、HUD。

### 2.5 手机手柄 `scripts/phone/` + `phone/index.html`（已实现，**未在真机验证**）

定位：**手机是"输入设备"，不是"游戏客户端"**。手机不跑 sim、不参与 tick 对齐、不进 `net.gd`，
只把 `{fwd, turn, fire}` 送到主机，主机直接喂给 `sim.push_input()`。
**推论：手机方案零确定性风险**；手机断线只是"该 pid 没输入"，现有垫空帧逻辑天然兜住。

| 文件 | 作用 |
|---|---|
| `scripts/phone/phone_hub.gd` | 总入口：`start() / poll(delta) / active_pids() / get_input(pid)` |
| `scripts/phone/http_server.gd` | 8080，只服务 `res://phone/index.html` 一个文件，无目录映射 |
| `scripts/phone/ws_server.gd` | 8081，WebSocket 接入、4 个槽位、token 重连、静默归零 |
| `phone/index.html` | 单文件页面，动态原点摇杆 + 开火键 + 信号条 |

- 手机 pid 固定 **1001–1004**，与 ENet 的随机 32 位 unique id 天然隔离
- 主机开服时自动启动手机服务；`main.gd` 的 `_process` **每帧都泵 phone_hub**（不在对局也要泵）
- 主机主循环里，手机输入与本机输入一样提前 `INPUT_DELAY` 生效

### 2.6 扫码进场 `scripts/qr.gd` + `scripts/qr_view.gd`（已实现，未真机扫过）

自研 QR 生成器，**无第三方依赖**。用途单一：把 `http://192.168.x.x:8080` 编成二维码，
开服时直接画在大厅里，手机扫一下进场（省掉四个人轮流手输 IP）。

- `scripts/qr.gd`（583 行）：字节模式、纠错 M/L、版本 1-10、8 种掩码择优
- `scripts/qr_view.gd`（69 行）：Control 渲染，含 4 模块静区、整数倍模块缩放
- `main.gd` 开服时调用 `_show_qr(url)`；编码失败静默隐藏，不阻断流程

**为什么值得信任**（不是"我自己编码自己解码"）：
1. 结构校验：定位/定时/校正图形、暗模块位置
2. 格式信息用 BCH 独立重算比对（`format(M,mask0) == 0x5412`）
3. **Reed-Solomon 用 Python 独立实现验证** —— 判据是"码字多项式在生成元的所有根处求值为 0"，
   这个判据与算法实现无关（`tests/rs_reference.py`，且先自检了判据本身）
4. **完整解码往返**：Python 独立解码器把每个矩阵还原成原文（`tests/qr_decode_reference.py`）
5. **从真实渲染像素解码**：Godot 截屏裁出二维码 → 导出 0/1 网格 → Python 解码，
   得到 `http://169.254.146.89:8080`（`tests/qr_screenshot_decode.py`）

> 第 5 条是最强的那个：它证明 qr_view.gd **实际画出的像素**（静区、整数对齐、颜色对比）
> 是可扫描的，而不只是内存里的矩阵正确。

### 2.7 测试（`tests/`，**14 个场景全部通过**）

```powershell
cd D:\GameDev2
powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_all_tests.ps1
```

| 场景 | 文件 | 内容 |
|---|---|---|
| `sim-determinism` | `test_sim.gd` | 同输入两遍模拟、乱序 push、子弹不出界、击杀计分、出生点对称 |
| `map-sanity` | `test_maps.gd` | **200 个种子**检查：掩体不重叠、出生点不卡墙、180° 对称 |
| `lan-2p` | `net_test_main.gd` | 2 个真实进程 900 tick |
| `lan-4p` | 同上 | 4 个真实进程 900 tick |
| `lan-drop` | 同上 | 3 人开局，1 人在 tick 250 掉线，**剩下的人必须不分叉** |
| `live-2p` | `live_main.gd` | 跑真实 `Main.tscn`（含大厅 UI + Input 模拟按键）1500 tick |
| `live-3p` | 同上 | 同上，3 人 |
| `phone-link` | `phone_test_main.gd` | HTTP 页面下发、路径穿越 404、pid 分配、输入解码、满房拒绝、静默归零 |
| `phone-e2e` | `phone_e2e_main.gd` | **真实 `Main.tscn` + 模拟手机**，验证手机输入真的驱动了坦克（实测 51.4px） |
| `qr-generator` | `test_qr.gd` | 结构、格式信息 BCH、版本选择、8 掩码、导出 ECC 块 |
| `qr-reed-solomon` | `rs_reference.py` | Python 独立 GF(256) 实现，根求值判据 |
| `qr-decode-roundtrip` | `qr_decode_reference.py` | Python 独立解码器还原每个矩阵的原文 |
| `qr-strict-decode` | `qr_strict_decode.py` | **模拟真实扫描器**：只从格式信息取掩码，禁止暴力试 |
| `qr-rendered-pixels` | `qr_screenshot_decode.py` | **从真实截图像素解码** |

**最近一次实测结果**：`ALL SCENARIOS PASSED`（14/14）。

**关于偶发失败**：多进程场景偶尔因上一场景进程未完全释放端口而失败。
`run_all_tests.ps1` 里对这类场景做了**一次重试**（`Run-ScenarioRetry`）——
真分叉重试也必然失败，所以这不会掩盖真问题。

> ⚠️ **跑测试前先杀掉残留 Godot 进程**。实测有僵尸进程占着 8080/8081 和
> 测试端口，会让 `phone-e2e` 无故失败：`Get-Process *Godot* | Stop-Process -Force`

**单独跑的入口约定**（这个很容易踩）：
- `extends SceneTree` 的入口脚本：`test_sim.gd` / `test_maps.gd` / `test_qr.gd` / `net_test_main.gd` / `live_main.gd` / `phone_test_main.gd` / `phone_e2e_main.gd` / `qr_screenshot_main.gd` / `shot_main.gd`
- `extends Node` 的实现：`net_runner_node.gd` / `live_runner_node.gd` / `phone_test.gd` / `phone_e2e.gd` / `qr_screenshot_export.gd` / `shot_node.gd`
- **不要混用**——`--script` 只接受 `SceneTree`/`MainLoop` 子类

---

## 3. 未完成 / 待办

### 3.1 手机手柄 / 扫码：**已在真机跑通**（2026-12-14 确认）

真机验证结果：**手机扫码 → 打开手柄页面 → 摇杆控制坦克，全部成功。**

以下是**已经踩过并解决**的，不用再查：

| 现象 | 真实原因 | 解决 |
|---|---|---|
| 手机打不开页面 | 网络是 Public + 无防火墙规则 | `fix_network.bat`（一次性） |
| 二维码扫不出 | 格式位被覆盖成 mask 0（见坑 17）+ 模块仅 5px | 修编码器 + 放大到 260px |
| 手输 URL 能用、扫码不能 | 编码器 bug，与网络无关 | 同上 |

**仍需注意 / 未做的**：

1. **手感调参**（自动化测不了，需真人试）
   - 摇杆：`DEADZONE_ENTER 0.15` / `DEADZONE_EXIT 0.10`（迟滞）、`STICK_R_RATIO 0.28`
   - 若"转向太飘"，先调 `DEADZONE_ENTER`，再考虑给摇杆加平方曲线
   - `INPUT_DELAY` 现在是 `4` tick（≈67ms），**手机场景建议提到 6–8**（100–133ms）

2. **防息屏（已知短板，未验证）**
   - `navigator.wakeLock` 在 `http://` 下不可用（需要安全上下文）
   - 当前只做了轻量降级（呼吸动画），**没有真正的防息屏**
   - 若实测会黑屏：引入 NoSleep 方案（循环播放极小静音 webm）
   - 这是目前手机方案**最可能影响体验的缺口**

3. **手机反复重连**（历史日志里出现过 `连接关闭` / `超时断开` 交替）
   - 真实使用中若出现"玩一会儿掉线"，优先查：手机是否切后台/息屏、
     WiFi 是否有 AP 隔离、2.4GHz 拥塞
   - 页面已有指数退避重连（`scheduleRetry`），掉线能自动恢复

4. **多机压力**：4 台手机同 AP 时，2.4GHz 会明显拥塞；能上 5GHz 就上。

### 3.2 其他未做的事情

- **音效**：完全没有（开火/命中/爆炸），性价比最高的下一步
- **手感打磨**：炮塔独立转向、命中顿帧、屏幕震动（`arena_view.add_shake()` 已预留但未接入）
- **公网支持**：现在是严格重放，无回滚，公网会有明显延迟
- **主机迁移**：主机掉线 = 游戏结束
- **导出**：未做导出配置。⚠️ 注意 `phone/index.html` 需要加进「导出 → 资源 → 非资源文件过滤器」的 `*.html`，否则编辑器能跑、导出后 404

**目标**：手机浏览器打开 `http://<PC-IP>:8080`，用虚拟摇杆控制坦克，走 WiFi 回传输入。

**当前状态：已实现，且真机验证通过**（扫码 → 打开页面 → 摇杆控制坦克）。
以下设计说明保留，用于解释实现决策。

设计已经讨论定稿，要点如下（详见对话记录，关键决策已固化在此）：

#### 架构定性（最重要）

> **手机是"输入设备"，不是"游戏客户端"。**

- 手机**不进 `net.gd`**、不跑 sim、不参与 tick 对齐
- 手机只产生 `{fwd, turn, fire}` 并送到主机
- 主机把它当"一个本地手柄"，直接进 `sim.push_input()`
- **pid 用 1001–1004**，与 ENet 的随机 32 位 unique id 隔离
- **推论：手机方案零确定性风险**，断线只是"该 pid 没输入"，现有垫空帧逻辑天然兜住

#### 模块划分

```
scripts/phone/
├─ http_server.gd    静态页面服务（只读 res://phone/index.html）
├─ ws_server.gd      WebSocket 接入 + 每手柄状态表
└─ phone_hub.gd      对外只暴露 poll(每帧) / get_input(pid)
phone/index.html     单文件，内联 CSS/JS，目标 <20KB
```

`main.gd` 主机分支追加：

```gdscript
sim.push_input(net.local_id, lead, _local_input())          # 键盘玩家
for pid in phone_hub.active_pids():                          # 手机玩家
    sim.push_input(pid, lead, phone_hub.get_input(pid))
```

#### 端口

- **HTTP 页面 `8080`，WebSocket `8081`**，两个端口
- 必须绑 `0.0.0.0`（绑 127.0.0.1 手机连不上）
- 不合并单端口的原因：`WebSocketPeer.accept_stream()` 会自己读握手，而 `StreamPeerTCP` 没有 peek，**没法先判断再分发**。单端口需要手写 WS 握手 + 帧解析（约 300 行），v1 不值得

#### 协议（JSON 文本帧，v1）

| 方向 | 类型 | 内容 |
|---|---|---|
| C→S | `hello` | `{"t":"hello","token":"...","ver":1}` |
| S→C | `welcome` | `{"t":"welcome","pid":1001,"slot":0,"name":"P1","color":0}` |
| S→C | `busy` | 房满 / 对局中 |
| C→S | `s` | `{"t":"s","n":1234,"ax":-72,"ay":15,"b":1,"c":3}` |
| S→C | `stat` | `{"t":"stat","rtt":4,"age":12}`，1Hz |
| 双向 | `ping`/`pong` | 测 RTT |

字段含义：`n` 序号（**只认 `n > last_n`**）、`ax/ay` 整数 `-100..100`、`b` 按钮位掩码、`c` 按键计数。

#### 三个关键设计决策（别简化掉）

1. **状态包 vs 事件包是两种语义**
   - 状态包（摇杆、按住）：最新覆盖旧值，丢了无所谓，**30Hz 固定发送**（不管有没有变化）
   - 事件包（冲刺、确认）：必须可靠，用**累加计数**而不是布尔位
   - 原因：手机 30Hz、主机 60Hz，**一次 20ms 快速点击可能落在两个包之间**。计数法天然免疫，还不需要可靠通道
   - 例外：坦克的 `fire` 是电平语义（按住连发），**不需要计数**

2. **输入分辨率可以提高到 ±100**
   - 确定性只要求"主机发给所有人的是同一个整数"，不要求整数是 `-1/0/1`
   - 主机做 `float(v)/100.0` 再进 `sim` 的量化函数即可，**逐位一致，确定性完全保住**
   - 这一步能解锁模拟量转向（车球类玩法变得可行）

3. **`INPUT_DELAY` 要调大**
   - 现在是 `4` tick（≈67ms），面对 WiFi + 浏览器应提到 **6–8 tick（100–133ms）**
   - 这是选手机方案的真实代价，也是为什么它天然指向"不吃反应速度"的玩法

#### 页面实现要点

- `<meta viewport>` 带 `user-scalable=no, viewport-fit=cover`
- CSS 必须：`touch-action:none` + `overscroll-behavior:none` + `user-select:none`
- **指针事件按 `pointerId` 追踪**（`Map<pointerId, button>`），三个事件都要处理：`pointerdown` / `pointerup` / **`pointercancel`**
- `visibilitychange` 切后台时**必须清空 held**，否则"手指松了坦克还在开"
- **动态原点摇杆**：手指落点即基点，半径 `R = min(w,h)*0.28`
- 死区 **0.12，且必须带迟滞**（进 0.15 / 出 0.10），否则临界点抖动刷包
- 径向死区要**重映射回 0..1**，不能只截断
- **`navigator.wakeLock` 在 `http://` 下不可用**（需要安全上下文），必须改用循环静音视频（NoSleep.js 思路，约 1KB base64 内联）
- 屏幕必须显示：自己的 pid/颜色、**RTT + 信号条**、连接状态

#### 槽位与重连

- token：首次访问生成 UUID，存 `localStorage`，同时放 URL `?t=xxx`（换浏览器也能认回）
- 服务器维护 `token → slot`，槽位固定 4 个取最小空闲
- **同 token 重复连接要踢掉旧连接**（页面刷新会产生这个，不处理就有幽灵手柄）
- 超时三级：
  - **>200ms 无包** → 该手柄输入**归零**（不能保持"一直前进"，坦克会跑飞）
  - **>3s** → 断开、槽位置空
  - **>60s** → 才真正释放 token
- 后两级分开很重要：手机锁屏一秒就回来，不该丢槽位

#### 主机侧每帧

```gdscript
func poll(delta):
    _accept_new()                      # TCPServer.is_connection_available() → accept_stream()
    for pad in pads.values():
        pad.ws.poll()                  # 必须每帧调，忘了就是"连上了但不说话"
        match pad.ws.get_ready_state():
            WebSocketPeer.STATE_OPEN:
                while pad.ws.get_available_packet_count() > 0:
                    _on_packet(pad, pad.ws.get_packet().get_string_from_utf8())
            WebSocketPeer.STATE_CLOSED:
                _drop(pad)
```

两条防线：**单包上限 512 字节**、**每连接限速 120 包/秒**。

#### HTTP 服务（手写，约 50 行）

- 读到 `\r\n\r\n` 为止，上限 8KB
- **只返回 `res://phone/index.html` 一个文件**，不做目录映射（防路径穿越）
- 必须带 `Content-Length` 和 `Content-Type: text/html; charset=utf-8`
- `Connection: close`，发完就关；`/favicon.ico` 返回 204

#### 建议的实施顺序（每步独立可验证）

| 步 | 做什么 | 过不去的含义 |
|---|---|---|
| 1 | 起 8080，手机打开看到 "hello" | 网络/防火墙问题，**先解决再写别的** |
| 2 | 起 8081，手机连上，主机打印 pid | `accept_stream` 用法有误 |
| 3 | 加摇杆，主机打印 `ax/ay` | 指针事件或死区数学 |
| 4 | 加 ping/pong 看 RTT | 应 <5ms；>30ms 是 WiFi 或包太大 |
| 5 | 4 台手机同时连 | 槽位 / 踢旧连接逻辑 |
| 6 | **接进现有坦克 sim** | 过了这步就有真的手机手柄坦克 |

> **第 1 步过不去，后面全是空谈。** AP 隔离、防火墙、绑地址这三个问题会在这一步全部暴露。

### 3.2 其他未做的事情

- **音效**：完全没有（开火/命中/爆炸），性价比最高的下一步
- **手感打磨**：炮塔独立转向、命中顿帧、屏幕震动（`arena_view.add_shake()` 已预留但未接入）
- **公网支持**：现在是严格重放，无回滚，公网会有明显延迟
- **主机迁移**：主机掉线 = 游戏结束
- **导出**：未做导出配置。注意 `phone/*.html` 需要加进非资源文件过滤器
- **git**：未初始化

---

## 4. 关键约束（改动前必读）

### 4.1 不能破坏的不变量

1. **`sim.gd` 必须是纯逻辑**：不能 `get_node`、不能 `Input`、不能 `rng.randf()` 无种子
2. **所有浮点必须经 `_q()` 量化**：否则跨 CPU 会产生位级差异并累积成分叉
3. **`RandomNumberGenerator` 必须显式 seed**：地图生成靠它，种子由主机下发
4. **主机顺序**：`取输入快照 → step → 广播快照`，顺序错了客户端错一帧
5. **tick 包必须 `reliable`**：改回 `unreliable` 会因丢包永久分叉
6. **`arena_view.gd` 只读 sim**：任何写 sim 的行为都会破坏同步

### 4.2 架构分界线：完美信息

当前架构是**完美信息**的（所有端跑同一份 sim，都知道全部状态）。

| 类型 | 是否可做 | 说明 |
|---|---|---|
| 视野迷雾 | ✅ 零成本 | 纯渲染层过滤 |
| 雷达 / 扫描 / 延迟地图 | ✅ 零成本 | 同上 |
| **手牌 / 身份 / 隐藏道具** | ❌ 需重写 | 要改成主机按客户端裁剪状态 |

**手机方案会改变这一点**：手机是私人屏幕，所以"大屏共享世界 + 手机私有信息"（Jackbox 架构）是可行的方向，但那需要额外的状态裁剪逻辑，属于新架构。

---

## 5. 踩过的坑（血泪史，别再踩）

这几条都是**测试真抓出来的**，不是推理出来的。

### 坑 1：tick 包用 `unreliable_ordered` 导致永久分叉

`lan-2p` 立刻报 `GAP` 且两端 hash 不同。**锁步对丢包零容忍**——少一个 tick 的输入，两端状态就永久分叉。
改成 `reliable` 后消失。LAN 上每 tick 包只有几十字节，60 包/秒 ≈ 2KB/s，完全负担得起。

### 坑 2：L 形掩体是镜像而不是旋转

`map-sanity` 报"找不到 180° 对称块"。用镜像生成四角，玩家会出生在"吃亏"的那一半地图。
**中心对称必须是 180° 旋转**（`Rect2(cx*2 - x - w, cy*2 - y - h, w, h)`），不是 x/y 分别镜像。

### 坑 3：四角 L 形的横竖两臂重叠

同一个测试报 `walls overlap`。重叠区会产生穿模缝隙，坦克能钻进去。
竖臂要**从横臂下方开始**（`y + THICK`），长度 `ARM - THICK`。

### 坑 4：中途加入的客户端卡死

客户端收到"对局进行中"后自作主张断开连接 → 主机把它踢出名单 → **剩下的人也永远等不到开局**。
改法：**保持连接，只回大厅等待**，这样下一局能直接带上。

### 坑 5：测试自身竞态导致假失败

`live-3p` 一度报失败，实际是三端停在 1501/1502/1503 不同 tick 上比较（`state_hash` 含 tick）。
为此外给 `main.gd` 加了 `freeze_at_tick` 钩子，测试在开局就设好冻结点。

> **教训**：主循环会在一帧内批量消化多个 tick，所以冻结点必须**提前设置**，不能等快到时再设。

### 坑 6：`--script` 只接受 `SceneTree` / `MainLoop` 子类

把 `extends Node` 的实现直接传给 `--script` 会报
`Can't load the script ... as it doesn't inherit from SceneTree or MainLoop`。
正确做法是写一个 `extends SceneTree` 的薄入口，把 Node 实现挂到 `root` 下。

### 坑 7：用 PowerShell `Set-Content` 改 `.gd` 文件会把中文注释弄成乱码

实测发生了，文件直接变成非法 UTF-8 读不了。
**改代码用 `edit` / `write` / `apply_patch` 工具，不要用 PowerShell 重定向写文件。**

### 坑 8：headless 无第二个玩家时会无限等待

`net_test_main.gd` 的主机会一直等 `players.size() >= min_players`。已在 `net_runner_node.gd`
加了 `TIMEOUT_SECONDS = 60` 兜底。**新写测试脚本记得也加超时。**

### 坑 9：`StreamPeerTCP` 连接未成立时 `put_data` 会静默丢数据

实测：`connect_to_host()` 之后**立刻** `put_data()`，客户端 status 显示已连接，但服务端
`get_available_bytes()` 永远是 0。必须等到 `get_status() == STATUS_CONNECTED` 再写。
写了 7 轮才定位到——这个 bug 的表现是"HTTP 返回 0 字节"，极像服务端逻辑错误。

### 坑 10：写完响应立刻 `disconnect_from_host()` 会丢掉未刷出的数据

HTTP 服务回包后立即断开，客户端收到 0 字节。要**让连接活到客户端自己关**或加 linger
（`http_server.gd` 里是 `DONE_LINGER_MS = 800`）。
同理，WebSocket 回 `busy` 后立刻 `close()` 会导致客户端收不到那条消息。

### 坑 11：`WebSocketPeer` 不 `poll()` 就读不到包

数据到达本地缓冲后，不调用 `poll()` 不会出现在 `get_available_packet_count()` 里。
测试里读消息前必须先 poll，否则永远读到 0 条。

### 坑 12：`.ps1` 脚本必须是纯 ASCII

PowerShell 5.1 用系统 ANSI 代码页读 `.ps1`。实测：脚本里的中文注释被读成乱码后，
**`#` 注释行把下一行代码吞掉了**，报错指向一个完全无关的 `}`。
`run_all_tests.ps1` 现在强制 ASCII-only，别往里加中文。

### 坑 13：GDScript 里 `{..., "n": _seq++}` 不是合法表达式

字典字面量里不能做自增。要拆成两步：先构造字典，再 `_seq += 1`。

### 坑 14：多进程测试会因端口/句柄未释放而偶发失败

上一场景的 Godot 进程刚退出，下一场景的客户端就连不上。
`run_all_tests.ps1` 的 `Run-ScenarioRetry` 会重试一次（换端口）——
真分叉重试必然还失败，所以不会掩盖真问题。

### 坑 15：GDScript 没有 `//` 整除运算符

写 `int(x) // 8` 会报 `Expected expression after "/" operator`。
必须用 `int(x / 8)`。

### 坑 16：中文注释被压成乱码后会**吞掉下一行代码**，且报错行号是假的

`qr.gd` 里我写了两行 `## 测试用：...` 中文注释，文件经 PowerShell 处理后被写成
单行乱码，结果注释行把紧跟其后的 `func toMatrix()` 吃进了注释里，
Godot 报的却是 300 行开外的 `//` 运算符错误 —— **完全误导**。

排查手段（有效）：
```powershell
$lines = (Get-Content file.gd) ; for(...) { if ($lines[$i] -match '[^\x00-\x7F]') { ... } }
```
一旦确认文件是纯 ASCII，GitHub 报的行号才有意义。

**结论：核心算法文件（`qr.gd`）的注释一律用英文**，避免 PowerShell 往返时被破坏。

### 坑 17（最深刻的一条）：自写解码器验证自写编码器，两边错得一样就发现不了

二维码在手机上**扫不出来**，而自动化测试 13/13 全绿。

根因：`qr.gd` 的 `_build()` 里
```gdscript
_apply_best_mask()     # 选中 mask=5 并写入 mask=5 的格式信息
_draw_format_bits()    # ← 又把格式信息强行覆盖成 mask=0
```
数据用 mask 5 加掩码，格式位却声称是 mask 0。

**为什么测试没抓到**：我的解码器是「暴力试 8 种掩码，谁能通过 RS 校验就用谁」。
真实扫描器必须**先读格式信息**才知道用哪个掩码。暴力法绕过了唯一能暴露问题的那一步。

**教训（可直接推广）**：
- 验证「编码→解码」往返时，解码器**必须走和真实消费者相同的路径**，尤其是那些
  "先读元信息、再按元信息处理"的环节。暴力搜索会把你自己的 bug 一并兜住。
- 能扫出第三方生成码、却扫不出自己的码 —— 这是「我的编码器有 bug」的强信号，
  不要往拍摄条件上找理由。

**修复与加固**：
- 修掉覆盖格式位的调用
- 新增 `tests/qr_strict_decode.py`：**只从格式位取掩码，禁止暴力**，接入测试套件
- 修复前该测试 5 个用例全 FAIL，修复后全 PASS

### 坑 18：测试通过 ≠ 屏幕能扫（物理尺寸盲区）

二维码代码全对，但渲染只有 168px，25 模块塞进 33 格（含静区）→ **每模块仅 5px**。
手机拍屏幕需要 ≥8px 才稳。

新增 `tests/qr_size_test.gd`：从真实截图裁出二维码，数字节像素宽，<8px 直接判失败。
`qr_view.gd` 也加了 `min_module_px = 8` 约束，防止以后改布局又缩回去。

---

## 6. 快速恢复上下文（冷启动清单）

接手的模型请按顺序做这几件事：

1. `cd D:\GameDev2`，读 `README.md`（设计说明）+ 本文档
2. 确认 Godot 存在：`Test-Path 'D:\Godot\Godot_v4.7.2-stable_win64_console.exe'`
3. 跑一次全量测试确认基线：
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File tests\run_all_tests.ps1
   ```
   期望 `ALL SCENARIOS PASSED`（9/9，约 5-8 分钟）
4. 看一眼运行时画面（可选）：
   ```powershell
   & 'D:\Godot\Godot_v4.7.2-stable_win64_console.exe' --path D:\GameDev2 --script res://tests/shot_main.gd -- D:/GameDev2/shots
   ```
   会生成 `shots/01_lobby.png`、`02_arena.png`、`03_action.png`
5. 确认要做的事：**当前待办是 §3.1 手机手柄真机验证**（代码已完成，缺真机确认）
6. 仓库已在 `https://github.com/rileyhe0523/DevProject2`（分支 `main`）

---

## 7. 文件清单（截至本文档）

| 文件 | 行数（实测） | 作用 | 状态 |
|---|---|---|---|
| `project.godot` | - | 项目配置、输入映射、端口 | 稳定 |
| `scenes/Main.tscn` | - | 唯一场景（Control 根） | 稳定 |
| `scripts/sim.gd` | 511 | **确定性模拟（核心）** | 稳定，勿轻改 |
| `scripts/net.gd` | 286 | ENet 联机层 | 稳定 |
| `scripts/main.gd` | 619 | 大厅 UI + 主循环 + 手机/二维码接入 | 稳定（含测试钩子） |
| `scripts/arena_view.gd` | 211 | 渲染层 | 可自由改 |
| `scripts/qr.gd` | 583 | **自研 QR 编码器**（字节模式，M/L，v1-10） | 已完成，待真机扫 |
| `scripts/qr_view.gd` | 69 | 二维码渲染控件（静区+整数缩放） | 已完成，待真机扫 |
| `scripts/phone/phone_hub.gd` | 119 | 手机手柄总入口 | 已完成，待真机 |
| `scripts/phone/http_server.gd` | 183 | 8080 静态页面服务 | 已完成，待真机 |
| `scripts/phone/ws_server.gd` | 353 | 8081 WebSocket + 槽位管理 | 已完成，待真机 |
| `phone/index.html` | 484 | 手机页面（摇杆/开火/信号条） | 已完成，待真机 |
| `tests/test_sim.gd` | 136 | 逻辑确定性测试 | 稳定 |
| `tests/test_maps.gd` | 73 | 200 种子地图检查 | 稳定 |
| `tests/test_qr.gd` | 228 | QR 结构/格式/版本/掩码 + 导出 ECC 块 | 稳定 |
| `tests/rs_reference.py` | 114 | 独立 GF(256) RS 验证（根求值判据） | 稳定 |
| `tests/qr_decode_reference.py` | 307 | 独立 QR 解码器（矩阵往返） | 稳定 |
| `tests/qr_screenshot_decode.py` | 104 | 从真实渲染像素解码 | 稳定 |
| `tests/qr_screenshot_export.gd` | 69 | 截屏导出 0/1 网格（Node） | 稳定 |
| `tests/qr_screenshot_main.gd` | 10 | 上述入口（SceneTree） | 稳定 |
| `tests/net_test_main.gd` | 15 | headless 联机入口（SceneTree） | 稳定 |
| `tests/net_runner_node.gd` | 145 | headless 联机 Bot（Node） | 稳定 |
| `tests/live_main.gd` | 13 | 真实场景入口（SceneTree） | 稳定 |
| `tests/live_runner_node.gd` | 118 | 真实场景 Bot（Node） | 稳定 |
| `tests/phone_test_main.gd` | 10 | 手机链路入口（SceneTree） | 稳定 |
| `tests/phone_test.gd` | 356 | 手机链路测试（Node） | 稳定 |
| `tests/phone_e2e_main.gd` | 10 | 手机端到端入口（SceneTree） | 稳定 |
| `tests/phone_e2e.gd` | 133 | 手机端到端（Node） | 稳定 |
| `tests/qr_strict_decode.py` | 300 | **扫描器级解码**（只认格式位，禁止暴力） | 稳定 |
| `tests/qr_size_test.gd` | 78 | 从截图量模块像素，<8px 判失败 | 稳定 |
| `tests/serve_main.gd` / `serve_node.gd` | 43 | 单独起手机服务，供浏览器手工验证 | 工具 |
| `tests/demo_flow_main.gd` / `demo_flow_node.gd` | 100 | 全流程演示 + 逐步截图 | 工具 |
| `tests/shot_main.gd` | 10 | 截图入口（SceneTree） | 稳定 |
| `tests/shot_node.gd` | 36 | 截图实现（Node） | 稳定 |
| `tests/run_all_tests.ps1` | 180 | 测试总入口（ASCII-only） | 稳定 |
| `run_game.bat` | - | **双击启动游戏** | 稳定 |
| `run_game_debug.bat` | - | 带控制台启动（看日志） | 稳定 |
| `fix_network.bat` | - | **一键修网络**（UAC 自提权） | 稳定 |
| `scripts/net_diag.gd` | 140 | 网络/防火墙自检 + 自动修复 | 稳定 |
| `README.md` | - | 玩家向说明 + 设计思路 | 稳定 |
