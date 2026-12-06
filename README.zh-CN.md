# Hedy

[English](README.md) | 简体中文

Hedy 让你在 iPhone 上使用家中网关里的 SIM 卡拨打和接听电话、收发短信。网关可以是任何带 PBX 的 LTE/5G 路由器。使用体验与内建的“电话”和“信息” App 一致：系统通话界面，App 关闭时也能接听来电，短信通知可直接回复。

**试用：**通过 [TestFlight](https://testflight.apple.com/join/uY7RxqTc) 加入测试。使用前需要在家中部署网关，参阅[部署](#部署)。

```mermaid
flowchart LR
    app["iPhone<br/>Hedy"]
    gw["hedy-gateway"]
    pbx["PBX"]
    sim["SIM"]
    apns["APNs"]

    subgraph cf["Cloudflare"]
        relay["hedy-relay（Worker）<br/>WebSocket 中继、推送、TURN 凭证"]
        turn["TURN"]
    end

    app <-->|"在家 / VPN<br/>控制：TCP，媒体：UDP"| gw
    app <-.->|"控制：WebSocket"| relay
    relay <-.->|"WebSocket"| gw
    app <-.->|"媒体"| turn
    turn <-.->|"媒体"| gw
    gw <-->|"SIP / RTP"| pbx
    pbx --- sim
    relay -->|"推送"| apns
    apns -->|"VoIP / 通知"| app
```

实线：在家或通过 VPN 连接。虚线：在其他任何地方。

| 目录 | 内容 |
|---|---|
| `docs/privacy.md` | App 以及开发者运行的推送和中继服务的隐私政策 |
| `docs/protocol.md` | 协议：配对、加密控制通道、媒体、路径选择、TURN、中继、推送 |
| `gateway/` | `hedy-gateway`（C）：面向 PBX 的 SIP 用户代理、Opus ⇄ PCMU 媒体桥接、控制服务器、推送和 TURN 客户端。可为主机和 OpenWrt 构建 |
| `ios/` | iPhone App（SwiftUI、LiveCommunicationKit、PushKit）、通知服务扩展，以及 `HedyKit`（共享的协议代码和 Mac 测试工具 `hedy-cli`） |
| `worker/` | `hedy-relay`（Cloudflare Worker + Durable Object） |

Hedy 不依赖特定的路由器：任何能添加 SIP 账户的 PBX 都可以使用。

## 连接路径

* **在家：** App 直接连接网关（控制走 TCP，媒体走 UDP）。
* **通过 VPN（WireGuard 等）：** 只要能访问网关的地址，就和在家一样。把该地址写入 `direct=`，App 就会尝试这条路径。
* **在其他任何地方：** 控制走中继的 WebSocket，媒体走 Cloudflare TURN。两端都各自分配中继地址，因此都不需要公网地址。

App 会尝试所有路径，保留往返时间最短的一条，并在当前路径失效时自动切换。

## 部署

* **网关和中继：** 参阅 `docs/self-hosting.md`。可配合已发布的 App 使用（目前通过 TestFlight，之后上架 App Store），推送服务由 App 的开发者运行。
* **用你自己的 Apple 开发者账户构建 App：** 参阅 `docs/self-hosting.md` 中的“Building the app yourself”。此时推送服务由你在自己的中继上运行。

以下是已发布 App 自身的部署步骤，供开发者参考：

1. 中继：`cd worker && npm ci && npx wrangler deploy --domain hedy.meikenn.com`（已发布 App 的中继和推送服务。每次部署都要带上 `--domain` 以保留自定义域名；`workers_dev` 保留旧地址，供之前配对的设备使用）。需要设置的密钥：
   * 推送：`APNS_KEY`（.p8 文件的内容）、`APNS_KEY_ID`、`APNS_TEAM_ID`；
   * 在外时的媒体：`TURN_KEY_ID`、`TURN_KEY_TOKEN`（Cloudflare Realtime TURN 密钥）。
2. 网关：构建（参阅 `gateway/README.md`），在 PBX 上为它创建一个 SIP 账户，写好 `/etc/hedy/gateway.conf`，然后启动服务。
3. iPhone：`cd ios && xcodegen generate`，然后构建并运行。用 `hedy-gateway pair --name "iPhone"` 配对：用“相机” App 扫描二维码，或在 Hedy 中粘贴链接。

## 许可证

Hedy 采用 [Apache License 2.0](LICENSE) 授权。如果你发布修改后的版本，请使用其他名称和图标，以便用户与原版 Hedy 区分。
