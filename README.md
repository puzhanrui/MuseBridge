# Muse（MuseBridge）

自建 iOS 原生聊天 App，经自建中继（VPS）与 Muse 对话。TrollStore（巨魔）免签 IPA，最低 iOS 15.0，仅 iPhone 竖屏，Bundle ID `com.dong.musebridge`，桌面显示名「Muse」。

## 用途

官方 Muse App 在 iOS 15.3.1 上装不了，这个 App 是替代入口：在手机上发消息给 Muse，Muse 处理后把回复和进度发回来。界面是深色毛玻璃粉橙风格。

限制（第一版）：

- 没有真推送：打开 App 时拉取新消息；Muse 的主动消息也要打开 App 才能看到。
- 回复是整段到达，不是逐字流式；处理中会显示进度条。
- 确认卡等审批仍需回网页处理。
- 支持文字、图片和文件双向收发（附件上限 20MB）：点输入栏左侧 ＋ 选择照片或文件发送，收到的图片点按全屏查看，文件点按预览。语音暂不支持。

## 架构

```
iPhone App（本仓库） ⇄ HTTPS ⇄ VPS 中继 ⇄ Muse 侧 worker 轮询
```

- App 启动拉历史消息，之后长轮询（25 秒）取新消息和状态变化，失败自动退避重连。
- 发送带 `client_id`（UUID）幂等，乐观上屏，服务端返回后合并去重。
- 打开 App 和回前台时发心跳，唤醒 Muse 侧守候。
- 最近消息缓存在本机，冷启动先显示缓存。
- 中继地址默认 `https://logs.susu888.us.ci/relay`，可在配对页或设置里修改。

## 配对方法

1. 首次打开 App，配对页会显示一个 6 位配对码（10 分钟有效）。
2. 把这个码告诉 Muse 批准（在主聊天或已连接的渠道里说）。
3. 批准后 App 自动进入聊天页，设备令牌存入手机钥匙串，之后不用再配对。
4. 配对码过期点「重新获取配对码」即可。设置里可以解除配对（清令牌和本地缓存）。

## 安装（巨魔）

1. 到本仓库 Releases 下载最新 `MuseBridge.ipa`。
2. 用 TrollStore 打开安装（覆盖安装保留数据；解绑前数据都在）。
3. 要求 iOS 15.0 或更高。

## 安全说明

- 仓库里没有任何令牌、个人链接或密钥；默认中继地址是公开域名。
- 设备令牌只存在手机钥匙串，中继侧只存哈希；管理令牌不在 App 和仓库里。
- 中继地址可改成 http 是为了自建中继临时调试，日常请用 https 地址。

## 构建

GitHub Actions 自动打包：push 到 `main` 后用 XcodeGen 生成工程、未签名 archive、打成 IPA 并发布 Release（TAG 为 `v<MARKETING_VERSION>`，从 `project.yml` 提取，如 `v1.0.3`）。App 图标以 base64 文本（`Resources/icon-1024.png.b64`）随仓库走，CI 里还原成 PNG。
