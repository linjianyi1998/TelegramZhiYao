# 更新日志

## v1.0.8（2026-12-16）深度探测：4 种 witness 槽位布局 + 宽松 getter + 原始字节 dump

### 关键发现（v1.0.7 自检）
- 已命中 `AccountContextImpl : AccountContext`（`reqs=47 wt=0x112270370`），但 witness 表里按「绝对指针 + `ldrb w0,[x0,#imm]; ret`」仍找不到候选，反射 `FieldDescriptor` 也解析出 0 个存储属性 → 说明 13.2 的 witness 槽位布局、getter 形态或类描述符 `Fields` 偏移与假设不同

### 改动
- 同时探测 4 种槽位布局：`abs(1+i)` / `abs(i)` / `rel(1+i)` / `rel(i)`，统计每种布局的「可读代码数 / 要求数」，并从各布局收集 getter 候选
- getter 识别放宽：前 8 条指令内出现 `ret`、无 `bl`/`blr`/`b`、1~2 条内存读取，结果寄存器落到 `w0`（直接 `Rt=0` 或经 `mov w0, wt` 回传）；候选标注「严格 / 宽松」
- 反射字段描述符在 `+12/+16/+20/+24` 四个偏移上尝试解析，并 dump 类描述符、字段描述符、协议描述符、witness 表头的原始字节
- 仍无候选时逐槽位采样：绝对 / 相对原始值 + 目标函数前 4 条指令
- 自检页新增各框架 `isPremium` 字符串命中数

## v1.0.7（2026-12-16）兼容相对 witness 表 + 用反射字段名精确选定 isPremium

### 关键发现（v1.0.6 自检）
- 已命中 `AccountContextImpl : AccountContext` 一致性（`witness=0x114fb8370`，要求数=47），但按「绝对指针槽位 + `ldrb w0,[x0,#imm]; ret`」扫不到任何 Bool getter 候选
- 可能原因：新版 Swift 的 witness 表是**相对指针**条目（`TargetRelativeWitnessTable`），且 getter 形态可能是 `ldrb w8,[x0,#imm]; mov w0,w8; ret`

### 改动
- 收集 `AccountContextImpl` 的**全部**一致性记录（协议名 / 要求数 / witness 地址）
- witness 表同时按「绝对指针」与「相对指针」两种布局扫描候选，getter 指令形态放宽（结果寄存器 w0，或经 `mov w0, wt` 回传）
- 解析类描述符的反射 `FieldDescriptor`，拿到存储属性声明顺序与 mangled 类型；取 Bool 字段（mangled 类型为 `Sb`）序列，与按字段偏移排序的候选一一对应，选出名字为 `isPremium` 的 getter（数量不匹配时才退回最小偏移启发式）
- 自检页输出：各框架命中数、一致性记录列表、字段反射名单、Bool 字段顺序、候选（imm/fn/slot/协议/相对或绝对/映射字段名）、选定 getter 与补丁状态

## v1.0.6（2026-12-16）修正可间接相对指针解析 + 失败原因诊断

### 关键发现（v1.0.5 自检）
- TelegramUIFramework：字符串=4、类描述符=1、候选记录=2，但仍未命中
- 根因：一致性记录里的 `Protocol` / `TypeRef` 是**可间接相对指针**（`RelativeIndirectablePointer`，最低 1 位为间接标记：`base + (raw & ~1)`，若 `raw & 1` 再从该地址读出真正指针），v1.0.5 直接当普通相对指针解析导致校验失败

### 修复
- 新增 `ZYResolveIndirectable`：按 Swift ABI 正确解析可间接相对指针（`Protocol@+0`、`TypeRef@+4`）；`WitnessTablePattern@+8` 仍为直接相对指针
- 路径 A（`__swift5_proto` 段）先快速筛 TypeRef 名为 `AccountContextImpl` 的记录再完整校验；路径 B（字节扫描）同时匹配直接与低位间接两种相对指针
- 每个失败候选都输出原因（TypeRef 名、协议名、kind、flags/refKind、要求数、witness 表可读性），便于继续定位

## v1.0.5（2026-12-16）修正 Swift 类描述符 kind（Class=16 不是 4）+ 逐框架扫描

### 关键发现（v1.0.4 自检）
- Telegram 13.2 为多框架结构：`Telegram`（96KB 壳）、`MtProtoKitFramework`、`SwiftSignalKitFramework`、`PostboxFramework`、`TelegramCoreFramework`、`TelegramUIFramework`（103MB）等，`AccountContextImpl : AccountContext` 一致性位于其中一个框架
- Swift ABI `ContextDescriptorKind`：Module=0, Extension=1, Anonymous=2, Protocol=3, OpaqueType=4, **Type_First=16, Class=16**, Struct=17, Enum=18 —— v1.0.4 把 Class 当成 4（实际是 OpaqueType），导致类描述符恒为 0

### 修复
- Class kind 改为 16（Type_First），Protocol kind 仍为 3
- 一致性定位改为逐个扫描 `.app/` 内所有非 `.dylib` 镜像（壳 + 各框架），命中即止；每个框架输出 types/proto 段大小、proto 扫描条数、字符串命中数、类描述符数、候选记录数与命中状态
- 找到后沿用 Bool getter 候选识别（`ldrb w0,[x0,#imm]; ret`）与 `mov w0,#1` 原地指令补丁

## v1.0.4（2026-12-16）修复主程序镜像解析（不再信任 `_dyld_get_image_header(0)`）

### 关键发现
- v1.0.3 自检显示主程序段为 `__TEXT=96KB / __DATA_CONST=16KB / __DATA=16KB`，这正是插件 dylib 自己的段布局：该注入环境里 dyld 镜像 0 不是 Telegram 主程序，之前所有导出表扫描 / ObjC 扫描 / 字节扫描 / 可写探测都扫错了镜像

### 修复
- 新增 `ZYMainImageHeader`：遍历全部已加载镜像，在 `.app/` 内、非 `/Frameworks/`、非 `.dylib` 的镜像里取 `__TEXT` 最大者作为真实 Telegram 主程序（几十 MB 级 vs 启动壳 96KB）；兜底取任意非 dylib 最大镜像 / index 0
- 导出表扫描、ObjC 类归属判断、`__TEXT` 可写探测、Swift 元数据字节扫描全部改用解析后的主程序
- 自检页新增「镜像定位」：主程序镜像 #索引/名称、关键 `.app/` 镜像列表及各自 `__TEXT` 大小

## v1.0.3（2026-12-16）改为纯字节扫描定位 Swift 一致性（不依赖 section 名）

### 背景
- v1.0.2 在 Telegram 13.2 真机上报「未找到 __TEXT / __swift5_proto」，按 section 名查找的方式没匹配到
- 改为不依赖段名/节名的纯字节扫描

### 新定位方式（`Sources/ZYSwiftMeta.m`）
- 扫描主程序所有可读段：找 `AccountContextImpl\0` 字符串 → 反查指向它的类型描述符（kind=4）
- 扫描所有 4 字节对齐位置，找「相对指针指向该类型描述符」的记录（即一致性记录的 TypeRef 字段），验证 Protocol 相对指针指向 kind=3 且名为 `AccountContext` 的描述符
- 读取 witness 表与要求数，沿用 v1.0.2 的 Bool getter 候选识别与 `mov w0,#1` 原地指令补丁
- 自检页输出：主程序各段大小、`__swift5_types`/`__swift5_proto` 是否存在、字符串命中数、类型描述符数、候选记录数

## v1.0.2（2026-12-16）导出表被剥离时的主方案：Swift 协议见证表补丁

### 背景
- 实测 App Store 版 Telegram 13.2 主程序导出表已剥离（导出符号总数仅 1 个），无法靠符号名定位 Swift 函数
- 但本机 TrollStore/TrollFools 环境允许改写 `__TEXT`（v1.0.1 探测：`__TEXT 可写探测：成功`、`mmap RWX：可用`）

### 新方案（`Sources/ZYSwiftMeta.m`）
- 扫描主程序 `__swift5_proto` 全部协议一致性记录，按名称匹配 `AccountContextImpl : AccountContext`
- 读取 witness 表，遍历 requirement 槽位，寻找 `ldrb w0,[x0,#imm]; ret` 形式的 Bool 存储属性 getter（`isPremium` / `isFrozen`），取字段偏移较小者（源码中 `isPremium` 声明在前）
- 不改 witness 表（避免 arm64e PAC 签名兼容问题），而是把该 getter 入口第一条指令原地改写为 `mov w0,#1`（`ret` 保持原样），函数体变成 `mov w0,#1; ret`：所有调用方都拿到 true；4 字节写入不会覆盖相邻函数，关闭开关时写回原指令
- 监听配置变化通知，面板开关实时生效 / 还原
- 自检页新增：Swift 元数据段信息、一致性扫描条数、候选项、getter 地址与字段偏移、补丁状态

## v1.0.1（2026-12-16）修复导出表解析 + 环境探测

### 关键修复
- 修正 Mach-O 导出表（trie）遍历算法：子节点是用**相对 trie 起点的 ULEB 偏移**指向，旧版误按内联节点解析，导致导出表永远扫出 0 个符号；修正后可在真实 Mach-O 上枚举出全部导出符号（与 `nm` 结果一致）
- 修复后 `TelegramCore.EnginePeer.isPremium` / `AccountContextImpl.isPremium` 符号可被正确定位，越狱 / 可写代码页环境即可自动挂钩

### 自检页新增诊断
- 导出表符号总数、含 `isPremium` / `EnginePeer` 的导出符号列表
- `mmap RWX` 探测、`__TEXT` 首页 `vm_protect` 可写探测（只探测不写入）
- 可据此判断当前注入环境（TrollFools 非越狱 / 越狱）能否安装内联 Hook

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
