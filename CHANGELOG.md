# 更新日志

## v1.0.0（2026-12-16）首个版本

### 可视化面板
- 桌面新增可拖拽悬浮球「知遥」，轻触打开控制面板
- 面板分为 **功能 / 自检 / 更新 / 关于** 四个页面，深色毛玻璃风格，纯代码 Auto Layout
- 所有开关即时生效，无需重启 App

### 会员功能（本地伪装）
- 通过 Swift 导出符号 Hook 强制 `TelegramCore.EnginePeer.isPremium` 返回 `true`
- 同步兜底挂钩 `AccountContextImpl.isPremium`，刷新 `isPremium` 与 `userLimits`
- 解锁客户端本地会员界面：会员徽章、高级主题、动态头像、会员贴纸/表情入口、会员档位限制
- 自动扫描 ObjC Runtime 中返回 `BOOL` 的 `isPremium*` / `hasPremium*` 方法并接管

### 无限置顶
- 解除客户端置顶数量校验，强制按会员档位放行置顶请求
- 自动拦截「置顶数量已达上限」等 Premium 付费墙弹窗
- **说明**：主列表置顶数量最终由 Telegram 服务器校验（免费 5 个 / 会员 10 个），
  超出服务器上限的置顶请求会被服务端拒绝（`PINNED_DIALOGS_TOO_MUCH`），纯客户端插件无法绕过
- **建议**：把需要常驻的聊天放进「聊天文件夹 / 归档」并置顶，官方允许每个文件夹置顶 100 个

### 付费墙拦截
- 拦截 `present` / `push` / `show` 路径上的 Premium 付费页与购买页

### 注入环境自适应
- 越狱环境：优先使用 ElleKit / Substrate 的 `MSHookFunction`
- 无 Substrate：使用内置 arm64 / arm64e 内联 Hook（仅越狱环境可写代码页时生效）
- TrollFools 注入：ObjC 层、付费墙拦截与面板照常工作
- 「自检」页可查看 Hook 引擎、符号命中情况与最近日志，并支持一键复制

### 作者信息
- 作者：知遥　GitHub：[@linjianyi1998](https://github.com/linjianyi1998)
- 适配：iOS 16.4.1 · iPhone 14 Pro（arm64 / arm64e）
