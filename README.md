# dsh-qq-channel

把「QQ ⇄ 这台电脑上的 DeepSeek Harness」这条链路做成一个 DSH 插件：手机上发一句，桌面上
的 agent 收到并干活，干完把结果发回 QQ。

它同时把这条链路踩过的三个坑写进了运行时行为里：

1. **QQ 消息的优先级**——注入要抢前台、要能重试；DSH 窗口被收进托盘要能自己恢复。
2. **来源判断**——这一轮是 QQ 发来的，就不能弹选项框；弹了会把输入框占住，后面的 QQ
   消息就注入不进来（远程办公时表现就是「卡死」）。桌面客户端直发的轮次照常可以弹。
3. **前台被抢 / 窗口没了**——点之前先确认真正的前台窗口是谁，别把点击落到别人窗口上；
   页面或对话框关了要重新确认，而不是按旧坐标继续点。

## 装进 DSH

需要先有一个能收发消息的 NapCat（OneBot v11 HTTP，默认 `127.0.0.1:3000`）。

```bash
dsh plugin add dsh-qq-channel        # 或 pnpm add 到 profile 后加进 dsh.profile.bundles
```

装好后重启 DSH。插件会在 profile 里插入一个 `qq-channel` 条目，注册下面这些工具。

没用 npm 的，直接在 profile 的 `node_modules` 里放一个指向本目录的 junction，然后在
`cordis.patch.yml` 里插入：

```yaml
- insert:
    - id: qq-channel
      name: dsh-qq-channel
      config: {}
```

## 配置

复制 `scripts/qq-channel.config.example.json` 成插件根目录下的 `qq-channel.config.json`
再改。所有字段都有默认值，指向作者这台机器，换机器一定要改：

| 字段 | 含义 |
|---|---|
| `botUin` | 机器人 QQ 号 |
| `masterUin` | 只接受这个号发来的私聊 |
| `napcatConfig` | NapCat 的 `onebot11_<uin>.json`，从这里读 HTTP token |
| `onebotBase` | OneBot HTTP 地址，默认 `http://127.0.0.1:3000` |
| `mailTo` | `qq_notify` 的收件人 |
| `dshProcess` | DSH 的进程名，给前台/窗口检查用 |

## 工具

| 工具 | 作用 |
|---|---|
| `qq_channel_status` | OneBot 通不通、机器人登录状态、watcher 进程、注入游标 |
| `qq_send_text` | 给 master 发一条 QQ 私聊 |
| `qq_notify` | QQ + 邮件（配了 `scripts/mail.config.json` 才发邮件） |
| `qq_source` | 这一轮消息从哪来：`qq` / `desktop` |
| `desktop_state` | 真前台窗口、DSH 窗口是否可见、DWM 是否隐藏，给一个 verdict |
| `dsh_window_show` | 把 DSH 从托盘/后台恢复到前台，没有窗口就启动一次 |

`ask_user_question` 有一个 **tool guard**：来源是 QQ 的轮次直接拒绝，并在错误里告诉模型
改成在正文里问、给出默认方案。这就是「条件判断」的落地方式——不是靠模型自觉。

来源怎么判：取本会话**当前回合的第一条 user 消息**（`turn/start` 之后的第一条），看它是否含
`【QQ <号> 发来】`。用「行首匹配」而不是「开头匹配」，因为记忆插件会在消息前面插一段
`可能相关的记忆…`，真正的 QQ 文本不在第一行。这样不会被记忆注入带偏。

## 注入器

`scripts/qq-watch.ps1` 是链路的另一半：轮询 NapCat、把新消息组装成
`【QQ <号> 发来】<内容>`、抢前台、粘进 DSH 输入框、回车。后台常驻：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File scripts\qq-watch.ps1
```

它做了三件与优先级有关的事：

- **单实例锁**：两个 watcher 共用游标会互相清掉对方刚粘贴的内容。
- **失败不推进游标**：注入失败就下一拍重试同一条，消息不会被吞掉。
- **分层抢前台**：先 `SetForegroundWindow`；不行就把已知会抢前台的窗口（v2rayN 等）最小化；
  再不行就真点一下标题栏。抢不到就不粘贴——宁可等，也不把内容打进别人的窗口。

## 为什么前台要单独判

`GetForegroundWindow()` 会返回隐藏窗口（比如联想服务进程的 0 面积消息窗）。直接拿它当
「前台被抢」会天天误报。`scripts/foreground.ps1` 的真前台判据是四条同时成立：

可见 + 非最小化 + 未被 `DwmGetWindowAttribute(DWMWA_CLOAKED)` 标记 + 面积 > 0。

不成立时给 `no-real-foreground`，此时不要据此判断有没有被抢，先截图确认。

## 已知限制

- 注入靠模拟键鼠，DSH 窗口被别的全屏应用压住时可能抢不到前台；watcher 会重试并记日志。
- PowerShell 脚本里的路径默认是作者机器的，换机器按上面的配置表改。
- `desktop_state` 是「检查工具」不是「自动纠偏」：它报告事实，由 agent 决定下一步。

## 许可

MIT，见 [LICENSE](LICENSE)。
