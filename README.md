# TelegramZhiYao

> Telegram iOS 本地会员增强插件 · 可视化控制面板 · 作者：**知遥**（[@linjianyi1998](https://github.com/linjianyi1998)）
> 适配：**iOS 16.4.1 · iPhone 14 Pro（arm64 / arm64e）**，最低 iOS 15.0

[![Build TelegramZhiYao](https://github.com/linjianyi1998/TelegramZhiYao/actions/workflows/build.yml/badge.svg)](https://github.com/linjianyi1998/TelegramZhiYao/actions/workflows/build.yml)

---

## 一、它能做什么

| 功能 | 说明 |
| --- | --- |
| 悬浮球 + 可视化面板 | 桌面悬浮球「知遥」，轻触打开深色毛玻璃面板：**功能 / 自检 / 更新 / 关于** 四个页面 |
| 解锁 Telegram 会员（本地） | Swift 导出符号 Hook：`EnginePeer.isPremium` → `true`，并兜底挂钩 `AccountContextImpl.isPremium`；解锁客户端本地会员界面、主题、徽章、贴纸/表情入口及会员档位限制 |
| 无限置顶（客户端层） | 解除客户端置顶数量校验，强制按会员档位放行置顶请求，并拦截「置顶上限」Premium 付费墙弹窗 |
| 拦截会员付费墙 | 自动拦截 `present` / `push` / `show` 路径上的 Premium 弹窗、宣传页与购买页 |
| 自检面板 | 显示 Hook 引擎（ElleKit / 内置内联 Hook）、Swift 符号命中情况、ObjC 接管方法、当前配置与最近日志，支持一键复制 |
| 更新日志 & 作者页 | 面板内置「更新」与「关于」页，作者信息：**知遥** / GitHub `@linjianyi1998` |

### ⚠️ 关于「无限置顶」必须知道的事实

- Telegram 主列表置顶数量上限是**服务器强制校验**的：免费账号 **5 个**，会员账号 **10 个**（Premium 官方权益是"翻倍到 10 个"，并非无限）。
- 超过服务器上限的置顶请求会被服务端拒绝，返回错误 `PINNED_DIALOGS_TOO_MUCH`，**任何纯客户端插件都无法绕过**。
- 本插件在客户端层面做了三件事：
  1. 伪装会员身份，让客户端按会员档位（10 个）放行；
  2. 移除客户端的置顶数量拦截；
  3. 拦截付费墙弹窗，避免被 Premium 广告页挡住。
- **官方允许的替代方案**：把需要常驻的聊天放进「聊天文件夹 / 归档」里置顶，每个文件夹可置顶 **100 个**，不占用主列表的 5 个名额（面板「说明」里也写了）。

---

## 二、GitHub 云端编译（无需 Mac）

推送到 `main` 分支或手动触发 `Build TelegramZhiYao` 工作流即可，CI 在 `macos-latest` 上用 `xcrun clang` 交叉编译：

- 产物：`TelegramZhiYao.dylib`（fat：**arm64 + arm64e**，arm64e 编译失败会自动降级为 arm64）
- 自动 ad-hoc 签名（`ldid`，没有则 `codesign`）
- 上传到 Actions Artifacts：`TelegramZhiYao-dylib`
- 打 `v*` 标签时自动附加到 GitHub Release

### 可选：直接产出注入好的 IPA

在 Actions 页面手动运行 `Build TelegramZhiYao`：

| 输入 | 说明 |
| --- | --- |
| `ipa_url` | 已**解密**的 Telegram `.ipa` 直链（App Store 原始加密 IPA 不能被 dyld 注入） |
| `ipa_name` | 输出文件名（默认 `Telegram_ZhiYao`） |

工作流会自动下载 dylib → `insert_dylib` 写入 `@executable_path/Frameworks/TelegramZhiYao.dylib` → 保留原 entitlements 用 `ldid` 重签 → 上传 `TelegramZhiYao-ipa` 产物。

---

## 三、安装到手机（iPhone 14 Pro · iOS 16.4.1）

### 方式 A：TrollStore + TrollFools 注入（推荐，无需越狱）

1. 从 Actions 下载 `TelegramZhiYao.dylib`（或 Release 附件）；
2. 用「文件」或隔空投送把 dylib 存到手机；
3. 打开 **TrollFools** → 选择 **Telegram** → 注入 → 选中 `TelegramZhiYao.dylib`；
4. 重新打开 Telegram，右侧出现紫色悬浮球「知遥」，轻触打开面板。

> TrollFools 注入时没有沙盒外权限，ObjC 层与付费墙拦截、面板照常工作；
> Swift 符号 Hook 需要改写代码页，在非越狱的 TrollStore 环境下通常无法写入（自检页会如实显示「未挂钩」）。

### 方式 B：越狱环境（Dopamine 2 rootless + ElleKit）

1. 将 `TelegramZhiYao.dylib` 放入 `/var/jb/Library/MobileSubstrate/DynamicLibraries/`；
2. 同目录放入过滤 plist（把 `TelegramZhiYao.plist` 改名为 `TelegramZhiYao.plist` 即可，内容已限定 `ph.telegra.Telegraph`）；
3. 或直接用 Theos：`THEOS_PACKAGE_SCHEME=rootless make package` 安装 deb；
4. 注销后打开 Telegram。越狱环境下自动优先使用 **ElleKit 的 `MSHookFunction`**，Swift 层 Hook 生效后自检页会显示「已挂钩」。

### 使用面板

- 拖动悬浮球可上下移动，松手自动吸附左右边缘；轻触打开面板。
- **功能**：总开关 / 解锁 Telegram 会员 / 无限置顶 / 拦截会员付费墙 / 详细日志。
- **自检**：查看注入环境与 Hook 状态，点「复制自检信息」可把报告发给作者排查。
- **更新**：内置版本更新日志。
- **关于**：作者知遥、GitHub、适配环境与免责声明。

日志文件：`Telegram 沙盒 tmp/zhyao_telegram.log`（同时输出到系统 NSLog，前缀 `[ZhiYao]`）。

---

## 四、技术原理

```
Sources/
├── ZYMain.m       入口（仅对 ph.telegra.Telegraph 生效）：装 Hook、挂悬浮窗
├── ZYConfig.m     NSUserDefaults(suiteName: com.zhyao.telegrampremium) 开关持久化
├── ZYLog.m        内存环形日志 + tmp 文件日志
├── ZYChangelog.m  内置更新日志
├── ZYSymbols.m    Mach-O 导出表扫描 + 函数级 Hook 引擎
├── ZYPremium.m    三层会员增强（Swift 符号 / ObjC 扫描 / 付费墙拦截）
└── ZYUI.m         悬浮球 + 面板（功能 / 自检 / 更新 / 关于）
```

### 1) Swift 导出符号 Hook（核心）

- Telegram iOS 的会员状态集中在 `TelegramCore.EnginePeer.isPremium`（`public` getter），
  `AccountContextImpl` 订阅该值后刷新 `isPremium` 与 `userLimits`（会员档位限制）。
- `ZYSymbols.m` 解析主程序 Mach-O 的 `LC_DYLD_INFO_ONLY` / `LC_DYLD_EXPORTS_TRIE` 导出表：
  先尝试 `dlsym("$s11TelegramCore10EnginePeerO9isPremiumSbvg")`，失败则按子串
  `EnginePeer` + `9isPremium` + `Sbvg` 在导出表里模糊定位 Bool getter（不依赖具体版本号）。
- 找到后用 `ZYHookFunction` 挂钩：优先 `dlsym("MSHookFunction")`（ElleKit / Substrate），
  否则使用**内置 arm64/arm64e 内联 Hook**：
  - 校验入口前 4 条指令均非 PC 相对指令（否则安全跳过）；
  - 跳板 = 原始 4 条指令 + `ldr x16,#8; br x16; .quad back`；
  - 入口改写为 `ldr x16,#8; br x16; .quad replacement`（arm64e 用 `ptrauth_sign_unauthenticated(…, ptrauth_key_asia, 0)` 签名）；
  - `vm_protect(…, VM_PROT_READ|VM_PROT_WRITE|VM_PROT_COPY)` 写代码页，`sys_icache_invalidate` 刷指令缓存。
- 替换函数每次调用时读取开关：开启 → 直接返回 `true`；关闭 → 经跳板调用原函数。

### 2) ObjC Runtime 扫描

- 枚举主程序镜像内的所有 ObjC 类，凡是返回 `BOOL`、无参数、选择器以 `isPremium` / `hasPremium` 开头的实例方法，
  统一用 `imp_implementationWithBlock` 接管；开关关闭时透传原 IMP。

### 3) 付费墙拦截

- 替换 `-[UIViewController presentViewController:animated:completion:]`、
  `-[UIViewController showViewController:sender:]`、`-[UINavigationController pushViewController:animated:]`；
- 当目标控制器类名含 `Premium` / `Paywall` 或标题含 `premium` 时直接拦截并记录日志。

---

## 五、常见问题

**Q：打开后自检页显示「Swift 会员 Hook：未挂钩」？**
A：看自检页「注入环境」：若 `MSHookFunction 不可用` 且 `__TEXT 可写探测：失败`，说明当前注入环境（未越狱的 TrollFools 注入）不允许改写主程序代码页，此时 Swift 层 Hook 无法安装，ObjC 层、付费墙拦截与面板照常工作；若导出表里查不到 `EnginePeer` / `isPremium` 符号，把「复制自检信息」的内容发到 Issues，我按实际导出符号适配（v1.0.1 已修复导出表遍历算法，可正确列出符号总数与命中项）。

**Q：更新日志里的「v1.0.2 协议见证表定位」是什么？**
A：实测 App Store 版 Telegram 13.2 主程序**导出表已剥离**（导出符号总数只有 1 个），靠符号名找不到任何 Swift 函数；但 v1.0.1 探测显示 TrollStore/TrollFools 环境可写 `__TEXT`。因此 v1.0.2 改为解析 Swift 元数据：扫 `__swift5_proto` 找到 `AccountContextImpl : AccountContext` 一致性记录 → 读 witness 表槽位 → 识别 `ldrb w0,[x0,#imm]; ret` 形式的 Bool getter 候选（取字段偏移最小的 `isPremium`）→ 把该 getter 入口第一条指令原地改写为 `mov w0,#1`（后续原 `ret` 保持，函数变成返回 true）。开关关闭时把原指令写回；所有修改只在内存中，重启 Telegram 即复原。

**Q：v1.0.3 为什么改成「纯字节扫描」？**
A：v1.0.2 在 Telegram 13.2 真机上报「未找到 __TEXT / __swift5_proto」，说明新版二进制按 section 名匹配不到。v1.0.3 不再依赖段名/节名：直接扫描主程序所有可读段，找 `AccountContextImpl\0` 字符串 → 反查指向它的类型描述符（kind=4）→ 扫描所有 4 字节对齐位置找「相对指针指向该类型描述符」的一致性记录（TypeRef 字段）→ 验证 Protocol 相对指针指向 kind=3 且名为 `AccountContext` 的描述符 → 读 witness 表。自检页会打印主程序各段大小、`__swift5_types`/`__swift5_proto` 是否存在、字符串命中数、类型描述符数、候选记录数。

**Q：为什么置顶还是最多 5 个？**
A：服务器校验。即使本地伪装会员成功，免费账号的第 6 个置顶请求也会被服务端以 `PINNED_DIALOGS_TOO_MUCH` 拒绝；
请使用「聊天文件夹 / 归档置顶」（每文件夹 100 个），或订阅官方 Premium（主列表 10 个）。

**Q：会封号吗？**
A：本插件不修改服务器数据、不伪造支付凭证，仅修改本地客户端行为；但使用第三方插件仍存在账号风险，请自行评估。

**Q：支持其它系统版本吗？**
A：代码按 iOS 15+ / arm64 + arm64e 编译，iOS 16.x 全系可用；新版本 Telegram 若调整 Swift 符号名，
可在 `Sources/ZYPremium.m` 的 `ZYInstallSwiftPremiumHooks` 中调整搜索子串后重新推送编译。

---

## 六、作者

- **知遥** · 独立开发者
- GitHub：[@linjianyi1998](https://github.com/linjianyi1998)
- 仓库：`github.com/linjianyi1998/TelegramZhiYao`

### 免责声明

本插件仅供个人学习与技术研究使用，请勿用于商业用途或二次售卖。
Telegram Premium 是 Telegram 官方付费服务，请通过官方渠道订阅支持开发者。
使用本插件产生的任何账号风险由使用者自行承担。
