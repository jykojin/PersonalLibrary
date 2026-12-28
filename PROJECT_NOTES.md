# 私人图书馆 — 项目纪要 / 工程记忆

> 本文是面向开发者（及 AI 协作）的**知识沉淀**：当前功能全景、架构、关键设计决策与踩坑、版本演进。
> 与其它文档分工：`README.md` 对外介绍、`SETUP.md` 建工程步骤、`CLAUDE.md` 协作纪律与权限。**本文不重复这些，只记"为什么这么做 / 坑在哪"。**
> 最后更新于 2026-12-28（v0.722）。第 6 节的早期里程碑沿用标签重排前的开发编号，正式版本以 Git 标签为准（见 `7f7183e`）。

---

## 当前交接

**真机分工（自 2026-12-27 起）**

- **iPhone 14 Plus 是测试机**，后续测试包安装、问题复现和真机回归默认使用这台设备。
- **iPhone 18 Pro 是生产环境**，承载日常使用的正式书库。

**v0.722（构建 1）** 收录了 v0.721 测试构建 2 的修复，覆盖阅读记录并发保存、书目版本识别、微信跨设备去重和导入边界。0.722 发布版已通过 841 项 iOS 全量回归和 75 项 Python 测试。iPhone 14 Plus 已覆盖安装并回读为 0.721 构建 2；锁屏时无法启动。 [修复与回归记录](docs/reviews/2026-12-28-v0721-handoff.md)

**v0.721（构建 1）** 扫码录入独立于「智能数据补全方式」，AI 可用时自动接续补全。iPhone 14 Plus 已通过 20 项扫码相关回归测试。

**v0.72（构建 1）** 新增重复图书详情跳转、持久化补全方式、按载体启动批量补全。测试与安全审查见 [v0.72 交接记录](docs/reviews/2026-12-27-v072-handoff.md)。

**v0.71（构建 1）** 包含扫码接续 AI、单本补封面、套书题名校验、百炼简介来源核验和手选封面的长按取图修复。读者可先保存已填入的书目，再单独重试简介。 [v0.71 源码](https://github.com/jykojin/PersonalLibrary/tree/v0.71)

| 事项 | 已核实的情况与接手入口 |
| --- | --- |
| v0.72 发布验证 | iPhone 14 Plus 通过 801 项单元与集成测试、7 项 UI 测试，Release 安装并启动后回读为 0.72（构建 1）。Python 69 项测试及 Ruff 通过。 |
| v0.71 发布验证 | 实现和长期回归在 `6764d4e`。本机 iOS 26.5 模拟器通过 803 项测试（798 项单元与集成、5 项 UI），零失败、零跳过。Python 69 项及 Ruff 检查全部通过。已核对真机 Release 包的签名与版本 0.71（构建 1）。GitHub Actions 的 CI 工作流在发布时处于手动停用状态。 |
| 真机书库迁移 | 12 月 27 日已将 iPhone 18 Pro 的书库单向迁至 iPhone 14 Plus。14 Plus 运行 v0.71 正式包，微信读书自动同步已关闭。 [实机核验与回退备份](#iphone-14-plus-书库迁移) |
| v0.70 安全与代码审查 | 5 项安全问题、11 项功能问题均已修复。报告末尾把每项旧行为、修复和对应的回归测试列在一起。 [逐项修复与回归](docs/reviews/2026-12-27-installed-app-security-and-code-review.md#v070-修复与回归) |
| v0.70 发布基线 | 标签 `v0.70` 指向 `ca6ffb6`。本机 iOS 26.5 模拟器的 757 项单元与集成测试、5 项 UI 测试及 69 项 Python 测试全部通过。iPhone 18 Pro 从 0.69 覆盖安装并启动。 [v0.70 源码](https://github.com/jykojin/PersonalLibrary/tree/v0.70) |
| AI 补全 | 百炼北京的 `qwen4-max` 已用真实请求验证。录入时可选「仅补书目」，需要时再生成简介。「查询详情」按实际采用的字段列出可打开的来源。配置入口为「更多 → 智能服务 → AI智能补全设置」。 |
| 用户画像 | 暂停在设计阶段。草案拟在「统计」里按收藏、正在读、读完、高评分四种范围离线分析书的题材和特点，每项可下钻到计入的书。恢复时可从草案末尾的合成验收案例入手。 [用户画像设计草案](docs/superpowers/specs/2026-12-23-reader-profile-design.md) |

**v0.70 期间的 30 本书百炼实测。** 首轮运行了全部 30 本，修复书目回复格式后重跑其中 28 本有书目缺项的书。格式拒绝从 22 本降至 0 本，取得新书目字段的从 4 本增至 19 本，书目阶段每本中位用时从 8.1 秒降至 4.4 秒。简介沿用首轮结果，16 本需要生成，14 本成功，中位 34.0 秒。合并两阶段后，29 本有缺项的书中，24 本至少补入一项，另 1 本原已齐全。

### iPhone 14 Plus 书库迁移

2026-12-27，iPhone 18 Pro 提供书库快照，当时运行 0.70（构建 1）。iPhone 14 Plus 从 0.69 覆盖安装 0.71（构建 1）。14 Plus 原有的 2,954 本书、38 条书籍笔记和 2 条阅读记录均能在源库中找到。两台手机各自沿用本机的 AI API Key 和微信读书登录凭据。

**最终实机核验。** 14 Plus 冷启动正式包，等待 40 秒并确认藏书首页出现后，从 App 实际打开的数据库回读。图书共 2,975 本（在藏 2,914 本、已归档 61 本），有 13 个书架、436 个标签、2 条阅读记录，2,967 本带本地封面。SQLite 完整性检查通过，书库各业务表的字段、书与标签的关联及全部 23 个外置封面文件均与 18 Pro 的快照一致。

**v0.71 迁移时的微信读书重复导入。** 迁入后，14 Plus 原先开启的自动同步按本机连接标识重新导入了 534 本书。这些书的微信书 ID 在源库中均已存在，书目一度增至 3,509 本。直接改偏好文件后，iOS 仍使用缓存的旧值。最终用临时维护包通过 `UserDefaults` 关闭「微信读书同步 → 自动同步」，装回 0.71 正式包，再次恢复源库并完成上述核验。测试构建 2 可识别两台设备上已核实的同一读者。来自旧设备、只有随机连接标识的记录会进入归属待确认清单。若原设备仍保留登录，先在原设备同步，再重新备份并恢复。 [同步实现](PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift)

**回退备份。** 14 Plus 迁移前的完整书库保存在「文件 → 我的 iPhone → 私人图书馆 → Backups」下的 `PersonalLibrary_14Plus_迁移前_20261227_202503.plbackup`。迁移时，`devicectl device copy to` 将作为单文件目标的 `Documents/Backups` 目录替换成了文件。已用 12 月 15 日从同一台 14 Plus 留存的副本恢复 7 份历史备份及 8 个 SQLite WAL 文件，并逐个核对 SHA-256。加上本次回退备份和 18 Pro 当日的两份备份，最终从 14 Plus 回读的 18 个文件均通过校验。后续向设备复制单个备份时，目标路径应写全至 `.plbackup` 文件名。

### 新书从录入到补全

| 用户操作 | v0.722 行为 |
| --- | --- |
| 扫条码 | 遇到相同 ISBN 与载体时直接打开已有详情，保存时也执行此检查。未命中时继续查询。依次查豆瓣、当当、Open Library、Google Books、Goodreads，第一条 ISBN 匹配的记录即结束网站查询，有封面地址便尝试下载。扫码独立于「智能数据补全方式」。AI 配置可用时，扫码流程随后自动开始一次「书目和简介」，网站查无记录也可按 ISBN 继续。 [ISBN 查询](PersonalLibrary/PersonalLibrary/Services/ISBNLookupService.swift) · [表单取图与合并](PersonalLibrary/PersonalLibrary/Views/Books/AddBookISBNForm.swift) |
| 手填书名、作者或 ISBN | 有书名或 ISBN 即可手动启动补全。手输 ISBN 后点「查询书籍信息」会查上述五站，再由用户决定何时调用 AI。 |
| 点「智能补全」并选择传统或组合方式 | 先复用同作者的本地简介，再按豆瓣、当当、Goodreads、Open Library 的顺序查剩余字段。组合方式下有可用 AI 配置且仍有缺项时，继续核实书目或生成简介。 [补全协调器](PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentCoordinator.swift) |
| 选 AI 方式后点「智能补全」 | 默认「书目和简介」先核实缺失书目，必要时补查出版资料，再生成缺失的 AI 简介。可改选「仅补书目」或「仅生成简介」。只有简介校验失败时，点「仅重试简介」会直接发起简介任务。 [范围及结果提示](PersonalLibrary/PersonalLibrary/Views/Components/EnrichmentFormSection.swift) |
| 停止并保存 | 扫码等待接续 AI 时，点「停止查询并保留已查资料」可提前结束。进入 AI 阶段后使用补全区的停止按钮。书名、作者均已填入后，点「保存」写入书库。 [新增页](PersonalLibrary/PersonalLibrary/Views/Books/AddBookView.swift) |

**单本补封面。** 新增和编辑页使用「智能补全」、AI「书目和简介」或「仅补书目」时，表单同时查找缺失封面。它先尝试已有的目录图片地址。若有 ISBN，继续核对豆瓣条目、按 ISBN 查豆瓣和 Open Library。缺少 ISBN 时按书名及已知作者匹配。无法确定版本的多个候选会留空。当当书目提供的官方图片也可直接使用。表单展示封面及查找结果，点「保存」写入书库。「仅生成简介」只启动简介任务。 [目录封面服务](PersonalLibrary/PersonalLibrary/Services/CoverFetchService.swift)

**入库后补资料。** 打开详情，点右上角铅笔，在「书目信息补全」里点「智能补全」，查看「查询详情」后点「保存」。有微信关联的记录在完整补全时会先核对连接，再读取微信资料。可在编辑页搜索封面或从相册选择，手选图片优先于同时返回的网络封面。 [编辑与保存](PersonalLibrary/PersonalLibrary/Views/Books/EditBookView.swift)

### v0.71 实测与回归

**《福尔摩斯探案全集》的书名校验。** ISBN `9787559892973` 对应李家真译的九册套书。用户先用豆瓣题名《文库本福尔摩斯探案全集》生成简介，失败后手动去掉了“文库本”。在模拟器中用同一条真机书目分别向百炼 `qwen4-max` 请求简介，长书名收到“文库本福尔摩斯探案全集（全九种）”，短书名收到“福尔摩斯探案全集（文库本，全九种）”。两份回复的作者和 ISBN 均与书库一致，旧版在核对简介身份时都报“书名不一致”。这些候选题名来自本次复测，手机当时的日志仅保留了脱敏信息。 [豆瓣书目](https://book.douban.com/subject/37897612/) · [三民书目](https://www.sanmin.com.tw/product/index/015922967)

**《春天存留》的简介检索。** ISBN `9787575314237`。手机扫码命中豆瓣，随后表单显示出版日期来自 AI 联网检索、封面来自书目网站。日志记录两次简介校验失败，全程 29.9 秒。用已保存的同一条书目在模拟器重放时，百炼兼容接口首次返回 `status: error`，模型称“当前环境未提供联网检索工具”，正文和来源均为空。旧版将这类有效 JSON 当作字段结构错误。该次复测的第二次请求生成了简介。手机日志只记录两次校验失败，无法还原当时模型返回的原文。 [豆瓣书目](https://book.douban.com/subject/38521386/)

**修复与复测。** 有相同 ISBN 和作者时，书名校验可识别全集的“文库本”版式和“全九种”等套书标记，仍会拒绝不同册数或单卷。上面两份《福尔摩斯探案全集》的真实回复在修复后均通过完整简介校验。百炼原生联网接口支持的 `qwen4-max` 配置现在也用于生成简介，引用须能对上本次搜索结果。重新生成《春天存留》时，首次请求即通过，耗时 19.8 秒，含 3 个来源。扫码部分成功时，表单可直接显示“已填入出版日期和封面”，说明继续保存的方式，并提供「仅重试简介」。模型未联网、网上资料不足和回复不完整各有对应提示，技术原因可在「查询详情」查看。 [简介校验](PersonalLibrary/PersonalLibrary/Services/Enrichment/AIIntroductionContract.swift) · [表单反馈](PersonalLibrary/PersonalLibrary/Views/Components/EnrichmentFormSection.swift)

**《小动物学历史》实测。** 在 iOS 模拟器新增表单只填书名、作者李鸣飞和 ISBN `9787577806365`，1.10 秒取得 512 × 800 的目录图片。独立的编辑页 UI 测试从无图、无来源链接且未配置 AI 的书目开始，点补全后数据库仍为 0 字节，点「保存」再重启 App，从原记录读回 101,007 字节的同尺寸封面。单独用真机书目资料在百炼北京重跑 `qwen4-max` 简介，第一次即通过校验，耗时 25.8 秒。先前 38.6 秒那轮的两次拒绝原因未能从日志还原。 [豆瓣书目](https://book.douban.com/subject/39130449/)

**同书在手机上报缺图。** iPhone 18 Pro 上的记录有正确的豆瓣条目和封面直链，当时本地图片为空。在手机上实测，系统对豆瓣条目、图片和 Open Library 只返回 `198.18.0.0/15` 虚拟地址，专用下载器在连接前拒绝这些地址，旧表单把这个错误显示为没有匹配图片。新表单分别反馈地址受限、网站限制访问、一般网络故障和确实没有匹配图。在同一网络上，真机通过编辑页的取图和保存方法，从独立测试书库读回 95,123 字节、512 × 800 的豆瓣封面。正式 App 包随后覆盖安装并启动。19:33 只读检查时，用户原书记录的本地封面仍为空。

**发布前验证。** 原始长书名《文库本福尔摩斯探案全集》在最终代码上重新联网生成，首次通过，耗时 30.6 秒，含 4 个来源。两本书的实测均未写入用户书库。iPhone Air 模拟器实点「仅重试简介」只启动简介任务。iOS 全量 801 项通过 800 项，唯一失败仍为 Bing 图片外网测试。Python 69 项通过。同日 20:05 前安装到 iPhone 18 Pro 并确认启动的开发包当时仍显示 0.70（构建 1）。封面修复期间的 iOS 全量曾先后得到 780 项通过、792 项中 791 项通过，后一轮同样只有 Bing 外网用例失败。旧测试要求 Bing HTML 包含私有的 `murl` 字段。v0.71 改为实查应用生成的搜索入口，并在真实 WKWebView 上验证长按取图。

**TDD 入口。** 测试计划第 9 节记录复现数据、失败断言与修复后的行为。下表列出可用固定目录和模型回复运行的回归。 [智能补全 TDD 计划](docs/superpowers/plans/2026-09-20-ai-enrichment-upgrade.md#9-v071-扫码与-ai-简介回归2026-12-27)

| 回归场景 | 旧版失败与 v0.71 断言 |
| --- | --- |
| 套书书名 | 两份真实回复原样回放均曾报「书名不一致」。`acceptsMatchingSetInformation` 覆盖长短题名和套数的位置，`overviewRejectsConflictingSetCitation` 保证首段引用冲突册数时仍被拒绝。 [简介契约测试](PersonalLibrary/PersonalLibraryTests/AIIntroductionContractTests.swift) |
| 百炼检索与读者提示 | 旧兼容回复报告无法联网时会被归为 JSON 结构错误。新用例检查分别呈现资料不足、模型无法检索、回复不完整等原因。`retriesSpringIntroductionAfterUnavailableSearch` 让两轮检索的同一引用编号对应不同网页，检验重试成功后只采用该轮的来源。原生回复正文中的引用也须能在本轮来源中找到。`scanShowsSavableFieldsAfterIntroductionFailure` 验证出版日期和封面可保存、技术原因留在详情、重试范围仅为简介。 [客户端重试测试](PersonalLibrary/PersonalLibraryTests/AICompletionClientTests.swift) · [表单集成测试](PersonalLibrary/PersonalLibraryTests/EnrichmentEntryIntegrationTests.swift) |
| 扫码与封面 | `aiFollowsScannedMetadataAndCover` 检查网站和封面查询完成后才接续 AI。`scannedFieldsStayAvailableWhenStoppingBeforeAI` 检查提前停止后的保存条件。封面回归另测跨版本错图、查无图片及来源访问受限。 [扫码表单测试](PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) · [封面来源测试](PersonalLibrary/PersonalLibraryTests/CoverDownloadBoundaryTests.swift) |
| 手选封面 | `picksOnlyThePressedSearchImage` 在 WKWebView 中长按图片、含图链接内的留白及页面空白，验证只在前两处取到目标图片。修复前长按页面空白时会取到首张站点图标。 [封面搜索回归](PersonalLibrary/PersonalLibraryTests/PersonalLibraryTests.swift) |

## 1. 项目定位与核心需求

iOS 个人藏书管理 + 阅读进度跟踪 App。SwiftUI + SwiftData，iOS 17+，UI 全中文。

核心诉求（从需求与历史归纳）：
- **录入省事**：扫码 ISBN / 手动 / Excel 批量导入 / **从微信读书同步**。
- **信息齐全**：统一按豆瓣 → 当当 → Goodreads → Open Library 补全空缺事实字段，再由可选的联网 AI 核实剩余空值并生成「AI简介」；Open Library 不提供图书简介或作者简介。
- **微信读书深度集成**：同步书架、阅读进度/时长、状态、**划线/笔记**，并能**增量**同步（少请求、少发热）。
- **数据自主**：本地 SwiftData（可选 iCloud/CloudKit），支持 XLSX 书单导入导出和整库备份恢复。
- **流畅**：大书库（数千本）下列表滚动、详情打开、输入都不能卡。

---

## 2. 功能模块全景（当前已落地）

| 模块 | 关键文件 | 说明 |
|---|---|---|
| 藏书管理 | `Views/Books/*` | 列表(`BookListView`)、详情(`BookDetailView`)、增/改、高级搜索、筛选、批量操作(评分/标签/书架/归档) |
| 书架 | `Views/Bookshelf/`, `Models/Bookshelf` | 卡片式 Dashboard，书数排除已归档 |
| 阅读记录/统计 | `Views/Reading/*`, `Models/ReadingRecord` | 记录阅读会话；详情页"阅读时间线"(加入→开始→累计时长→读完)；统计 Dashboard(分段图表，懒加载) |
| 扫码 | `Views/Scanner/BarcodeScannerView` | 摄像头扫 ISBN |
| ISBN/资料补全 | `EnrichmentCoordinator`, `Services/Enrichment/*`, `ISBNLookupService`, `DoubanDescriptionFetcher` | 添加、编辑、单本、批量和微信读书共用 `BookDraft` 原子能力；普通来源顺序为豆瓣 → 当当 → Goodreads → Open Library，AI 只补剩余空值 |
| AI 配置与简介 | `AIConfig`, `AISettingsView`, `AIEnrichmentService` | API Key 存 Keychain；支持百炼及常见 OpenAI 兼容平台；联网核实事实字段并生成建议 1000–1100 字的「AI简介」，可靠的精炼正文不因低于目标字数被拒绝 |
| 出版日期规范化 | `PublicationDateParser`, `ExcelImportExportService`, `PublicationDateMigration` | 补全、表单和 Excel 共用 UTC 公历解析；支持常见中英文/分隔符格式，启动时幂等修复可确定还原的旧 Excel 异常非空日期 |
| 封面抓取 | `CoverFetchService`, `CoverImageProcessor` | 豆瓣/OpenLibrary 多源；限流；**统一压缩略图**(见踩坑) |
| 微信读书同步 | `WeReadDataSource`(协议) + `WeReadSkillProvider`(Skill) + `WeReadService`(Web) + `WeReadSyncService`(编排) | 双模式；增量同步；同步历史；自动同步 |
| 导入导出/备份 | `ExcelImportExportService`, `BackupService`, `Views/Settings/*` | XLSX 书单导入导出，超出可回导上限时提示使用整库备份。整库快照含本地封面，经校验后在下次启动恢复 |
| 存储 | `StorageManager`, `Models/*` | SwiftData 容器(本地/iCloud)；一次性数据迁移 |
| 日志/诊断 | `AppLogger`, `FileLogger`, `SystemMetrics`, `LogViewerView` | 统一日志 + 轮转 + 运行时开关(verbose/normal/off) + 导出 |
| 认证 | `WeChatAuthManager`, `AuthService`, `KeychainService` | 微信 OAuth；凭证存 Keychain |

数据模型（`Schema`，6 个 `@Model`）：`Book`、`Bookshelf`、`Tag`、`ReadingRecord`、`ImportRecord`、`SyncHistoryRecord`。

> 另有一套**不在 App 里**的离线工具：`tools/ai_intro/` + `.claude/skills/ai-book-intro/`，
> 用来批量重写历史「AI介绍」字段（现产品文案统一为「AI简介」）。见第 10 节；它与 App 内的新 AI 能力相互独立。

---

## 3. 架构与数据流

- **SwiftUI + SwiftData（MVVM-lite）**：视图用 `@Query` 直接读、`@Environment(\.modelContext)` 写。
- `PersonalLibraryApp` 持有共享 `ModelContainer`（`StorageManager.createModelContainer()`，配置名 `"PersonalLibrary"`，本地 `cloudKitDatabase: .none` / iCloud `.automatic`），注入环境。
- **微信读书双模式**：统一协议 `WeReadDataSource`；`WeReadConnectionMode`(web/skill)，**默认 Skill**。
  - Skill：经 Agent Gateway `https://i.weread.qq.com/api/agent/gateway`，`Authorization: Bearer wrk-...`，Key 存 Keychain。
  - Web：扫码登录 Cookie。
- **同步编排**：`WeReadSyncService`(actor) — 全局锁防并发、进度静态属性供 UI 轮询、可外部取消、写同步历史。后台 `ModelContext` 批处理，`autosaveEnabled=false`。
- **补全编排**：`EnrichmentCoordinator` 输入/输出均为 `BookDraft` 值类型，不直接保存 SwiftData；普通来源、AI、页面和同步只通过这一接口组合，写回时只应用补全过程中仍为空且未被用户并发修改的字段。
- **补全后台连续性**：添加、编辑和批量入口用 `EnrichmentBackgroundExecution` 申请 iOS 短时后台额度；页面消失不等于取消，系统额度到期只释放租约，明确“停止补全”或导航栏“取消”才传播取消。长时间挂起或 App 被系统终止仍需服务端异步任务才能保证。
- **微信读书 AI简介**：平台书仅走 `.aiIntroductionOnly`，用户导入书走 `.full`；即使历史 `wereadEnrichedDate` 已存在，只要 AI简介缺失且尚未形成 AI 终态，仍会进入队列。

---

## 4. 关键设计决策与踩坑（最重要，务必先读）

### 4.1 封面绝不能"大图内联"进 SwiftData ⚠️
- `@Attribute(.externalStorage)` 只对**超过 ~128KB** 的 blob 才外置；封面平均才 ~49KB → **全部内联进 Book 行**。
- 后果（真实事故）：库膨胀到 **196MB（其中封面 139MB）**，列表 `@Query` 把全部书 fault 进内存 → RSS 达 **435MB**；主线程 `modelContext.save()` 要 bridge 这些大对象 → **卡顿 + 看门狗崩溃(0x8BADF00D) + 磁盘写入告警 + jetsam**。
- 对策（v0.79）：
  - `CoverImageProcessor.thumbnailData(from:)` 在**所有图片入口**统一压成 ≤800px JPEG（3 个下载器 `CoverFetchService.downloadImage`/`downloadWithReferer`/`BookService.downloadImage` + 相册选择）。
  - `Book.hasCoverData`：**<1KB 视为无封面**（历史写过 38 字节坏占位），使其重抓自愈。
  - `StorageManager.migrateOversizedCoversIfNeeded`：启动后台分批把存量超大/坏封面压缩（每批独立 context 控内存）。结果：封面 139MB→75MB，最大单图 1426KB→81KB。
  - **新增任何写 `book.coverImageData` 的地方，必须经 `CoverImageProcessor`。**

### 4.2 主线程 `modelContext.save()` 是性能炸弹 ⚠️
- 主 context 被列表 `@Query` 注册了全部书；`save()` 会遍历/bridge 所有已注册对象。库越大越慢。
- 详情页"打开有备注的书就卡"根因：`onAppear` 设 `notesText` 触发 `onChange` → 在主线程存一次盘（即使没改）。
- 对策（v0.79）：备注保存 = **没真改就不存** + 用**后台 `ModelContext(container)` 按 `persistentModelID` 写**（新 context 只挂 1 个对象，快且不阻塞主线程）。**所有频繁/大数据写操作都应走后台 context，不要在主线程 save 大上下文。**

### 4.3 微信读书字段坑 ⚠️
- `noteCount` = **划线/高亮条数**（`/book/bookmarklist` 可导出内容）；`bookmarkCount` = **书签**（阅读位置，不导出）。
- 增量同步签名**用 `noteCount`**：`Book.wereadBookmarkCount` 存上次同步的 noteCount，每次 sync 先拉 `/user/notebooks`（**`lastSort` 游标分页**，`hasMore` 控制）得到每本现值，**只有变化的书才重拉 bookmarklist**。修复了"老书新增划线同步不回来"，并大幅减少请求/发热。

### 4.4 Swift 协议动态派发坑
- 经 `any WeReadDataSource` 调用、希望走 Skill 覆盖实现的方法，**必须声明为协议要求 + 扩展提供默认实现**；只放在扩展里不会动态派发（Web 模式拿默认 nil，Skill 覆盖返回真实数据，如 `fetchNotebookCounts`）。

### 4.5 "加入日期" vs "阅读记录"
- 概念上 **加入日期 ≠ 一条 ReadingRecord**（想读没读的书也有加入日期）。"第一次阅读"对应 `startedReadingDate`。
- 但 WeRead 书 `enrichBook` 里 `addedTime = startReadingTime`（两者重合），所以详情页把"加入"作为**阅读时间线第一行展示**很自然（v0.81，纯展示，不改数据模型）。

### 4.6 网络与安全
- **SSRF 防护**：封面/简介抓取走域名白名单 + 仅 https（覆盖从 og:image 抓到的 URL）。
- **豆瓣限流**：`DoubanRateLimiter`（等待上限 30s，避免陈旧预约卡死）+ 分源延迟日志。
- 批量补全保持顺序执行；普通网页补全保留 2s 间隔以控制来源站点 QPS，AI 调用本身耗时较长，不再额外固定 sleep（429 仍按 `Retry-After` 或退避策略处理）。
- **AI 凭证**：API Key 只进 Keychain，不写 UserDefaults、日志、测试 fixture 或仓库；配置页重新打开也不回显明文。
- **AI Endpoint**：只允许无 credentials/敏感查询凭据/fragment 的公网 HTTPS；查询参数仅放行 `api-version`，其余一律拒绝，避免未知凭据明文进入 UserDefaults。生产请求前解析 DNS，阻断本机、私网、链路本地、保留地址、数值 IP、IPv4-mapped IPv6 和跨主机重定向。响应使用最多 2 MB 的有界内存分块缓冲，超限立即取消并在解码前拒绝。事实字段必须逐字段带非 Endpoint 自身来源，未通过身份/类型/来源验证的一律不写入。
- **AI 连接测试**按平台和模型选择探针。百炼北京的 `qwen4-max` 使用原生多模态生成接口，并在平台返回的 `search_info.search_results` 中检查有效外部 URL。显示「模型未返回可验证的联网检索证据」时，可先核对模型 ID 和北京 Endpoint，再重测。其他兼容端点沿用各自的验证逻辑。 [连接测试实现](PersonalLibrary/PersonalLibrary/Services/Enrichment/AICompletionClient.swift)
- **AI 输入预算**：事实字段按类型同时限制显示字符、Unicode scalar 和 UTF-8 字节；Prompt 用明确的不可信数据边界包裹书籍内容，最终 HTTP 请求体限制为 256 KB，避免异常存量数据无限放大请求或被当作系统指令。
- **AI简介**：必须基于联网调研来源，建议目标为 1000–1100 个非空白字符，安全上限为 3000 字；结构完整、来源有效的精炼正文不会因低于目标字数被拒绝。正文须无 Markdown/模板/截断，且不得与已有简介连续重合 40 字。综合情况、主题与写法、阅读体验、推荐与延伸是写作方向而非逐项必填内容；对比或扩展阅读可自然写入正文，不要求 `comparison_books` 等独立结构化元数据，也不因其缺失或残缺拒绝整篇简介。验证失败最多携原因重试一次，仍失败则留空。
- **AI 截断恢复**：事实检索关闭深度思考，按 4096 → 8192 输出 token 扩容，两次尝试共享同一个 60 秒阶段 deadline，第二次只获得剩余预算；AI简介保持深度思考，百炼使用 `thinking_budget=4096` 与 `max_completion_tokens=12288 → 16384`。客户端读取 `finish_reason`，截断内容绝不写入；`NSURLError -1005` 自动重试一次。简介提示词仍以 1000–1100 字为建议目标，验证只拒绝超过 3000 字的异常长文。
- **响应与请求放大防护**：普通豆瓣/Goodreads/Open Library/Google Books 响应也使用 5 MB 流式上限，超限时在继续缓冲前取消；豆瓣书名回退最多检查 5 个合法建议。AI简介先执行 3000 字及独立 Unicode scalar/UTF-8 字节上限，再做滑动窗口重复分析；AI 事实字段使用相同的多维资源预算，最终请求体超过 256 KB 时不发送。
- **归档隐私边界**：微信读书自动同步不会再把已归档书籍送入普通补全、AI简介或划线拉取队列；即使书在入队后由用户或 CloudKit 并发归档，也会在 AI 与划线外部调用前重新读取持久层状态并安全跳过。
- **并发提交边界**：批量与微信 AI 在外发前、返回提交前分别使用新 SwiftData context 重读；返回结果按最新草稿 rebase，手工编辑优先，归档/删除 fail-closed。微信同步由服务统一持有可取消的核心 Task，自动、登录后和手工同步共用同一取消入口。
- **AI 网络固定边界**：AI 请求使用 Network.framework 只拨号到本轮 DNS 校验通过的数值 IP，同时保留原 hostname 做 TLS SNI、证书与 HTTP `Host` 校验；同源重定向逐跳重新解析并固定，连接故障转移也只限于同一批已验证地址。该传输不支持 PAC/HTTP 代理、HTTP/2/3 或自动内容解压，VPN Fake-IP 兼容性仍须真机验证。
- **目录封面 DNS。** 只有固定书目主机或已知图片主机格式，且系统解析结果全部位于 `198.18.0.0/15` 时，才按域名向阿里公共 DNS 查询 A 记录。查询使用 HTTPS、固定公网地址及域名证书校验，仅接受响应中沿目标别名链取得的公网地址。图片下载和每跳重定向继续执行原有地址、TLS 和大小检查。任意导入的其他主机、混合答案以及私网地址不会触发备用解析。 [选路规则](PersonalLibrary/PersonalLibrary/Services/Enrichment/AIEndpointPolicy.swift) · [HTTPS 解析](PersonalLibrary/PersonalLibrary/Services/Enrichment/HTTPDataClient.swift)

### 4.7 「一次性结果」不能承载「持续筛选范围」⚠️

- 症状（v0.60 修）：高级搜索勾「已取消收藏的书」拿到结果后，在首页搜索框输入文字，**已归档的书一本也搜不出来**。
- 根因：范围只靠一次性的 `advancedSearchResults: [Book]?` 表达，而 `recomputeFilteredBooks` 的每个分支都无条件 `filter { !$0.isArchived }`。`onChange(of: searchText)` 清掉该数组后，范围**静默退回「未归档」**，于是输入文字变成在未归档集合里匹配。
- 对策：范围提升为持续状态 `@State archivedScope`（由 `AdvancedSearchView` 回调一并传回）；`searchText` 变化只丢弃一次性结果、**保留范围**；切书架才视为离开。
- **通则：凡是"视图当前在看哪个集合"这类语义，必须用独立的状态变量表达，不能用某次查询的结果数组兼任** —— 结果数组会被各种 `onChange` 正常清理，范围却会跟着一起丢。
- 附带教训（同一 bug 的第二层）：条幅原先只在 `advancedSearchResults != nil` 时显示，一输入文字就消失 → 用户既看不出当前范围、也没有退出出口。**特殊范围态必须常驻可见且可退出。**
- 排查方法论沉淀：先用 Core Data 变更日志（`ACHANGE.ZCOLUMNS` 位图 ↔ `ZBOOK` 列序）确认**写入侧无辜**（`isArchived` 写入事件数与归档书数 1:1、`ZBOOK` 零 delete），再回头查读取侧，避免了在写入路径上白挖。多代备份横比（归档数只增不减）也是有效的排除手段。

### 4.8 去重判定必须带 `bookType` 维度 ⚠️

- 症状（v0.60 修）：库里已有某 ISBN 的**电子书**（微信读书导入）时，扫同一本书的**纸质版**被判「ISBN 重复」，直接 `return`，纸质书加不进去。
- 根因：`ISBNDuplicateChecker.findExisting` 只比 ISBN、不看载体。而"实体书 + 微信读书电子版都收"是常态用法 —— 库里实测已有 **69 组**同 ISBN 跨载体并存，全是经 Excel 导入/微信读书同步进来的，**唯独扫码这条路被堵死**。
- 讽刺的是 `WeReadSyncService.findExistingBook` 早就按 `bookType` 区分并注明「防止电子书和纸质书混淆」—— **同一个语义在两条路径上实现不一致**，同步路径想到了，扫码路径没有。
- 对策：`findExisting` 增可选 `bookType`（默认 `nil` 保持旧行为），只有"同 ISBN + 同载体"才算重复；新增 `findOtherEditions` 用于"你已有电子书版"的温和提示（**放行不拦截**）。
- **通则：ISBN 在本库不是唯一键，`(isbn, bookType)` 才是。** 新增任何按 ISBN 查重/匹配的逻辑，先问一句"跨载体怎么办"。
- ⚠️ **该改动引入过一次更严重的回归（v0.60 → v0.62 修）**：原实现有两条路径（先 `#Predicate` 精确匹配走数据库、覆盖全库；未命中再用 `fetchLimit = 500` 捞取做归一化兜底）。合并成 `matchingBooks` 时只保留了带 500 上限的那条 → 真实库 2742 本带 ISBN 的书里，**位次靠后的 ~82% 扫码一律判"不重复"**，已存在的书被重复添加。
  - **通则一：查重/匹配必须下推到数据库 `predicate`，不能"捞一批到内存再过滤"。** 任何 `fetchLimit` 都不该决定正确性——它只该用于分页/性能，绝不能用在判定路径上。
  - **通则二：删除一条看似冗余的分支前，先证明它冗余。** 当时提交信息写的"结果不变"是错的：两条路径的**覆盖范围不同**（一条全库、一条前 500）。
  - **通则三：小数据量测试测不出上限类 bug。** 原有测试只插 1–2 本书，永远碰不到 500 边界。已补 `ISBNDuplicateLargeLibraryTests`（填充 2800 本 ≈ 真实规模、目标书放最末）。**凡是代码里出现常量上限，测试就必须造出超过该上限的数据。**
- **同 ISBN 不等于同一本书**：套书各卷常共用一个 ISBN（实测：张居正第二/三/四卷同 ISBN、曾国藩 1/2/3 同 ISBN、余罪单册与全集同 ISBN）。**任何"按 ISBN 清理重复"的脚本都必须连书名一起比，否则会误删不同卷。**

### 4.9 筛选条件叠加会把要找的东西藏起来

- 归档视图（已取消收藏）**忽略** `paperOnly` 纸质书筛选。原因：归档里电子书占多数（实测 15 电子 / 10 纸质），而该视图的用途是"找回某一本具体的书"，按载体预筛只会让用户以为书丢了（真实案例：《惊呆了！哲学这么好》是电子书，开着纸质书筛选就永远看不到）。
- **通则：回收站/找回类视图，少叠加隐式筛选。** 若坚持叠加，必须在 UI 上显式说明"N 本被隐藏"，否则就是静默丢结果。

### 4.10 全局静态状态的测试要用纯函数

- `syncLockPreventsDoubleTrigger` 断言全局 `WeReadSyncService.isSyncing == false`，在并行全量跑时随机失败：Swift Testing 的 `.serialized` **只保证 suite 内串行，suite 之间仍并行**，别的 suite 正在 `sync()` 持锁时该断言就翻（碰这把锁的 8 个 suite 里它是唯一没加 `.serialized` 的）。而且它并未真正验证判定逻辑，只是读了个环境值。
- 对策：照 `shouldAutoSync` 的既有做法抽纯函数 `shouldProceed(isSyncing:skipLockCheck:)`，**并让 `sync()` 的实际 guard 走它** —— 保证被测的就是生产用的判定，而不是一个平行实现。
- **通则：测判定逻辑就抽纯函数 + 显式入参；断言全局可变状态的环境值必然 flaky。**
- 后续复查（v0.63）纠正了上面的归因：**真正的隐患不是那把同步锁** —— 20 处 `sync()` 里 19 处传了 `skipLockCheck: true`，压根不碰锁。跨 suite 污染源实际是两个：
  - **`AppLogger.currentMode`**（UserDefaults 支撑的进程级全局）：3 个用例改全局模式 + 断言共享 `FileLogger` 的**整文件内容**。改模式会非确定性影响并行 suite 的日志行为；`.verbose` 期间并行 suite 涌出 perf/debug，叠加 2MB 轮转可能把断言要找的 marker 挤出文件。→ 抽 `shouldLog(level:mode:)` / `shouldLogPerf(mode:)`，`log()`/`perf()` 的 guard 走它们，用例改为纯函数真值表。
  - **`syncWithoutLogin`**：唯一不传 `skipLockCheck` 的调用，且删共享 Keychain 的 `wereadCookieKey`。→ 给已有的 `MockWeReadDataSource` 加可配置 `connected`，用"未连接的 mock"表达未登录，不碰 Keychain 与锁。
- **通则：判断 flaky 根因时，先统计"到底哪些调用真的碰了那个全局态"，别凭 `.serialized` 标记推断。** 标记的存在往往只说明有人怀疑过，不代表它是真凶（这里 7 个 suite 的标记都不是必需的）。
- **通则：UserDefaults 支撑的属性就是进程级全局态**，测试改它等于改整个测试进程的行为，`.serialized` 无法约束（该 trait 只管 suite 内）。

### 4.11 其它约定
- 发布时在 `project.yml` 调整 `MARKETING_VERSION`，运行 `xcodegen generate`，更新本纪要和标签指针后推送。App 的 `Info.plist` 从 `$(MARKETING_VERSION)` 取值。 [发布步骤](CLAUDE.md#versioning)
- 所有 `#Preview` 用 `inMemory: true` 容器。
- 阅读状态机：unread/idle → reading → finished（或 paused/dropped）；记录阅读会自动更新 `currentPage` 并可能自动转状态。

---

## 5. 设备问题诊断手段（本次排查沉淀，很有用）

真机性能/崩溃问题可**离线**分析，不必盲猜：
- 拉应用沙盒数据：`xcrun devicectl device copy from --domain-type appDataContainer --domain-identifier com.example.PersonalLibrary --source "Library/Application Support/PersonalLibrary.store"`（连 `-wal`/`-shm`）。
- 用 `sqlite3` 直接量字段大小：如 `SELECT SUM(LENGTH(ZCOVERIMAGEDATA))...`，定位是哪类数据撑大了库。
- 拉崩溃/诊断日志：`--domain-type systemCrashLogs --source /`，看 `.ips`：
  - `bug_type 309` + `FRONTBOARD 0x8BADF00D` = **看门狗杀**（主线程超时）；看 triggered thread 栈定位卡点（本次卡在 `SwiftData…performAndWait`）。
  - `bug_type 145` = 磁盘写入过量；`JetsamEvent` = 内存压力（看进程 RSS）。
- 偏好开关存活检测：拉 `Library/Preferences/<bundleid>.plist`，`plutil -p` 查标志位（如迁移完成标志）。
- `xctrace` 看不到设备 ≠ 设备没连；`devicectl` 能 install/copy 即可用上述手段。

---

## 6. 版本演进时间线（按里程碑）

- **v0.722（2026-12-28）** 修复跨上下文保存阅读记录、微信书库归属和阅读时长累加，补齐 Excel 往返、封面请求与备份恢复边界。 [修复与回归](docs/reviews/2026-12-28-v0721-handoff.md)
- **v0.721（2026-12-27）** 恢复扫码查书后按 AI 可用性接续补全。手动补全与批量工具仍使用设置中的方式。
- **v0.72（2026-12-27）** 新增与编辑统一补全入口，批量执行分为纸质书和电子书。组合批次按各阶段完成标记续查，ISBN 查重兼容不同载体混用带连字符和纯数字的写法。


- **起步**：藏书 CRUD、扫码、书架/统计 Dashboard 重构、微信读书同步大修（状态/匹配/书架/性能）、批量评分、安全加固、测试、CI/CD、滚动性能优化（节流封面/防抖/缓存）。
- **v0.5–0.6**：iCloud Drive 整库备份/恢复；作者/出版社维护（多值拆分）；后台同步实时进度；统一同步控制（接管后台同步、单一停止按钮、可取消）；导入完成 UX + 自动开启同步；自动同步（12h）；**同步历史记录**；默认 Skill 模式。
- **v0.7**：README/回顾性 PRD；批量补全性能调优（burst→并发→最终顺序 2s、跳过 Google Books）；豆瓣限流 + 分源延迟日志；系统指标日志（verbose）；设置页显示版本号。
- **v0.71–0.76**：`startedReadingDate` 估算标记持久化 + 一致化；备注防抖(800ms) + 竞态修复；`doubanURL` SSRF 防护；`ModelContext` 移出热循环（内存/发热）；`DoubanRateLimiter` 30s 上限。
- **v0.78**：**微信读书增量划线同步**（`/user/notebooks` 的 noteCount 驱动，只在划线数变化时重拉划线）。
- **v0.79**：**详情页备注卡顿根治 + 封面缩略图化 + 一次性迁移**（库内封面 139MB→75MB，消除看门狗崩溃/内存压力）。
- **v0.80**：上述两功能合并上线。
- **v0.81**：加入日期并入阅读时间线（纯展示）。

> 以下按实际 tag 号（tag 序列已于 commit 7f7183e 重排对齐）：

- **v0.57**：数据备份导出改为真正的 XLSX（Objects2XLSX）。
- **v0.58**：标签去重（启动一次性合并同名标签）+ 四处打标签 UI 统一为 `TagSelectionEditor`。
- **v0.59**：**首页搜索保留「已取消收藏」范围**（见 4.7）。
- **v0.60**：**扫码添加不再被同 ISBN 的其它载体拦住**（见 4.8）+ 归档视图忽略纸质书筛选（见 4.9）+ 同步锁测试 flaky 修复（见 4.10）。
- **v0.61**：归档视图找回已取消收藏的电子书（`7f2ed34`，见 4.9）。
- **v0.62**：修复大库下查重漏比 —— `fetchLimit=500` 让 2742 本里位次靠后的约 82% 不参与比对（`5bb722a`，见 4.8）。
- **v0.63**：备份恢复不再丢 WAL 里未 checkpoint 的改动（`d483691`）；消除生产/测试双份筛选逻辑；CI 干净 checkout 修复（`0c3531b`）。
- **v0.64**：**「AI介绍」字段 + 一次性回填 2853 条**（`343b671`）—— 详情页展示、编辑页可改、Excel 第 32 列（AF）；真机实测 2853 条全命中。详见第 9 节 v0.64 小节。
- **v0.65**：数据备份页新增「**导入 AI介绍**」（`03e115b`）—— 可按 xlsx 批量回填已有书籍，只补空值、绝不新增书。
- **v0.66**：**豆瓣简介只抓到折叠版的 bug**（`97379e0`）—— 删掉重复解析器，正文不再被截断在约 400 字（见 9.2）。
- **v0.67**：**「从备份恢复」「从 Excel 导入」点了没反应的 bug** —— 三个 `.fileImporter` 挂在同一个 `List` 上，SwiftUI 只让最后一个生效（见第 9 节第 9 行）。同轮完成 **AI介绍 全量重写 2897 条**（工具链见 `.claude/skills/ai-book-intro/` 与 `tools/ai_intro/`）。
- **v0.68（2026-09-25）**：发布统一普通/AI 智能补全、AI 配置与微信读书 AI简介；包含 3000 字上限、后台连续性、豆瓣跨版本译者、AI JSON/身份校验和多格式出版日期及历史迁移修复。对应实现提交 `76d41e6`、`84daed6`、`e6bf307`；需求、设计、实现与验证记录见 `docs/superpowers/specs/2026-09-19-ai-enrichment-upgrade-design.md` 和对应实施计划。
- **v0.69（2026-11-02）**：发布来源装饰/合著身份兼容、无新增字段状态、出版信息补查与百炼来源绑定（`9ba9cc2`），以及 AI 补全身份校验误拒、无效重写、具体差异提示与微信读书同步循环修复（`de62bd5`）。真机《不绝文脉》AI补全 144.6s 无结果 → 66.7s 补全译者与 AI简介；615 个单元/集成测试与 3 个 UI 测试通过。详见第 9 节第 14–22 行与规格第 25–28 节。
- **v0.70（2026-12-27）**：修复连续扫码和异步补全串书、编辑与新增保存、微信连接与轮询、封面预览与后台下载、恢复目录清理及 Excel 往返校验。AI 补全详情可按实际采用的字段打开网页来源。
- **v0.71（2026-12-27）** 扫码后可自动补书目与封面，核对同 ISBN 九册套书的长短题名。百炼 `qwen4-max` 生成简介时绑定原生检索来源，并把部分成功、可保存字段和简介重试入口显示在同一张表单。手选封面时长按页面空白会忽略此次操作。 [单本实测与 TDD 回归](#v071-实测与回归)

- **v0.68 开发记录（2026-09-20）**：智能补全升级为统一原子能力；普通来源固定为豆瓣 → Goodreads → Open Library，新增豆瓣译者、AI 设置/模型列表/证据闸门、AI简介、独立及批量 AI 按钮，并接入微信读书自动同步。批量保持顺序执行；普通来源每本间隔 2 秒，AI 批量不另加固定等待。
- **v0.68 开发记录（2026-09-21）**：修复 qwen3.7-plus 深度思考挤占输出空间导致事实与 AI简介残缺 JSON；新增结束原因识别、分档预算、-1005 重试，并取消逐段字数死限。该阶段曾使用 900–1200 字闸门，随后已由下方“3000 字与 Unicode 资源修订”取代。模拟器真实生成《大一统的制度密码》约 128 秒通过。
- **v0.68 开发记录（2026-09-21 安全收口）**：归档微信书不再进入自动 AI/划线队列，并在耗时调用后复查归档状态以关闭 TOCTOU 窗口；普通元数据响应改为 5 MB 流式上限，重定向仅允许同主机、同端口 HTTPS；豆瓣书名回退最多检查 5 个候选；AI简介在高成本重复窗口分析前先执行资源上限（当时为 1200 字，现为 3000 字）；AI 阶段截止改为不等待底层取消完成的真正硬截止，事实检索的 4096 → 8192 重试共用一个 60 秒总预算。
- **v0.68 开发记录（2026-09-21 AI简介语义修订）**：综合情况、主题与写法、阅读体验、推荐与延伸仅作为生成方向，不再强制每段命中特定关键词或覆盖全部要点；相似书比较与扩展阅读改为可选，并移除 `comparison_books` 结构及其书名、理由和独立来源闸门，避免辅助信息不完整时拒绝整篇有效简介。
- **v0.68 开发记录（2026-09-21 AI简介长度修订）**：移除 900 字最低验收门槛；1000–1100 字仅作为生成建议，结构完整、来源有效的精炼正文直接采用。该阶段的 1200 字上限已由下一条修订放宽到 3000 字。
- **v0.68 开发记录（2026-09-21 AI简介 3000 字与 Unicode 资源修订）**：按产品要求把 AI简介安全上限放宽为 3000 个非空白显示字符，1000–1100 字建议目标不变；同时增加 Unicode scalar、UTF-8 字节和 256 KB 最终请求体上限，阻断组合附加符绕过而不改变正常中文字数语义。
- **v0.68 开发记录（2026-09-22 后台连续性）**：修复添加/编辑页 `onDisappear` 在切后台时误取消 AI 补全；添加、编辑和批量补全统一申请短时后台额度。补全中禁止下拉关闭和保存，明确取消仍有效；552 个单元/集成测试与 3 个 UI 测试通过，模拟器真实 Home→返回场景通过，并已覆盖安装到“多洛霍夫”iPhone 14 Plus。
- **v0.68 开发记录（2026-09-22 补全结果语义与出版日期）**：《人生问答》事实响应为完整 `status:error` 时不再伪装成整本书“未找到”，而是在同一阶段预算内重试并最终按协议拒绝；提示词明确已核实书籍但字段缺失时返回 `status:ok` 与空 `fields`。出版日期解析兼容豆瓣常见的 `yyyy-M` / `yyyy-M-d`，修复《大一统的制度密码》`2026-8` 以及同类日期被丢弃。
- **v0.68 开发记录（2026-09-22 AI简介身份与空字段审计）**：《人生问答》的完整副标题不再被误判为另一本书；有效输入 ISBN 现在要求 AI简介响应返回等价 `matched_isbn`，同时保留作者匹配并只放宽明确冒号形成的副标题。真机只读审计确认空页数/定价多数来自上游缺值或尚未运行普通补全，空出版日期中另有旧版非补零日期解析留下的历史数据；详见实施计划 6.9–6.10。
- **v0.68 开发记录（2026-09-23 出版日期解析与历史迁移）**：`PublicationDateParser` 统一兼容纯年、非补零年月日、点号/斜杠/中文/英文月份、Excel `yyyy.0` 和全角点号/斜杠，Excel 导入改为复用同一路径。启动迁移仅修复能确定还原的 5–6 位异常年份（如 `20239 → 2023-09-01`），无法恢复已为 `nil` 的历史空值。最终 570 个单元/集成测试（80 suites）和 3 个 UI 测试通过，模拟器与 iPhone 14 Plus 构建成功，并已覆盖安装到真机。
- **v0.69 开发记录（2026-11-01 AI补全慢与同步循环）**：真机加 AI 分阶段计时日志定位：单次 AI简介生成 60–100s 是固有成本，叠加身份校验误拒（国籍前缀、冒号副标题）与无效重写使《不绝文脉》144.6s 一无所获；修复后 66.7s 补全译者与 AI简介。另查出微信读书同步因后台断网被判致命失败而无法记录同步时间，形成回前台即全量重跑的循环。`de62bd5`；615 个单元/集成测试与 3 个 UI 测试连续两次通过，代码审查与安全审查通过，已装 iPhone 14 Plus。

---

## 7. 未来扩展点

- iCloud 同步：SwiftData + CloudKit（容器已留 `.automatic` 分支）。
- 书架管理 UI（增/改/删书架）。
- 可选：对迁移后仍有空闲页的 store 做一次性 VACUUM（纯回收磁盘，非性能必需）。
- 封面入口已收敛到 `CoverImageProcessor`，后续若加新来源，复用即可。

## 8. 已知技术债（审计记录，暂不处理）

- **大列表 body 内重算（性能，低优先）**：`AdvancedSearchView.results` 与 `StatisticsView` 的 `totalPagesRead`/`totalMinutesRead` 在 body 求值时过滤/求和全量数据。当前库规模（~2300 本）实测无感（recompute ~16ms），统计主体已做后台缓存。待藏书量上万、出现可感卡顿时，再把 `results` 改为 `@State + onChange` 触发、把两个小计入缓存。属预防性优化（YAGNI），暂不动。
- **enum 中文 rawValue 存库（国际化前置，中风险迁移）**：`BookType`/`ReadingStatus`/`AddSource` 用中文 rawValue（"正在读"/"纸质书"）直接作为 SwiftData 持久化 key。`AddSource` 已有一次兼容补丁（"导入"→"文件导入"）。只要不改字面就不影响运行；一旦要改文案或做多语言，需写数据迁移把存量中文值转为稳定英文 key + 加 `displayName` 显示层。迁移高风险（改错会损坏存量藏书状态），留待真有国际化需求时专项设计。

---

## 9. 修复追踪表（v0.59–v0.722，2026-08-09 ~ 12-28）

记录各版本集中排查的问题。每行给出 **症状 → 版本 → commit → 根因 → 防护测试**，
细节见第 4 节对应小节。查历史时从这张表入手，比翻 git log 快。

| # | 症状（用户可见） | 版本 | commit | 根因一句话 | 防护测试 | 详情 |
|---|---|---|---|---|---|---|
| 1 | 高级搜索勾「已取消收藏」后，一在首页输入文字就一本都搜不到 | v0.59 | `6a7bbb6` | 范围只靠一次性结果数组承载，`onChange(of: searchText)` 清掉它时范围一起丢 | `BookListFilterArchivedScopeTests` | 4.7 |
| 2 | 已有电子书时扫同一本书的纸质版，被判「ISBN 重复」加不进去 | v0.60 | `bab432a` | 去重只比 ISBN、不看 `bookType`（库里实测 69 组同 ISBN 跨载体并存） | `ISBNDuplicateCrossTypeTests` | 4.8 |
| 3 | 已取消收藏的电子书在归档视图里看不到（以为书丢了） | v0.61 | `7f2ed34` | `paperOnly` 在归档视图仍生效，而归档里电子书占多数（15 电子/10 纸质） | `BookListFilterArchivedScopeTests` | 4.9 |
| 4 | **已存在的书又被重复添加**（《我已经没有烦恼了》）| v0.62 | `5bb722a` | ⚠️ #2 的回归：合并查重分支时只留下带 `fetchLimit=500` 的那条，2742 本里位次靠后的 ~82% 不参与比对 | `ISBNDuplicateLargeLibraryTests`（填充 2800 本、目标放最末） | 4.8 |
| 5 | 从备份恢复后，最近的改动没了 | v0.63 | `d483691` | 备份写出了 `.plbackup-wal`，恢复却从不读回 → WAL 里未 checkpoint 的改动静默丢失 | `BackupWALSidecarTests` | — |
| 6 | 全量测试偶发失败（非用户可见） | v0.60 / v0.63 | `0880221` `4b03a8e` | 测试断言/改写进程级全局态（`isSyncing`、`AppLogger.currentMode`、共享 Keychain），`.serialized` 只管 suite 内 | `SyncLockDecisionTests`、`AppLoggerLevelDecisionTests` | 4.10 |
| 7 | 导出的书单里空字段全都显示成 `"34"`（ISBN／总页数／微信读书ID 等） | v0.64 | — | ⚠️ **误报，App 无 bug**：App 写出的是真正的空串 `<si><t></t></si>`；那份 xlsx 被外部工具改写时，把空串换成了它自己的 sharedString 索引号 —— 31 列布局下空串正好落在索引 34，于是显示 "34" | `空字段往返后仍为空`、`批量导出时空字段依然全空` | 9.1 |
| 8 | **书籍简介/作者简介被截断**，尾部是 `...` 加一行 `(展开全部)` | v0.66 | `97379e0` | 两套豆瓣解析器不一致：`ISBNLookupService` 取「内容简介」后第一个 `<div class="intro">`，而豆瓣把它放在 `<span class="short">` 里（约 400 字折叠版）；正确的 `DoubanDescriptionFetcher` 优先取 `<span class="all hidden">`。完整正文本就在同一份 HTML 里 | `DoubanCollapsedIntroTests` | 9.2 |
| 9 | **数据备份页「从备份恢复」「从 Excel 导入」点了完全没反应**（「导入 AI介绍」正常）| v0.67 | `8647239` | 三个 `.fileImporter` 全挂在同一个 `List` 上，SwiftUI 只让**最后一个**生效，前两个静默失效。判据很干净：「从 Excel 导入」用的是完全合法的 `.xlsx` 类型也照样弹不出来 → 问题在挂载位置与顺序，不在 `allowedContentTypes`。修法是三个 importer 各自挂到对应的 Button 上 | `testDataBackupFilePickersAllPresent`（UI 测试，已验证在修复前失败、修复后通过）| 9.3 |
| 10 | AI简介被字数或内容方向强制校验拒绝，切到后台后补全停止 | v0.68 | `76d41e6` | 旧合同把写作建议当必填闸门，页面消失又误触发取消；现采用 3000 字上限并持有短时后台租约 | `AIIntroductionContractTests`、`EnrichmentEntryIntegrationTests` | 实施计划 6.2、6.5 |
| 11 | 《大便书（纪念版）》译者没有补出 | v0.68 | `84daed6` | 豆瓣精确版本缺译者且标签外冒号干扰解析；身份核验后仅借用其他版本译者 | `ISBNLookupEnrichmentTests` | 实施计划 6.6 |
| 12 | 《人生问答》提示 invalid JSON 或书名与作者不匹配 | v0.68 | `84daed6`、`e6bf307` | 完整非成功 JSON 被误分类，副标题被全等比较误拒；拆分状态，并以 ISBN 与作者约束副标题兼容 | `AIEnrichmentContractTests`、`AIEnrichmentServiceTests`、`AIIntroductionContractTests` | 实施计划 6.7、6.9 |
| 13 | 出版日期为空，或 Excel 导入后变成异常年份 | v0.68 | `84daed6`、`e6bf307` | 非补零等格式不兼容且 Excel 使用独立解析；现共用 UTC 解析器并定向迁移异常非空日期 | `BookDraftTests`、`PublicationDateMigrationTests`、Excel 导入回归 | 实施计划 6.8、6.11 |
| 14 | 《文化中国的青春岁月》来源 ISBN 一致但书名/作者验证失败 | v0.69 | `9ba9cc2` | 来源标题含上下卷及宣传尾句，合著作者以多空白分隔且含署名后缀；只在 ISBN 和已知作者匹配时兼容来源装饰，不改用户数据 | `ISBNLookupEnrichmentTests`、`AIEnrichmentContractTests`、`AIIntroductionContractTests` | 规格第 24 节、实施计划 6.13 |
| 15 | 《南怀瑾的最后100天》普通/AI 补全无结果被误解为身份失败 | v0.69 | `9ba9cc2` | Goodreads 同 ISBN/作者标题末尾 `(增订版)(精)` 未被兼容；豆瓣已匹配但无新增字段被误标验证拒绝。增加锚定装帧兼容和 `noNewFields` 状态，保留字段证据与重试边界 | `ISBNLookupEnrichmentTests`、`AIIntroductionContractTests`、`AIEnrichmentServiceTests`、`EnrichmentCoordinatorTests` | 规格第 25 节、实施计划 6.14 |
| 16 | 普通来源缺字段后，AI 合法空/部分结果使出版信息检索提前结束 | v0.69 | `9ba9cc2` | 出版社上下文及替代查询策略缺失；首轮合法响应立即结束。对未拒绝的空日期/页数/定价补查一次，共用原两次/60 秒预算，累积事实与拒绝，不猜填冲突 | `AIEnrichmentServiceTests`、`AIEnrichmentContractTests` | 规格第 26 节、实施计划 6.15、南怀瑾出版元数据核查 |

| 17 | 出版信息补查后仍为空，模型错误否认真实 ISBN 或编造来源 URL | v0.69 | `9ba9cc2` | 真机搜索列表显示复杂单消息让检索偏向作者；分离合同与图书查询，百炼官方事实请求改用平台搜索编号绑定，定价明确带币种字符串；不迁移其他 endpoint 的凭据 | `AICompletionClientTests`、`AIEnrichmentServiceTests`、`AIEnrichmentContractTests` | 规格第 27 节、实施计划 6.16 |
| 18 | 《不绝文脉》AI补全很慢（144.6s）且什么都没补上 | v0.69 | `de62bd5` | 身份不匹配后仍"带失败原因重写"（身份是固定输入，重写必然再失败，真机 3 次重写 0 次挽回），白耗一次完整 AI简介生成；改为身份不匹配直接结束 | `introductionIdentityMismatchDoesNotRetry` | 规格第 28 节 |
| 19 | 译著（作者「[美] 艾恺」）AI 身份校验误拒 | v0.69 | `de62bd5` | 作者归一化只去标点，`[美] 艾恺`→`美艾恺` ≠ `艾恺`；改为去掉前置国籍/朝代标注与中文名后的外文原名括注（整名在括号内、拉丁姓名后括注不剥离） | `authorMatchingIgnoresNationalityAndForeignNameAnnotations`、`authorAnnotationStrippingKeepsRealNameComparison` | 规格第 28 节 |
| 20 | 事实检索返回《不绝文脉：芝大中华文明课》被拒，界面只显示 `验证拒绝: identityMismatch` | v0.69 | `de62bd5` | 事实检索沿用精确书名，AI简介却已接受 ISBN 锚定的冒号副标题；错误以 `String(describing:)` 显示枚举名。改为事实检索在 ISBN 等价且已知作者一致时接受冒号副标题；提示指出具体差异项及两侧取值，并按字段标注"未采用" | `retrievalAcceptsColonSubtitleAnchoredByISBN`、`identityMismatchDescribesTheDifferingField`、`factIdentityMismatchIsRecordedOnRequestedFields` | 规格第 28 节 |
| 21 | 微信读书每次回到前台都重跑全量同步 + AI补全（单份日志 49 次） | v0.69 | `de62bd5` | App 退后台时 AI 请求被断开（`NWError` POSIX 57/53），旧分类把未识别的 `NWError` 当致命失败 → 写 `result.error` → `lastSyncDate` 只在无 error 时更新 → 同步时间停在 10-08。改为 `NWError`（TLS 除外）可重试；AI 中止改记 `aiStopReason`，不阻止记录同步时间 | `networkDropIsRetryable`、`tlsFailureStaysFatal`、`syncCompletionIgnoresAIStopReason` | 规格第 28 节 |
| 22 | 全量测试偶发失败（非用户可见） | v0.69 | `de62bd5` | `publicationFollowUpDeadlinePreservesFirstFacts` 只给 100ms 事实预算，全量并行负载下首轮即超时（原代码复现 2/2）；放宽为 1s、延迟客户端 10s，语义不变 | 该测试本身 | — |
| 23 | 真机版安全与代码审查的 5 项安全问题和 11 项功能问题 | v0.70 | `ca6ffb6` | 跨异步等待的书目身份、连接、下载、持久化和数据交接边界缺少校验 | 表单、批量、微信、启动、备份与 Excel 集成回归和 Skill 密钥 UI 测试 | [逐项审查与修复记录](docs/reviews/2026-12-27-installed-app-security-and-code-review.md) |
| 24 | 扫码命中后只填入部分书目，单本补全仍可能缺封面 | v0.71 | `6764d4e` | 扫码查询结束后原先未接续 AI，单本补全也未启动目录取图 | `aiFollowsScannedMetadataAndCover`、`enrichmentFindsMissingCover` | [扫码表单测试](PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) |
| 25 | 《小动物学历史》有封面却提示找不到 | v0.71 | `6764d4e` | 目录下载器拒绝虚拟 DNS 地址，旧界面将连接受限显示为无匹配图片 | `resolvesPublicAddressForRequestedName`、`explainsCatalogResponse` | [下载与提示回归](PersonalLibrary/PersonalLibraryTests/CoverDownloadBoundaryTests.swift) |
| 26 | 《福尔摩斯探案全集》长短题名均可能报「书名不一致」 | v0.71 | `6764d4e` | 来源把版式和整套数量附在不同位置，身份匹配误拒同 ISBN、同作者的整套书 | `acceptsMatchingSetInformation`、`setTitlesPreserveEditionAnchors` | [简介契约测试](PersonalLibrary/PersonalLibraryTests/AIIntroductionContractTests.swift) |
| 27 | 《春天存留》已填日期与封面，简介报 JSON 结构错误 | v0.71 | `6764d4e` | 兼容接口可返回本轮未能检索的有效 JSON，原服务将非成功状态统一归为结构错误 | `bindsIntroductionSourcesToNativeSearch`、`explainsRejectedIntroductionToReader`、`scanShowsSavableFieldsAfterIntroductionFailure` | [服务与来源回归](PersonalLibrary/PersonalLibraryTests/AIEnrichmentServiceTests.swift) |
| 28 | 手选封面时长按空白处误选站点图标 | v0.71 | `6764d4e` | 旧逻辑从命中元素的整个子树取首图，命中页面容器时也会取图 | `picksOnlyThePressedSearchImage`、`bingImageSearch` | [封面搜索回归](PersonalLibrary/PersonalLibraryTests/PersonalLibraryTests.swift) |
| 29 | 另一载体精确命中 ISBN 后漏判本载体 | v0.72 | `v0.72` | 精确查询在载体筛选前结束兜底查找 | `mixedISBNFormatsFindRequestedEdition` | [ISBN 去重](PersonalLibrary/PersonalLibrary/Services/BookService.swift) |
| 30 | 从传统切到组合后未补 AI 缺项 | v0.72 | `v0.72` | 传统与 AI 阶段共用候选门槛 | `combinedResumesAfterTraditional` | [批量策略](PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift) |
| 31 | 在旧详情页保存阅读记录覆盖已同步的资料 | v0.722 | `v0.722` | 旧上下文写回了整本书的快照 | `keepsConcurrentBookChanges` | [阅读记录回归](PersonalLibrary/PersonalLibraryTests/ReadingRecordEntryTests.swift) |
| 32 | 导入极大阅读和听书时长时退出 | v0.722 | `v0.722` | 两段秒数在转为时长前相加可能超过整数范围 | `importedDurationUsesNonnegativeComponents` | [微信导入回归](PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |

2026-09-26《南怀瑾的最后100天》补充截图后已复现上述两个来源误报；AI 成功空事实结果改为“已匹配，暂无可补全字段”。抓取的豆瓣页没有出版日期、页数和定价，Goodreads 结构化页数为 0；不把来源缺字段归咎于日期解析。随后通过手机内只读诊断复现并修复检索方向及来源绑定，两次真实调用均返回日期与人民币定价（见 6.16）；模型页数 376 与另一书店 356 的差异仍需实书核实。Open Library TLS 失败仍按可重试处理。

同轮的工程改进（非用户可见 bug）：

- **`d483691`** 消除生产/测试双份筛选逻辑：`BookListFilter.apply`/`matches` 原先只有测试在调用，生产 `BookListView` 用自己的一套 —— 测试全绿也不保证生产正确。现已统一走同一批判定函数。
- **`0c3531b`** CI 自 2026-05-25 起失败并被手动禁用，查出**两个独立故障**：① GitHub 账单/额度（job 压根没启动，需在 Billing & plans 处理，代码改不了）；② `Config.xcconfig` 被 gitignore 排除，干净 checkout 上 `xcodegen` 直接失败 —— **这个坑同时影响任何 fork 本项目的人**。已修 ②，并加 `paths-ignore`/tag 限定/`concurrency`/`workflow_dispatch` 降低 macOS runner（10× 计费）消耗。

### v0.64 新增功能（非 bug 修复，2026-08-13）

`343b671` **「AI介绍」字段 + 一次性回填**。用户在 App 外为每本书整理了一段结构化介绍，
放在旧导出 xlsx 的最后一列（AF）。

- `Book.bookIntroduction`（optional → SwiftData 轻量迁移，`Schema` 未改，无 migration plan）
- 详情页只读展示（复用 `descriptionSection`），编辑页「描述」区可编辑
- 随包资源 `Resources/BookIntroductionSeed.json`（2853 条 / 3.33 MB）+ `BookIntroductionSeeder`：
  首启按 **微信读书ID → ISBN → 书名+作者** 顺序匹配，命中多本就都写，**只补空值、绝不新增书**，
  `UserDefaults` 键 `book_introduction_seed_v1_done` 保证只跑一次
- **真机实测**：`seed 2853 条，更新 2854 本，未匹配 0 条`（更新数 > 条数是因为一对重复书共用同一 ISBN 键）
- Excel 第 32 列（AF）表头为「AI介绍」，导入端保留旧表头「书籍介绍」兜底，
  否则 0.64 之前导出的文件会静默丢这一列

### v0.65 新增功能（非 bug 修复，2026-08-13）

`03e115b` **数据备份页「导入 AI介绍」**。v0.64 的 seed 只在首启跑一次，之后新加的书
没有补 AI介绍 的路径：启动回填被 `UserDefaults` 键锁死，而「从 Excel 导入」走的是
`insert` 新建书，拿它导会造出一堆重复书。故补一个只回填、不新增的入口。

- `ExcelImportExportService.parseIntroductionEntries(data:/from:)`：只读
  书名/作者/ISBN/微信读书ID/AI介绍 五列（复用 `buildColumnMap`/`getCellValue`），
  兼容旧表头「书籍介绍」；介绍为空或一个匹配键都没有的行跳过；CRLF 归一为 LF
- 匹配与写入直接交给已有的 `BookIntroductionSeeder.backfill` —— 匹配顺序与
  「只补空值、绝不新增书」的语义**一行未重写**
- 结果同时进弹窗（文件 X 条 / 更新 Y 本 / 未匹配 Z 条）与 `AppLogger`（category `IntroImport`）
- 使用流程：导出书单 → 在 Excel 的 AI介绍 列填新书 → 导入 AI介绍

### 9.1 「34」误报的排查经过（别再挖第二遍）

现象：用户那份 `书单导出_20260812_含书籍介绍.xlsx` 里，所有空字段读出来都是字符串 `"34"`
（127 行的 ISBN、2328 行的微信读书ID 等）。最初误判为 `XLSXWriter`／Objects2XLSX 写空串的 bug。

**结论：不是 App 产生的。** 判据（按 TDD 先写复现测试 → 没复现 → 再 dump 原始 XML 对证）：

| | 空单元格指向的 sharedString |
|---|---|
| 当场新导出（32 列） | `[35] <si><t></t></si>` ← 真正的空串 |
| 用户那份（31 列） | `[34] <si><t>34</t></si>` ← 文本就是 "34" |

31 列布局下空串落在索引 34，加一列后后移到 35 —— 索引与假值完全对应，说明是**导出之后**
某个改写工具把空串替换成了自身索引；该文件 `docProps` 显示最后由 Microsoft Excel for Mac
于 2026-08-12 16:32Z 保存。

**真实规模复验**（2853 本 × 32 列，9755 条 sharedString）：解析条数 == 声明 `uniqueCount`；
「文本 == 自身索引」的条目 **0 条**；空串以唯一一条空文本正确存在；17 个本该全空的列 × 2853 行
出现的非空值 **0 个**。

**复现手法**（以后要再验就照这个来）：写个临时 `@Suite` 调 `exportBooks` 把 xlsx 落到 `/tmp`，
再用 python 解 `xl/sharedStrings.xml`（注意 `<si/>` 自闭合标签也要计入，否则索引整体错位，
我第一次就是这么误判的）+ `xl/worksheets/sheet1.xml`，检查上面三个特征。

seed 生成脚本已把 `"34"` 当空值过滤，所以那些假 ISBN／假微信读书ID 没有进入匹配逻辑。

### 9.2 折叠版简介的判据与一次重置事故（2026-08-14）

**判据**：豆瓣 `内容简介` 区块同时下发两份正文 —— `<span class="short">` 里是约 400 字的
折叠版（末尾 `(展开全部)` 锚点在 `<div class="intro">` **内部**，剥标签后成为正文的一行），
`<span class="all hidden">` 里是完整版。抓错节点的症状：简介长度集中在 391–406 字且尾部带该标记。
2026-08-12 的导出快照里 47 条图书简介 + 41 条作者简介命中。

**教训**：这是第二次因"同一件事两套实现"踩坑（第一次见 `d483691` 的筛选逻辑）。
本次直接删掉重复实现、把正确那套提为 `static`，而不是把修复复制第二遍。

**一次重置事故**：`resetEnrichmentForCollapsedIntros()` 最初用 `needs*Refresh` 过滤，
而该判定对**空简介也返回 true**，于是真机上标记了 **344 本**而非预期的约 88 本。
只动了 `lastEnrichmentDate` 时间戳，正文无损，但批量补全要多跑 250+ 本无用请求，
且原时间戳未备份、无法还原。已新增 `Book.hasCollapsedIntro`（只认折叠残留）并补测试锁住区别。
**教训**：一次性迁移的过滤条件要和函数名表达的语义严格对齐，宁窄勿宽 —— 迁移只跑一次，跑错没有第二次机会。

**验证结果（2026-08-15）**：v0.66 装真机后跑批量补全，简介恢复为完整正文，问题闭环。

### 9.3 同一视图挂多个 `.fileImporter` 只有最后一个生效（2026-09-01）

**症状**：数据备份页点「从备份恢复」和「从 Excel 导入」完全没反应 —— 不弹文件选择器、不报错、
无日志。同页的「导入 AI介绍」正常。

**根因**：三个 `.fileImporter` 都挂在同一个 `List` 上（`DataBackupView.swift` 原 `:132/:143/:153`），
SwiftUI 只让最后一个（AI介绍）生效。第三个 importer 是 v0.65 的 `03e115b` 加的 —— 也就是说
**加第三个入口的那次提交，静默弄坏了前两个**，而当时没人点恢复所以没发现。

**判据（这条最省时间）**：「从 Excel 导入」用的是完全合法的 `.xlsx` 类型，照样弹不出来 →
问题在 modifier 的挂载位置与顺序，不在 `allowedContentTypes`。
反过来，两个 `.sheet`（备份分享、导出分享）同层却都正常，所以**不能笼统说"presentation modifier 同层必冲突"**，
`.fileImporter` 是特例。

**修法**：三个 importer 各自挂到对应的 Button 上（不同视图各挂一个即不冲突），
参数与回调逻辑不动，+31/−31。

**防护测试**：`PersonalLibraryUITests.testDataBackupFilePickersAllPresent` —— 依次点三个按钮，
断言系统选择器的「取消／Cancel」出现。**已验证它能抓住这个 bug**：把 `DataBackupView.swift`
还原成 HEAD 版本后测试失败（报「点『从备份恢复』后文件选择器没有出现」），改回修复版即通过。
这是本仓库第一个真正验证过判别力的 UI 测试（此前只有启动 smoke test）。

**顺带留下的一个未验证隐患**：`allowedContentTypes: [UTType(filenameExtension: "plbackup") ?? .data]`
里的 `?? .data` 是**死代码** —— `project.yml` 从未声明 `.plbackup` 类型，而
`UTType(filenameExtension:)` 对未注册扩展名返回动态 UTI（`dyn.*`）而不是 nil，兜底永不触发。
真机实测能正常选中 `.plbackup` 并恢复成功（iOS 把磁盘文件解析成同一个动态 UTI，两边对得上），
所以**当前不影响功能**，未改。若将来选择器出现「文件是灰的选不中」，从这里查。

### 遗留事项（下次接手先看这里）

- [ ] **AI 致命失败时是否继续同步其余书的划线**（2026-11-01 待决策）：现为整轮中止（测试 `AI 致命失败完成当前书划线后中止后续微信同步` 锁定该设计）。同步循环修复后，若 API Key 失效，后续书要等 12 小时下一次同步；可选方案是致命失败后只跳过 AI、继续同步。
- [ ] **书名带宣传语的书仍身份不匹配**：如《杜甫的红衣（全网活人感历史小说的神来之作）》（微信平台书、无 ISBN）。需先在该书上跑一次 AI智能补全，从日志的具体差异提示确认 AI 返回的书名再设计；注意不能把「（上）」「（第二卷）」之类分卷标注当成宣传语。
- [ ] **同步循环修复的真机复现**：单元测试已覆盖；真机上可手动同步、在 AI 阶段锁屏 10–20 秒，检查日志为可重试失败且 `weread_last_sync_date` 更新。
- [x] **仅填 ISBN 的 AI 补全已接入。** v0.70 的表单与服务回归覆盖了无书名时按 ISBN 查到同版本、填入有据字段的路径。具体 ISBN 可查到哪些字段仍取决于来源。 [回归用例](PersonalLibrary/PersonalLibraryTests/AIEnrichmentServiceTests.swift)
- [ ] **恢复远端 CI。** 2026-12-27 核对工作流状态为 `disabled_manually`。历史账单情况见本节的工程记录。重新启用后还需用一次运行确认结果。
- [ ] **重复数据未清理**：v0.60–v0.62 期间手动扫码添加的书可能有重复（已知《我已经没有烦恼了》）。⚠️ **不要按 ISBN 批量清理** —— 套书各卷共用 ISBN（张居正第二/三/四卷、曾国藩 1/2/3、余罪单册与全集），必须连书名一起比。建议手工删。
- [x] ~~344 本待重抓简介~~ **已完成（2026-08-15）**：v0.66 装机后跑过 数据维护 → 批量补全，用户确认简介已变为完整正文，`(展开全部)` 残留消失。若之后又出现该标记，说明豆瓣页面结构变了，按 9.2 的判据重查。
- [x] 已移除随包的私人简介目录及启动回填。已有简介可通过「更多 → 数据备份 → 导入 AI简介」手动回填。
- [ ] **旧表头兜底何时可以去掉**：`ExcelImportExportService.legacyIntroHeaders`（「AI介绍」「书籍介绍」）只为读取历史导出文件而存在，等确认不再需要导入历史文件即可删。
- [ ] UI 回归尚缺「归档范围 + 输入文字」的组合。现有用例覆盖启动、添加书、文件选择器、本机存储提示和微信 Skill 密钥输入。 [UI 测试](PersonalLibrary/PersonalLibraryUITests/PersonalLibraryUITests.swift)

### 本轮沉淀的排查手法（可复用）

- **先证"写入侧无辜"再查读取侧**：用 Core Data 变更日志定位字段位图（`ACHANGE.ZCOLUMNS` ↔ `PRAGMA table_info(ZBOOK)` 列序），统计某字段的写入事件数与当前行数是否 1:1、有无 delete 记录。问题 #1 靠这招排除了写入路径，没白挖。
- **多代备份横比**：同一字段在几代 `.plbackup` 里的计数趋势（只增/有减）能快速判断是"丢数据"还是"没写进去"。
- **灌真实数据到模拟器走查**：`xcrun simctl get_app_container` 拿沙盒路径 → 覆盖 `PersonalLibrary.store` → 跑 XCUITest 驱动真实 UI。问题 #1 的修复就是这样在 2872 本真实数据上确认的。
- **上限类 bug 必须造超限数据**：问题 #4 躲过旧测试的唯一原因是测试只插 1–2 本书。凡代码里有常量上限，测试数据量就必须越过它。

---

## 10. 内部工具：AI介绍 批量重写管线（2026-08-31 ~ 09-01）

> 本节记录历史字段名和离线流程；当前 App 的用户可见名称为「AI简介」。该离线管线不属于 2026-09-20 新增的 App 内 AI 智能补全，也不应被后者修改。

**不是 App 功能**，是一套离线工具，用来把 `Book.bookIntroduction`（Excel 第 32 列「AI介绍」）
从 v0.64 那批模板货全量重写成人写的介绍。App 侧不需要任何改动 —— 成品经
「数据备份 → 从备份恢复」或「导入 AI介绍」进库。

### 构成

| 位置 | 作用 |
|---|---|
| `.claude/skills/ai-book-intro/SKILL.md` | 怎么跑（九步流程、两条轨道、踩过的坑） |
| `.claude/skills/ai-book-intro/PROMPT.md` | **写作契约** —— 唯一的质量标准，含《平面国》标杆样板与反面样板 |
| `.claude/skills/ai-book-intro/AGENT_TASK.md` | 派给单个批次 agent 的任务卡 |
| `tools/ai_intro/pipeline.py` | 九步流水线：`archive`→`clear`→`export-batches`→（生成）→`ingest-text`→`merge`→`write-db`→`checkpoint`→`verify`→`export-xlsx`→`publish` |
| `tools/ai_intro/validate.py` | 纯函数校验器（篇幅、结构、抄袭、占位符、模板句、书名、重复 pk） |
| `tools/ai_intro/test_validate.py` | 57 条测试，两端都锁：标杆样板必须过、真实模板垃圾必须被打回 |

### 本轮结果

2897 / 2904 本（99.8%），字数 625–998、均值 794（标杆样板 694）。7 本联网也查不到，
按契约写成 `[资料不足]` 合法留空。`verify` 通过：只有 `ZBOOKINTRODUCTION` 变了，
`ZBOOKDESCRIPTION`（豆瓣简介）/`ZAUTHORDESCRIPTION`（作者简介）/封面/阅读进度全部 0 行差异。

### 铁律（违反会造成不可逆损失）

- **原始 `.plbackup` 绝不改**，所有操作在 `work.sqlite` 副本上做，`original.sqlite` 留作比对基准。
- **按 `Z_PK` 写回，不要按 ISBN 匹配** —— 套书各卷共用 ISBN（张居正、曾国藩、余罪都是），
  按 ISBN 回填会一条介绍写到多本书上（v0.64 就出现过 2853 条写了 2854 本）。
- **`checkpoint` 不能省**：库是 WAL 模式，不 checkpoint 会留 `-wal` 边车，
  用户只传主文件时改动静默丢失（见第 9 节问题 #5）。
- **只碰 `ZBOOKINTRODUCTION` 一列**，另两个 description 字段是生成用的原料。

### 这轮踩的坑（下次直接看这里）

- **`WORKDIR` 硬编码在 `/tmp`，重启清空 → 丢了 40 批约 1000 段稿件**。
  Mac 死机重启后 `/private/tmp` 被系统清掉，`tmutil` 无快照（/tmp 不在 Time Machine 范围）。
  agent 只回报统计数字、正文从不进上下文（这是对的，否则撑爆编排层），所以**稿件一丢就没有副本**。
  → 跑长批前把 `WORKDIR` 改到持久目录，或每完成约 10 批就 `export-xlsx` + `publish` 存增量。
- **agent 的完工汇报不可信**。多批报「写了 25 段、校验全部合格」而盘上根本没有文件，
  或报 25 段实际 15 段。成因多半是 API 流被截断后 harness 拿到残缺响应，不是故意编造。
  → **编排层每收一次汇报都要核盘**（`grep -c '^### ' text/batch_NNN.txt` 或跑 `merge`），
  不能转述 agent 的自报数字。
- **并发 12 路会集体挂**（同时 stalled + 超时），10 路较稳；19 路必挂。
- **派接手 agent 前先看文件 mtime**：没有完成通知 ≠ 已经死掉。两个 agent 并发 Edit
  同一份稿件会写出重复的 `### pk`，更糟的是用整文件 `Write` 覆盖会冲掉先写方的段落。
  → 接手提示里写死「只用 Edit 追加，绝不整文件 Write」。重复 pk 的检测已在 `2690d62` 补上。
- **subagent 的 toolset 里没有 `WebSearch`**（既不在工具表也不在延迟工具表），
  track B 的联网查证实际全部靠 `mcp__plugin_ecc_exa__web_search_exa`。
  Exa 并行两个查询会撞免费额度限流，**改串行即恢复**；`WebFetch` 打搜索引擎页返回无关内容，不能当回退。
- **最有效的查证入口是 ISBN，不是书名**：多本 `author` 为「未知」的书靠 ISBN 精确命中
  图书馆馆藏，拿到真实编者、出版社、年份甚至完整目录（有目录后写分节最稳）。
- **agent 会估错自己写了多少字**：某批以为在写 85 字/条，实测只有 59–73 字，整段掉到 682–714。
  → 任务卡要求它**用 `len(re.sub(r'\s','',正文))` 量**，而不是凭感觉估；
  并且要讲明「`ingest-text` 说合格只代表过了 600 闸门，不等于到了 700 目标」。

### 顺带查出的库内脏数据（建议人工抽查）

库里的豆瓣简介/作者简介**存在串书**，至少 7 条：`pk 2586`（挂 Nate Silver 的书，
简介却是 Claire Harman 写 Katherine Mansfield 的另一本）、`pk 2420`《盛世》（作者简介是陈冠中，
书籍简介是一部黑帮小说）、`pk 2714`（哈利·波特电子合集混进插画师 Jim Kay 的简介）、
`pk 2754`《一读就上瘾的逻辑学》（简介整段是心理学发展史）、`pk 2769`《范仲淹传》
（`ZAUTHOR` 是邢超、作者简介却是程应镠）、`pk 62`、`pk 1160`。
这几段正文都改按 `title + author + publisher` 三项互证的那本书写、只用可靠公共事实。
另有几处顺带查出的库内错值：`pk 589` 作者应为「沈寂」（库里写「沉寂」）、
`pk 1196` 应为 1985 年学林出版社（库里 year=1999）、`pk 568`《现代汉语词典》
库里 1982 实为印次（初版 1978-12）。

### 续跑/补写的正确姿势

从 iCloud 的成品 `.plbackup` 复制成 `work.sqlite`、原始备份复制成 `original.sqlite`，
**不要再跑 `archive` / `clear`**（会清掉已完成的介绍），直接
`export-batches --only-empty` 重新切批。重新切批后批次号会重排，
旧的 `text/batch_NNN.txt` 会和新的 `in/batch_NNN.json` 对不上 —— 先把旧稿件挪走备份。

## 当当接入记录（2026-11-23 起，随 v0.70 发布）

用户要求增加当当作为扫码与普通补全来源。普通顺序为豆瓣 → 当当 → Goodreads → Open Library；扫码顺序为豆瓣 → 当当 → Open Library → Google Books → Goodreads。复用 `DangdangLookupService` 和 `HTTPDataClient`，不增加 Book 字段。优先自营，第三方定价不自动采用；在优先证据级内检测候选出版日期/页数冲突并留空（有自营则只比较自营，否则比较第三方）。真实候选提取来源侧 ISBN，移动页字段缺失时允许从原页题名核实号码，不拿请求 ISBN 自证。默认1970-01-01日期和1页不写入。需求、验证约束见 `docs/superpowers/specs/2026-11-23-dangdang-source-design.md`。

验证：2026-11-23 完整构建与630项单元/集成/UI测试通过（3项UI），新增12条当当回归。模拟器真实联网查询9787547878620取得《解球II：伊斯灵顿战术室》，临时探针1项通过；日常测试不依赖外网。未发布或安装手机。

2026-11-24 正式审查与最终验证：Standards、Spec 两个独立方向复核通过。修复自营候选出版日期/页数冲突未检测、桌面访问错误被移动回退掩盖、简介推荐书 ISBN 被误当成当前商品凭据；补齐合法正文包含验证字样与移动 ISBN 为“无”的边界回归。当当现有17条测试方法。全量发现既有 AI 超时测试立即观察取消标记存在时序竞争，改为最多1秒等待并保留原取消断言，生产代码不变。最终完整 build + test 通过：632项单元/集成 + 3项UI，共635项、0失败、0跳过。报告见 [当当代码审查](docs/reviews/2026-11-24-dangdang-code-review.md)；仍为未提交、未发布改动。

2026-11-26 真机安装：按用户要求，通过有线连接将包含当当接入的0.69开发版覆盖安装到“多洛霍夫”iPhone 14 Plus（iOS 27.2）。当前改动Swift源码与11月24日通过测试、审查的v4快照一致；临时工程真机签名build成功，codesign校验通过。沿用`com.joe.PersonalLibrary`应用标识，手机安装前为0.68，安装后核实为0.69，并成功启动。未卸载旧应用，未提交或发布；本次未手动测试摄像头扫码。
