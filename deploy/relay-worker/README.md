# 璐线（LuXian）免费零服务器外网穿透中继（Cloudflare Workers）

只需 **1 分钟、0 元费用** 部署你自己的私有信令中继（Cloudflare 免费版每天 10 万次请求）：
- **只转发加密握手信令**（Ed25519 端到端验签），**不经手视频画面、不存任何账号或密码**。
- 手机和电脑在家里同 Wi-Fi 时自动走 **局域网直连（零延迟 32Mbps）**；
- 手机在外面用 **5G 流量 / 外部 Wi-Fi** 时自动切换 **中继信令 + WebRTC STUN/TURN 穿透** 连回电脑！

## 一键部署步骤（免费）

1. 注册/登录 https://dash.cloudflare.com （免费账号即可）。
2. 在本目录运行：
   ```bash
   npx wrangler login
   npx wrangler deploy
   ```
3. 部署后会得到一个你专属的 HTTPS 地址，例如：
   `https://luxian-relay.<你的子域名>.workers.dev`
4. 把这个地址填进电脑端 **璐线 → 外网穿透中继地址** 并开启开关，手机端扫码一次后就会自动记住——以后出门切 5G 点一下电脑卡片即可直接连回家！

> 💡 如遇到极严格的公司/校园对称型 NAT 导致 P2P 打洞失败，可在设置里顺手填一个免费 TURN 服务器（如 Cloudflare Calls TURN / Metered Open Relay）做兜底。
