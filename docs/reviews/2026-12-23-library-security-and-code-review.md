# 私人图书馆安全与代码审查

2026-12-23 · 基线 `630cd5be` · 分支 `feat/ai-book-intro-regeneration`

## 2026-12-25 修复记录

下方 P1/P2 表保留 12 月 23 日的审查基线。本轮按正常读写入口写回归测试，在合成书库和受控网络响应上观察旧行为失败，再修改实现。

| 范围 | 修复后的行为与验证 |
|---|---|
| 私人书单与 AI | 已移除随包简介种子、启动回填和真实测试表，并在构建配置中排除旧资源路径。合成工作簿仍能导入译者、出版社和 ISBN。AI 简介只使用书目资料，测试确认请求中没有个人备注标记、评分键和备注键。[资源及笔记回归](../../PersonalLibrary/PersonalLibraryTests/PersonalLibraryTests.swift) · [AI 请求](../../PersonalLibrary/PersonalLibraryTests/AIIntroductionContractTests.swift) |
| 单文件备份和恢复 | 将一次近期编辑和 2 MB 无网络来源封面写入真实磁盘测试库，只转移分享返回的文件，新库可读回最新页码和相同封面。恢复先在独立目录校验，下次启动才切换。空文件和启用候选库时的读写错误都保留原库，旧格式主文件与同目录 WAL 可以一起恢复。[恢复回归](../../PersonalLibrary/PersonalLibraryTests/LibraryBackupTests.swift) |
| 详情页备注和远端划线 | 详情页只保存实际编辑，在同一 context 按顺序写入。回归在真实 SwiftUI 详情页打开超过 5,000 字的备注、退出后重新读取。微信划线单独保存，权威远端结果可更新和清空。旧版无法自动分辨来源的备注逐字保留，XLSX 用独立列往返两类内容。[详情页回归](../../PersonalLibrary/PersonalLibraryTests/PersonalLibraryTests.swift) · [划线回归](../../PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |
| 微信同步与手选导入 | 书目用随机标识绑定连接。只有该连接曾见过的书，才可根据其完整书架按缺失归档。旧书要在本次书架上出现后才建立归属。重新登录建立新连接，相同平台书可分别保存两份进度和划线。缺分组、计数不符、分页、重复和无效条目均不能授权归档。手选只导入勾选的书，封面只处理本次新增且仍然有效的记录。精确远端 ID 优先，ISBN 或书名作者只能关联同载体、尚未绑定的唯一候选。[书架判定](../../PersonalLibrary/PersonalLibrary/Services/WeReadDataSource.swift) · [同步回归](../../PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |
| 登录、会话和封面请求 | 断开或更换凭据会取消旧请求，旧响应失去写 Cookie 和更新账号状态的资格。Web 登录统一检查 HTTPS 和主机，并只选取必要会话字段。Skill Key 通过验证后才持久化。写钥匙串失败会上报错误，删除失败后重新启动也会继续拒用旧凭据。匿名封面请求逐跳校验公网 HTTPS 目标，在读取期间限额。列表和启动刷新获取封面、HTML、搜索 JSON 时也保留原域名白名单并分别限额。按书目身份缓存本地封面，验证了同名版本隔离与封面变更后的失效。[登录与会话](../../PersonalLibrary/PersonalLibraryTests/ExternalBoundaryTests.swift) · [封面传输](../../PersonalLibrary/PersonalLibraryTests/CoverDownloadBoundaryTests.swift) · [列表与缓存](../../PersonalLibrary/PersonalLibraryTests/CatalogCoverFetchTests.swift) |
| 工作簿和日志 | 书单及 AI 简介入口在打开文件、实际展开和解析行及字符串时分别限额，超出预算时原库保持原样。导入使用服务自己的 context，导出先从界面模型提取值。日志首次安装默认只记录警告和错误，动态文本在写盘前隐藏。升级清理旧版固定命名的原始日志和分享副本，保留同目录用户文件。[工作簿回归](../../PersonalLibrary/PersonalLibraryTests/WorkbookSafetyTests.swift) · [日志实现](../../PersonalLibrary/PersonalLibrary/Services/FileLogger.swift) |
| 启动迁移、封面和存储状态 | 已完成的迁移随书库保存，取消或持久化失败可重试。轻量迁移覆盖旧模型，合法的微型离线 PNG 按原字节保留。设置读取当前容器能力，本地构建和 iCloud 配置状态各自显示。[迁移测试](../../PersonalLibrary/PersonalLibraryTests/LibraryMigrationTests.swift) · [设置页 UI 测试](../../PersonalLibrary/PersonalLibraryUITests/PersonalLibraryUITests.swift) |
| 批量 AI 和 ISBN 输入 | 多个维护页实例共用一个任务，重复启动只发起一批。ISBN 查询、扫码和封面回调写回前核对当前书目与用户编辑，迟到的结果保留后输入的字段和手选封面。[批量回归](../../PersonalLibrary/PersonalLibraryTests/EnrichmentBatchTests.swift) · [添加页回归](../../PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) |
| 阅读记录 | 跨日期倒序补录只追加历史记录，保留较晚的进度和手工状态。同日补录保留较高页码，正常完读按所选日期落库。只读存储上的失败不会留下半条记录，同一表单可重试。[阅读记录回归](../../PersonalLibrary/PersonalLibraryTests/ReadingRecordEntryTests.swift) |
| 离线简介工具 | 历史 SQLite 工作副本写入前在同一事务核对整批身份，重复主键、错书、不同书库标识或缺少旧批次依据会取消整批。旧合并文件从同目录的原始批次获取身份，导出公式形态的用户文本时显式写为文字单元格。用旧 SQLite 加 WAL 以及带附件的新归档验证了离线处理和交付流程。[离线工具回归](../../tools/ai_intro/test_write_db.py) |

原私人 JSON 与旧测试表保存在仓库根目录下被 Git 忽略的 `本机私藏/`。其中 `可导入的AI简介.xlsx` 可在「更多 → 数据备份 → 导入 AI简介」选取，已逐行核对 2,853 条记录。改动作用于后续构建。原种子和旧测试表仍可从已有 Git 提交读取，已分发的旧安装包也不受本次修改影响。只收到主文件的旧备份无法补回当时未分享的 WAL 或封面。

最终合并工作区以 Xcode 27.3、iOS 26.5 模拟器完成 `build analyze test`。结果包记录 712 项通过、0 项失败，包括 708 项 Swift 单元及集成测试和 4 项界面测试。另建 Release 模拟器包，核对其中没有私人简介目录或工作簿。离线 Python 测试 69 项全部通过，Ruff 和 `git diff --check` 通过。7 项依赖第三方网站的契约测试未执行。微信真实账号、在线 AI 服务、真机摄像头及 CloudKit 未作端到端实测。

仍待处理的 P2 是统计页的缓存刷新和阅读时长口径。修改评分、归档等操作不改变图书数量时，汇总仍可能滞后。手工记录和微信累计时长的展示也需另行明确。

## 项目和审查范围

这是一个 iOS 17+ 的个人藏书与阅读记录应用。藏书、书架、统计、更多四个入口共用一个 SwiftData 容器。六个模型分别记录图书、书架、标签、阅读会话、导入历史和同步历史。书目可手动录入、扫码识别、从 XLSX 导入，或从微信读书的 Web 会话和 Skill API 同步。工程用 XcodeGen 生成，两个直接 Swift 包依赖是 CoreXLSX 和 Objects2XLSX。[应用入口](../../PersonalLibrary/PersonalLibrary/ContentView.swift) · [存储容器](../../PersonalLibrary/PersonalLibrary/Services/StorageManager.swift) · [工程定义](../../PersonalLibrary/project.yml)

补全服务先将记录变为 `BookDraft`，普通查询按豆瓣、当当、Goodreads、Open Library 顺序补缺。已配置的 AI 可继续核实事实字段、生成缺失的 AI 简介，结果经过书目身份和来源校验。批量和微信同步在写回前重新取记录。设置里的 iCloud 选项还取决于签名能力，当前工程禁用了 iCloud entitlement。仓库另有一个面向历史数据库副本的 Python 简介整理工具。[协调器](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentCoordinator.swift) · [写回策略](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift) · [离线工具](../../tools/ai_intro/pipeline.py)

清点了基线的 131 个跟踪文件，含 77 个应用 Swift 文件、14 个单元及集成测试文件、1 个 UI 测试文件。沿数据流审查了录入和编辑、SwiftData 的写入边界、阅读统计、微信登录和同步、网络取书及封面、AI 配置和请求、备份、XLSX、随包资源、日志、Python 工具与 CI。对真实书单衍生资源仅报告字段与汇总数量。优先级按可能损失的信息、触发是否属于正常操作、能否恢复判定。后文 P1 建议优先于发布处理，P2 可作为独立修复。

## P1 · 有数据损失或阅读隐私暴露的正常路径

| 发现 | 触发条件及影响 | 修复与验收 |
|---|---|---|
| 实际藏书目录随 App 分发 | 发行目标包含从个人书单导出的简介种子。已在本次构建的 App 包内确认该文件，计 2,853 条记录，含 525 个微信书目 ID，其中 41 个标示用户导入书籍。即使接收者的书库为空，整份目录也在包里。另有与种子重合的真实记录存在于 Git 跟踪的测试表，含阅读状态、评分和备注。[资源来源与字段](../../PersonalLibrary/PersonalLibrary/Services/BookIntroductionSeeder.swift#L6) · [工程资源路径](../../PersonalLibrary/project.yml#L28) · [测试数据入口](../../PersonalLibrary/PersonalLibraryTests/PersonalLibraryTests.swift#L644) | 将个人数据迁为用户主动选择导入，测试表换为合成记录。验收时检查发行包内容及测试夹具，并单独清点已有分发版本和仓库访问范围。 |
| 分享的备份不自包含 | 主数据库与 WAL 分开复制，复制 WAL 出错会被忽略，分享面板只交付主文件。尚在 WAL 中的最新提交、SwiftData 外置保存的本地封面可能无法带到新设备。备份成功提示并未验证恢复内容。[主库与 WAL](../../PersonalLibrary/PersonalLibrary/Services/BackupService.swift#L80) · [分享](../../PersonalLibrary/PersonalLibrary/Views/Settings/DataBackupView.swift#L164) · [封面存储](../../PersonalLibrary/PersonalLibrary/Models/Book.swift#L64) | 生成一致的单文件快照或归档，收齐外置资源，把复制错误作为失败。用一次近期编辑和无网络来源的封面，验证分享到新容器后逐项可读。 |
| 恢复失败可能同时损失原库 | 恢复前有用户确认，但应用在原容器使用期间先删除现有库文件，再复制所选文件。来源不可读、空间不足或文件不兼容时没有回滚，成功路径也要用户手动重启。[替换顺序](../../PersonalLibrary/PersonalLibrary/Services/BackupService.swift#L125) · [入口和确认](../../PersonalLibrary/PersonalLibrary/Views/Settings/DataBackupView.swift#L174) | 先在临时目录打开并验证备份，关闭原容器后切换。保留原库和附件直至新库重新打开成功。兼容老备份时明确告知可恢复的范围。 |
| 查看长备注会截短原文 | 详情页载入已有备注，离开时自动保存。保存函数先取前 5,000 字再与原文比较，即使没有输入，也会将旧长备注或划线覆盖为截短文本。[初始化、退出与写入](../../PersonalLibrary/PersonalLibrary/Views/Books/BookDetailView.swift#L263) | 比较未加工的原值，仅在用户主动编辑后保存。用长备注打开并退出，重新读取后应逐字相同。 |
| 微信划线和手写备注相互覆盖 | 两者共用 `Book.notes`。远端划线更新成功且非空时，格式化后的全文替换本地手记。远端清空时却只更新计数，旧划线继续显示。[手记保存](../../PersonalLibrary/PersonalLibrary/Views/Books/BookDetailView.swift#L296) · [划线写回](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L795) | 分开保存两类内容。迁移时保留旧原文，验收手写笔记与远端新增、删除划线能同时成立。 |
| 不完整的远端书架会批量归档本地藏书 | 两种 provider 遇到缺少 `books` 的成功响应都可返回空数组。同步把远端缺失的本地关联书归档，下一次同步又跳过已归档项。普通网络错误会提前返回。该问题在解码成功但内容不完整时才发生。[Skill 解码](../../PersonalLibrary/PersonalLibrary/Services/WeReadSkillProvider.swift#L46) · [Web 解码](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L361) · [归档](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L536) | 明确区分完整书架、增量与无效响应。只根据同来源的完整快照或明确的删除事件归档，并保留用户归档意图。 |
| 勾选部分微信书后会继续导入全库 | 手选导入成功会自动开启全库同步并立即执行。其余未勾选的书随即可能入库，已配置 AI 时还可能进入补全流程。[选择后的动作](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadImportView.swift#L255) · [同步导入](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L509) | 手选导入只处理本次选中 ID。全库同步保留独立开关，验收只选一本时的书库变化和外部请求范围。 |
| 微信同步可能把两种版本关联为同一本 | 同 ISBN 或同名同作者查找接受任一电子书或有声书，也允许已经绑定其他远端 ID 的记录。命中后直接覆盖绑定，后续进度和划线会写入错误的版本。[候选匹配](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L1005) · [覆盖绑定](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L516) | 优先精确远端 ID，再按相同载体且尚未绑定的唯一版本匹配。有歧义时保留两个版本。 |

## P2 · 隐私、资源限制与数据一致性

| 场景 | 源码观察与处理方向 |
|---|---|
| 退出微信时仍有同步请求 | 自动同步可以创建独立 provider。断开连接清理当前凭证，但在途 Web 请求如收到更新 Cookie 的响应，可把旧会话写回 Keychain。建议断开时统一取消同步、使旧会话版本失效，验证新一轮请求必须重新连接。[自动同步](../../PersonalLibrary/PersonalLibrary/PersonalLibraryApp.swift#L220) · [断开](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadSyncView.swift#L290) · [更新会话](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L264) |
| 登录页的主机判定不一致 | WebView 使用临时数据存储和系统信任校验。导航、认证及 Cookie 收集却使用不同的字符串后缀或包含规则。建议统一使用明确的 HTTPS 主机与域标签边界，按名称收集必要的 Cookie。[登录处理](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadLoginView.swift#L127) |
| 同步封面会越过所选书籍范围 | 微信上新导入一本书即可触发全库缺封面查询，含归档项和 Excel 指定的地址。此下载器只要求初始地址为 HTTPS，等完整响应入内存才检查 10 MB。建议限定本次活动书目，重定向逐跳约束，读取中限额。[扫描候选](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L570) · [下载器](../../PersonalLibrary/PersonalLibrary/Services/BookService.swift#L92) |
| 默认详细日志保留书目和阅读轨迹 | 首次安装时缺失的整数设置返回 0，恰好代表详细模式。书名等信息可写入共享的 Documents 目录，并随原始日志导出。改正默认值，同时对正常级别及导出内容去标识。[默认值](../../PersonalLibrary/PersonalLibrary/Services/AppLogger.swift#L60) · [存放位置](../../PersonalLibrary/PersonalLibrary/Services/FileLogger.swift#L17) · [导出](../../PersonalLibrary/PersonalLibrary/Views/Settings/LogViewerView.swift#L170) |
| AI 简介可能携带私人笔记 | 已配置 AI 并生成简介时，请求包含可用的评分及最多 2,000 字备注。备注还可能包含同步回来的划线。设置页已有说明。本次又将说明前移到补全入口。建议后续让个人资料独立可选，普通书目简介默认只发送出版资料。[组装请求](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIIntroductionContract.swift#L201) · [设置说明](../../PersonalLibrary/PersonalLibrary/Views/Settings/AISettingsView.swift#L143) |
| 大 XLSX 可能在拒绝前占满内存 | 两个导入入口先整包读入再检查 10 MB 压缩大小，之后还要解析共享字符串和工作表。建议在文件读取和展开时分别限额，再限制行数及字符串大小，并验证导入失败后原数据完整。[书单导入](../../PersonalLibrary/PersonalLibrary/Services/ExcelImportExportService.swift#L40) · [简介导入](../../PersonalLibrary/PersonalLibrary/Services/ExcelImportExportService.swift#L141) |
| SwiftData 跨并发边界 | 文件导入把主视图的 ModelContext 传给另一个 actor 读写，导出也传递仍关联着 context 的模型。微信服务还有并发闭包捕获 ModelContext 和活模型的 Swift 6 警告。建议在持有 context 的执行器提取值快照或使用 ModelActor，跨边界只传值或持久 ID。[文件入口](../../PersonalLibrary/PersonalLibrary/Views/Settings/DataBackupView.swift#L248) · [读写](../../PersonalLibrary/PersonalLibrary/Services/ExcelImportExportService.swift#L94) · [微信导入](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L457) |
| 统计在同数量更新后仍显示旧值 | 统计缓存监听书本数量，改评分、归档、读完一本书时条数可能没变，汇总与点开的明细可能不一致。手工阅读会话构成的时长也没有计入微信累计时长。建议对参与聚合的字段变更重算，分别说明两种时长的来源和可能重叠。[缓存刷新](../../PersonalLibrary/PersonalLibrary/Views/Reading/StatisticsView.swift#L144) · [计算口径](../../PersonalLibrary/PersonalLibrary/Views/Reading/StatisticsView.swift#L116) |
| 补记往期阅读会改写现在的进度 | 记录本身用了所选日期，但当前页被无条件写成这次的结束页，读完时间取今天。建议按历史会话日期计算完读和最近进度，覆盖跨月和倒序补记。[保存逻辑](../../PersonalLibrary/PersonalLibrary/Views/Reading/AddReadingRecordView.swift#L67) |
| 本地存储可能显示为 iCloud | 当前工程禁用了相应 entitlement，但设置默认可选 iCloud。创建云容器失败会降级到本地，界面仍可提示多设备同步。应显示实际容器能力，并提供降级原因。[工程设置](../../PersonalLibrary/project.yml#L35) · [存储降级](../../PersonalLibrary/PersonalLibrary/Services/StorageManager.swift#L48) · [状态显示](../../PersonalLibrary/PersonalLibrary/Views/Settings/ImportExportView.swift#L98) |
| 迁移失败可能被标记为成功 | 部分启动迁移吞掉读取或保存错误，随后在设备 UserDefaults 写完成标志。恢复另一份较老数据库时，同一设备也可跳过迁移。建议成功持久化后按数据库记录进度，并保证失败可重试。[启动迁移](../../PersonalLibrary/PersonalLibrary/PersonalLibraryApp.swift#L76) · [封面迁移](../../PersonalLibrary/PersonalLibrary/Services/StorageManager.swift#L113) |
| 批量任务跨页面重复启动 | 任务句柄、运行按钮状态属于维护页实例。前一个批次离开页面后仍运行，返回新实例可能再启动一个批次。两次都可能调用计费模型。可将启动和停止交给共享的任务所有者，允许重新进入时接回已有进度。[维护页状态](../../PersonalLibrary/PersonalLibrary/Views/Settings/AuthorPublisherMaintenanceView.swift#L35) · [共享标志](../../PersonalLibrary/PersonalLibrary/Services/BatchEnrichmentState.swift) |
| 独立 ISBN 查询可覆盖后来输入的资料 | 添加页的条码扫描和「查询书籍信息」使用单独的流程。请求或封面下载返回后直接修改表单，等待期间改书名、ISBN 或封面时，旧结果仍可能覆盖后来输入。建议为这两个异步返回点校验本轮书目与字段基线。[ISBN 查询与封面写回](../../PersonalLibrary/PersonalLibrary/Views/Books/AddBookView.swift#L299) |
| 离线写库工具可能返回失败但已改库 | 写回按 SQLite 数字主键关联，先提交再校验命中数。选错工作副本或混用两批输入时会错配或部分提交。建议写入前核实数据库及书目身份，逐项校验并在同一事务内决定提交。脚本导出 Excel 的书目文本也应明确使用文本单元格。[离线写回](../../tools/ai_intro/pipeline.py#L647) · [脚本导出](../../tools/ai_intro/pipeline.py#L712) |

## 本次已改的 AI 补全体验

编辑页原先可以同时显示「已补全 1 个字段」和「验证拒绝：AI 服务返回了无效数据」。同一个状态覆盖了多种平台响应，旧截图不足以判断具体原因。本次改为显示实际写入表单的字段及已知来源，再说明失败发生于核实书目、补查出版资料或生成 AI 简介。若有部分结果，可先保存。平台未返回正文、响应格式不匹配、来源编号异常和 HTTP 请求被拒都有各自的原因。书目身份冲突与配置错误各自提示相应的操作。[平台响应](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AICompletionClient.swift) · [阶段诊断](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIEnrichmentService.swift) · [实际界面](../../PersonalLibrary/PersonalLibrary/Views/Components/EnrichmentFormSection.swift)

添加和编辑表单在结果返回前重新核对书名、作者和 ISBN，防止旧结果进入已改成另一书的表单。批量结果按实际保存本数统计，并区分失败、停止、跳过。以上 P1/P2 表记录的是需要单独处理的问题。[表单合并](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/BookDraft.swift) · [批量统计](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift)

模拟器示例使用真实的补全界面和合成书目。测试设定为豆瓣返回出版社、AI 回复没有正文，画面同时说明可保存的字段和未生成的简介。书目身份核验失败时，可以在「查询详情」展开查看冲突字段的库内值与候选值。[新版提示截图](2026-12-23-ai-enrichment-feedback.png)

## 工程与验证边界

AI 凭证存放在 Keychain，配置会绑定平台与目标地址。AI 网络层包含地址、重定向与响应大小约束。以上封面和登录发现来自其他入口，各处应按其实际调用的传输层评估。[凭证存储](../../PersonalLibrary/PersonalLibrary/Services/KeychainService.swift) · [地址策略](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIEndpointPolicy.swift) · [AI 请求](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AICompletionClient.swift)

本机工程解析到 CoreXLSX 0.14.2、Objects2XLSX 1.3.2、SimpleLogger 0.9.2、XMLCoder 0.14.0、ZIPFoundation 0.9.20。依赖使用兼容版本范围，解析锁位于被 Git 忽略的 Xcode 工程中。CI 也即时安装 XcodeGen。干净构建日后可能解析出不同版本。对当前跟踪文本做了常见密钥模式检查，未发现匹配。未核验历史提交、部署端、第三方服务、生产凭证、依赖公告或真机 iCloud 行为。[构建定义](../../PersonalLibrary/project.yml#L9) · [忽略规则](../../.gitignore#L4) · [CI](../../.github/workflows/ci.yml#L31)

Codex Security 托管扫描因当前检出与已登记的扫描历史不匹配而拒绝启动。本报告来自本地静态检查、独立源码复核和普通功能测试。数据损失结论沿源码路径确认，未对个人书库执行恢复、同步或清理实验。

最终工作区用 Xcode 27.3 执行了 `build analyze test`。iPhone 16 Pro、iOS 26.5 模拟器结果包记录 641 项通过、0 项失败，包括 638 项 Swift 单元及集成测试、3 项 UI 测试。7 项需要访问第三方网站的契约测试未纳入这次运行。截图所示组合以模拟平台响应验证，覆盖部分成功、错误所在阶段、字段来源和保存提示。离线 Python 工具另有 57 项 pytest 全部通过，Ruff 与 `git diff --check` 通过。[截图场景回归](../../PersonalLibrary/PersonalLibraryTests/EnrichmentEntryIntegrationTests.swift#L100) · [平台响应回归](../../PersonalLibrary/PersonalLibraryTests/AICompletionClientTests.swift) · [界面测试](../../PersonalLibrary/PersonalLibraryUITests/PersonalLibraryUITests.swift)
