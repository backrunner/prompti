# 持久化、iCloud 与密钥管理

## 1. 数据分区

| 数据 | 存储 | 同步 |
| --- | --- | --- |
| 题目、choice、会话、作答、错题状态 | SwiftData CloudKit store | iCloud private database |
| 用户自定义场景与审核结果 | SwiftData CloudKit store | iCloud private database |
| 统计事件和可重建聚合 | SwiftData CloudKit store | iCloud private database |
| 目的地目录 | App bundle + 签名更新缓存 | 不作为用户数据同步 |
| API Key、敏感 headers | Keychain | 不同步，建议 `ThisDeviceOnly` |
| Provider 类型、模型和非敏感偏好 | UserDefaults/本地配置 | 默认不跨设备；可后续同步非敏感部分 |
| 原始录音 | 临时文件 | 不同步，评估后删除 |
| 诊断日志 | Unified Logging，脱敏 | 不由 App 主动同步 |

Keychain 选择 `ThisDeviceOnly` 意味着换机后必须重新输入 API Key；这是安全取舍，必须在设置页说明。

## 2. CloudKit 行为

- App 标识为 `com.alkinum.prompti`，默认容器为 `iCloud.com.alkinum.prompti`。`project.yml` 保留签名团队、自动签名与已关联的容器 entitlement；构建设置 `PROMPTI_CLOUD_CONTAINER_IDENTIFIER` 写入 `Info.plist`，SwiftData 与账户校验通过 `ModelContainerFactory.cloudContainerIdentifier` 共用该值。更换容器时必须同步修改 entitlement 与运行时设置，签名构建后核对两者一致。
- App / 容器标识的配置不改变 schema、账户分库、Keychain service 或导入规则，也不自动搬迁另一个 App 标识下的沙盒数据。
- 使用用户 private database，App 不拥有或读取其他用户的数据。
- iCloud 默认启用；用户未登录、关闭 iCloud Drive、配额不足或网络异常时退化为本地 store。
- 启动不等待同步完成；展示本地内容，并在后台收敛。
- UI 提供“已同步 / 等待同步 / iCloud 不可用”的状态，不承诺精确上传进度。
- MVP 不提供 App 内“关闭同步”开关。真正的双 store 切换涉及迁移、重复和删除语义；若必须提供，作为独立 P1 项实现。

## 3. 冲突策略

CloudKit 是最终一致，不假设另一设备的数据已经出现。

- `QuestionAttempt`、session 和 generation event 采用 append-only UUID，天然合并。
- 统计从 attempt 派生，避免 last-write-wins 丢增量。
- 用户设置按字段保存 `updatedAt`；冲突使用最新时间并保留可解释默认值。
- 题目用 `contentHash` 应用层去重；不得依赖 CloudKit 不支持的 SwiftData unique constraint。
- quarantine/report 是单调状态：任意设备报告后都保持隔离，除非用户显式恢复。
- 删除使用 tombstone/删除事件传播；同步窗口内 UI 能容忍引用暂时为空。

## 4. Repository 设计

- SwiftUI View 可以用简单 `@Query` 展示；复杂筛选、分页、聚合在 repository。
- repository 使用 `@ModelActor` 独占 `ModelContext`。
- actor 外只返回 Sendable DTO、UUID、计数和分页 token，不返回 `@Model` 实例。
- 正确性关键操作后显式 `save()`；失败时 UI 不显示已保存。
- 批量导入目录或题库分批保存并检查取消，避免长期占用内存。

## 5. Schema 与迁移

从第一个可发布版本建立：

- `PromptiSchemaV1: VersionedSchema`。
- `PromptiMigrationPlan`。
- 字段新增优先 optional/default，关系变化明确 delete rule。
- 发布前用旧版本真实 store fixture 测试升级，不只测试空库。
- prompt/schema/policy/catalog 版本是业务版本，不等同于 SwiftData schema 版本。

## 6. iCloud 异常

| 情况 | 行为 |
| --- | --- |
| 未登录 iCloud | 本地可用；设置页提示登录后同步 |
| 配额不足 | 本地继续；明确提示无法上传，不丢本地数据 |
| 冲突/部分关系缺失 | 展示可用快照；后台重算聚合和去重 |
| 账户切换 | 暂停写入、重新建立 store；不得把前账户数据上传到新账户 |
| CloudKit schema 错误 | 发布阻断；生产环境不能依赖运行时自动建 schema |
| 用户删除 iCloud 数据 | 本地观察删除并收敛，不从缓存“复活” |

## 7. 数据生命周期与导出

- 设置提供删除历史题目、删除录音临时文件、删除全部学习数据、删除 Provider 密钥。
- 导出建议为 JSON，包含 schema 版本、题目快照和 attempt；默认不含 Provider 配置和内部 prompt。
- 删除全部数据需要二次确认，CloudKit 删除可能延迟；UI 展示进行中状态。
- 错题 / 历史的单条删除与批量清空统一通过 `ReviewRecordDeletion` 执行：保留并归档题目库存墓碑，删除选定题目的全部 `AttemptRecord`，一次显式保存，失败回滚并显示失败提示。事件删除由 SwiftData / CloudKit 的原生删除传播机制同步；这不等于删除题库、模型配置或全部学习数据，也不声明两设备删除已经实时收敛。操作时重新检查隔离和报告，避免确认期间同步到达的报告被移除。
- 崩溃报告、诊断导出和 issue 模板必须自动移除 Key、Authorization header、用户自定义 endpoint query 和用户场景原文。

## 2026-09-22：TypeSafe 审核配置

审核模式保存在本机 AppSettings，默认使用生成模型；未知值恢复默认。TypeSafe Key 继续放入现有 `SecureStore` 的 `com.prompti.app.byok` service，account 来自独立 `systemone|https://api.typesafe.ai/v1/systemone` scope 的 SHA-256；不会覆盖任何生成 Provider 的 Key，不进入 UserDefaults、用量或题目元数据，使用 `AfterFirstUnlockThisDeviceOnly` 且不做 iCloud Key 同步。输入/替换/删除在设置 Done 时应用，取消保留原凭据。练习的非敏感审核来源快照随既有题目 payload 保存与同步。

## 2026-12-05：macOS 共享同步、学习偏好同步与 TTS 密钥/缓存隔离

- `Prompti`（iOS）与 `PromptiMac`（macOS）共享统一 Bundle ID（`com.alkinum.prompti`）、CloudKit 容器（`iCloud.com.alkinum.prompti`）与 `ubiquity-kvstore-identifier`，在 macOS 题库工坊生成的题目落库后自动通过 CloudKit 私有数据库同步至 iPhone/iPad。
- 新增 `CloudSettingsSync` 通过 `NSUbiquitousKeyValueStore` 同步**非敏感旅行与学习偏好**（当前目的地/自定义目的地、学习语言、讲解语言、难度、默认题量、生成模式、目标库存、朗读语速与自动朗读开关），按 `updatedAt` 最后写入生效；API Key、模型地址和本地服务配置严格留在设备本机，永不写入同步载荷。
- 新增 TTS 远端密钥隔离域（`tts|scheme://host:port/path`），与生成模型、TypeSafe 审核密钥相互独立且仅限本机 Keychain（`AfterFirstUnlockThisDeviceOnly`）。神经 TTS 音频缓存（`TTSAudioCache`）存于本机 `Caches/PromptiTTSCache`（上限 50 MB LRU），不纳入 iCloud 同步与备份。
