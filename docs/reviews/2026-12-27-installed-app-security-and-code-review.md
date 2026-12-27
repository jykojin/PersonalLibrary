# 私人图书馆 0.69（1）安全与代码审查

2026-12-27 · iPhone 真机安装版本 · 分支 `feat/ai-book-intro-regeneration` · 最近提交 `630cd5b`，含安装时的工作区修改和新增文件。

**优先修两处串书。** 连续扫码会把第一本的资料留给第二本。批量 AI 补全期间更正 ISBN，已经核实过的旧版资料仍会被写到新版记录。这两项均用合成书目和实际业务代码离线复现。

| 审查范围 | 结果 |
| --- | --- |
| 安全与隐私 | 5 项。3 项中危、2 项低危。源码确认，未发现需要定为高危的证据。 |
| 代码正确性与功能规格 | 11 项。3 项 P1，6 项 P2，2 项 P3。P1 表示应优先修复的数据错误，安全严重度另计。 |
| 验证 | 两个合成场景共 11 个断言，7 个对照通过，4 个预期保护断言失败。Xcode Analyze 完成。安装前该版 739 项单元测试全部通过。 |

## 安全与隐私

| 严重度 | 当前行为、影响和触发条件 | 修复方向及源码 |
| --- | --- | --- |
| 中 | **旧微信书可能归到另一个读者。** 升级前没有连接标识的记录，只要与当前账号的书号、媒介相同且只有一个候选，就会被认领。两位读者都收藏同一本书时，后续同步可将乙的进度、划线写入甲原来的本地记录。已有明确连接标识的记录会隔离。未观察到上传甲的本地笔记。 | 区分已核实的账号归属和待确认记录。归属未知时另建记录，或由用户明确关联。[同步认领](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L468) · [划线写回](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L830) · [手动导入](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L455) |
| 中 | **微信导入预览跳过正式封面下载的边界检查。** 导入列表直接将服务返回的地址交给 SwiftUI `AsyncImage`。用户看到列表行即会触发加载。该入口没有执行常规下载器的公网目的地、重定向和大小检查，可能产生非预期请求或占用过多内存。未见预览请求携带微信凭据。 | 让预览复用现有受限下载器和缩略图处理，同时支持列表滚动取消。[预览](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadImportView.swift#L329) · [正式下载器](../../PersonalLibrary/PersonalLibrary/Services/BookService.swift#L99) |
| 中 | **已归档书仍可能被后台查封面。** 启动时只筛一次未归档、无封面的书。等待期间用户归档，排到该书时仍可能按旧书名或 ISBN 查询目录站。用户若已选本地照片，旧下载也可能将其覆盖。 | 在发请求前和写回前各读一次当前记录。核对身份、归档状态、来源和本地封面。[启动队列](../../PersonalLibrary/PersonalLibrary/PersonalLibraryApp.swift#L118) · [写回](../../PersonalLibrary/PersonalLibrary/PersonalLibraryApp.swift#L128) · [目录查询](../../PersonalLibrary/PersonalLibrary/Services/CoverFetchService.swift#L285) |
| 低 | **临时安全模式仍会启动微信自动同步。** 磁盘库打开失败、自动同步到期且微信已连接时，同步会使用临时空库。原库的归档标志不可见，远端仍在架的书在满足 AI 条件时可能重新送去补全。成功还会推进全局同步时间，重启后真实书库最多再等一个 12 小时周期。 | 只有成功打开活动持久库才允许自动同步或更新同步时间。[前台触发](../../PersonalLibrary/PersonalLibrary/PersonalLibraryApp.swift#L48) · [AI 调用](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L766) · [时间标记](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L854) |
| 低 | **微信读书 Skill 新密钥输入时完整可见。** 配置页使用普通文本框，旁观或共享屏幕时能看到正在输入的凭据。此问题限于新输入的值。 | 改用 `SecureField`。百炼等 AI 配置已有可参考的实现。[微信配置](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadSkillSetupView.swift#L19) · [AI 配置](../../PersonalLibrary/PersonalLibrary/Views/Settings/AISettingsView.swift#L73) |

## 代码正确性与规格

### P1 · 优先修复

1. **连续扫描不同 ISBN，会把上一本的字段保存到下一本。** 第一次查询得到 411 页和甲作者简介，第二本返回自己的书名、作者、出版社，但没有给页数和作者简介。实际表单留下 411 页和甲作者简介。当前的请求令牌能处理迟到的回复，却不清理已经采纳的旧字段。应按 ISBN 标记自动填入值，切换书目时清理仍属于旧来源的值，并保留可识别的手工编辑。测试应覆盖连续两次成功且第二次只返回部分资料。[字段合并](../../PersonalLibrary/PersonalLibrary/Views/Books/AddBookISBNForm.swift#L75) · [保存入口](../../PersonalLibrary/PersonalLibrary/Views/Books/AddBookView.swift#L441)
2. **批量 AI 回写时没有复核当前图书身份。** 测试在请求后更正同一记录的 ISBN，再提交旧结果。数据库保留了新 ISBN 和手工出版社，却写入了旧版的 411 页、简介及 AI 完成时间。当前代码按字段判断能否回填，未核对整本书是否还是请求时的版本。批量及微信 AI 提交应先比较书名、作者和 ISBN。身份变更就同时跳过字段与完成标记。批量入口已实测，微信入口由相同合并路径静态确认。[批量提交](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift#L155) · [微信提交](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift#L172) · [逐字段合并](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/BookDraft+Book.swift#L27)
3. **编辑页保存一个字段，也可能撤销后台已保存的其他改动。** 打开编辑页时整本书读入表单。若这期间微信同步更新了阅读状态或批量补入了简介，用户即使只改评分，保存时也会写回旧状态和旧简介。封面有独立的冲突检查，其他字段缺少同等保护。应记录编辑起点，只将真正改动的字段合并进最新记录。[载入表单](../../PersonalLibrary/PersonalLibrary/Views/Books/EditBookView.swift#L395) · [整表写回](../../PersonalLibrary/PersonalLibrary/Views/Books/EditBookView.swift#L721)

### P2 · 有明确影响的异常或重复操作

| 问题 | 修复方向及源码 |
| --- | --- |
| **新增一本书可能静默丢失。** 点击保存先关闭表单，再异步写库并忽略保存错误。空间不足时用户失去输入内容，也收不到失败提示。 | 保留后台写入，等保存成功再关闭，失败时保留表单供重试。[关闭表单](../../PersonalLibrary/PersonalLibrary/Views/Books/AddBookView.swift#L435) · [保存](../../PersonalLibrary/PersonalLibrary/Views/Books/AddBookView.swift#L489) |
| **已登录的微信 Web 用户打开批量导入可产生重复书。** 设置页已经连接，但导入页只会自动沿用 Skill 登录，Web 又要求扫码。扫码会建立新连接标识，同一读者刚同步的书因此可能被再次插入。项目有意隔离不同连接，但在此入口无需强制建立新连接。 | 优先使用仍有效的 Web 会话加载书架，凭据失效再要求登录。保留不同读者间的隔离。[导入入口](../../PersonalLibrary/PersonalLibrary/Views/WeRead/WeReadImportView.swift#L68) · [生成连接标识](../../PersonalLibrary/PersonalLibrary/Services/WeReadSession.swift#L86) · [去重](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L450) |
| **定期检查微信划线可能反复调用付费 AI。** 一本书的 AI 任务已因身份或来源不足进入终态、简介仍空时，随后仅因划线轮询进入处理队列，选择 AI 模式又只看简介是否为空。读者没有要求重新生成也可能多次消耗额度。 | 在最新快照里同时检查 AI 完成标记，分别决定是否取划线、补微信元数据、调用 AI。[队列选择](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L649) · [实际调用条件](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L761) · [终态定义](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentPolicies.swift#L42) |
| **微信详情和进度查询失败也可能标记为补全成功。** 提供器捕获各子请求的错误后正常返回，调用端据此写入补全完成时间。下次同步可能跳过仍缺的资料。 | 分别保留取得的字段、各子请求是否成功和是否需要重试。只有必要请求成功才标记完成。[Web 返回](../../PersonalLibrary/PersonalLibrary/Services/WeReadService.swift#L407) · [Skill 返回](../../PersonalLibrary/PersonalLibrary/Services/WeReadSkillProvider.swift#L126) · [完成标记](../../PersonalLibrary/PersonalLibrary/Services/WeReadSyncService.swift#L840) |
| **导出的 XLSX 未必能由本 App 完整导回。** 导出写入全部书目，把一本书的划线放进一个单元格。导入限 20,000 行（含表头）、每格 32,767 个 UTF-16 单元。达到行数边界的书库或很长的划线都可能失去可往返性。 | 分享前按相同边界预检。对超限内容支持无损拆分，或在导出前提示改用整库备份。保留导入资源上限。[导出字段](../../PersonalLibrary/PersonalLibrary/Services/ExcelImportExportService.swift#L228) · [导出行](../../PersonalLibrary/PersonalLibrary/Services/ExcelImportExportService.swift#L240) · [导入限制](../../PersonalLibrary/PersonalLibrary/Services/WorkbookLimits.swift#L8) |
| **补全界面没有显示具体采用了哪条网页来源。** 结果已有逐字段 URL，界面只显示“AI 联网检索”等标签。前一轮《问道》点验中，实际出版日期与出版社一致，但 App 引用的可读页面只支持到月份。用户无法在本次结果里核对这个差别。 | 在查询详情显示本次实际采用字段对应的来源与域名，保留“URL 仅是核验线索”的说明。现有规格要求在 UI 帮助和日志中解释这个限制。[结果展示](../../PersonalLibrary/PersonalLibrary/Views/Components/EnrichmentFormSection.swift#L53) · [来源校验说明](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIResearchSourceValidator.swift#L5) · [规格](../superpowers/specs/2026-09-19-ai-enrichment-upgrade-design.md#L203) |

### P3 · 兼容性和清理

- **Skill 配置可能提前显示“连接成功”。** 验证请求丢弃书架响应的内容。HTTP 200 和空 JSON 对象可以保存密钥，随后正常同步却无法解析书架。应复用书架响应解析，合法的空书架仍应通过。[配置验证](../../PersonalLibrary/PersonalLibrary/Services/WeReadSkillProvider.swift#L242) · [正常解析](../../PersonalLibrary/PersonalLibrary/Services/WeReadDataSource.swift#L53)
- **恢复中断可留下用户看不到的整库副本。** 候选库直接展开至持久目录，发布之前靠 `defer` 清理。进程在此期间被系统终止时，下次启动不知道该候选的 UUID。多次中断会积累书库副本并占用空间。应在确认活动库正常后，按活动、待启用和显式保留的恢复点清理其他代次。[展开和清理](../../PersonalLibrary/PersonalLibrary/Services/BackupService.swift#L168) · [启动切换](../../PersonalLibrary/PersonalLibrary/Services/BackupService.swift#L98)

## 证据与范围

- 核对了 iPhoneOS 安装包版本和本次构建所对应的全部 83 个产品 Swift 文件，含未跟踪的新文件。原工作目录与 Codex Security 旧扫描历史的绑定不匹配。为保留原记录，在逐文件比对一致的隔离源码副本上完成了标准扫描，扫描范围为 `PersonalLibrary/`。
- 两条串书用例使用合成 ISBN、替身书目查询和 macOS SwiftData 内存库，实际调用当前的表单合并与批量提交代码。同一 ISBN 的对照能正常接收结果，更正 ISBN 后本应拒绝的旧字段仍被接受。其余发现均沿源码核对了入口、现有保护与最终效果。
- 核对了 AI 凭据按目的地绑定、书目提示词字段范围、日志脱敏、备份候选库校验及启用失败回退。未确认百炼 Key 进入书库备份、AI 请求带出私人备注或微信划线。正式应用包里没有旧版简介种子文件。
- 本轮没有访问用户真机、真实凭据或第三方在线接口，也没有核验依赖漏洞公告。Xcode Analyze 最终结果为 0 个分析器警告。安装前同版本 739 项全量单元测试通过，两个新增验证场景揭示了原测试覆盖的空缺。

## v0.70 修复与回归

下表对应本报告的 5 项安全问题和 11 项功能问题。回归使用合成书目、独立的 SwiftData 书库和可控的网络响应。

| 原问题 | v0.70 的行为 | 回归覆盖 |
| --- | --- | --- |
| 旧微信书归属不明 | 保留旧记录和划线，当前连接使用自己的记录并按连接去重。 | [账号隔离与同步](../../PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |
| 导入预览绕过封面下载器 | 列表和导入使用同一受限下载器，切换封面会取消前一次加载。 | [实际列表行](../../PersonalLibrary/PersonalLibraryTests/EnrichmentEntryIntegrationTests.swift) |
| 启动封面结果过期 | 在发请求与写回前重新读取状态。归档、删除、换书或另选封面均会放弃旧任务。 | [启动封面队列](../../PersonalLibrary/PersonalLibraryTests/CatalogCoverFetchTests.swift) |
| 临时或待恢复书库自动同步 | 只允许活动持久库自动同步。准备恢复会取消已有自动任务，完成时间也受守护。 | [书库切换与同步](../../PersonalLibrary/PersonalLibraryTests/LibraryBackupTests.swift) |
| Skill 密钥可见 | 配置页使用系统安全输入控件。 | [真实设置页 UI](../../PersonalLibrary/PersonalLibraryUITests/PersonalLibraryUITests.swift) |
| 连续扫码串书 | 切换 ISBN 清除上一轮自动填写的资料，保留手动更正和自选封面。 | [连续扫码及 AI 填入](../../PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) |
| 异步批量或微信补全串书 | 写回前核对当前书名、作者和 ISBN。身份变化会同时放弃旧字段与完成标记。 | [两个提交入口](../../PersonalLibrary/PersonalLibraryTests/EnrichmentBatchTests.swift) |
| 编辑覆盖同步结果 | 将用户实际更改的字段合并进最新记录，保留同步后的状态、标签等资料。 | [编辑及详情刷新](../../PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) |
| 新增保存失败后丢失输入 | 写库成功再关闭表单，失败保留输入并允许重试。 | [失败后重新保存](../../PersonalLibrary/PersonalLibraryTests/AddBookISBNLookupTests.swift) |
| Web 批量导入要求重新扫码 | 沿用设置页已建立的连接，认证失效回到扫码，临时错误保留重试入口。 | [同一连接加载书架](../../PersonalLibrary/PersonalLibraryTests/EnrichmentEntryIntegrationTests.swift) |
| 刷划线重复消耗 AI | 独立判断微信资料和 AI 的完成状态，划线刷新可以跳过已终结的 AI 任务。 | [终态与轮询](../../PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |
| 详情或进度失败仍标记完成 | 保留已取得的字段，待必要请求全部成功后才设置完成时间。 | [Web 与 Skill 部分响应](../../PersonalLibrary/PersonalLibraryTests/WeReadAIEnrichmentTests.swift) |
| 导出的 XLSX 超过导入上限 | 超出回导预算时停止分享并提示使用整库备份。 | [Excel 四类上限与正常往返](../../PersonalLibrary/PersonalLibraryTests/WorkbookSafetyTests.swift) |
| AI 结果缺少可核对的网页 | 在查询详情按已采用字段列出各网页，可点开核对。界面和日志说明 URL 的核验范围。 | [已采用与手动保留字段](../../PersonalLibrary/PersonalLibraryTests/EnrichmentEntryIntegrationTests.swift) |
| Skill 配置误报连接成功 | 设置与正常使用采用相同的书架解析。合法空书架可以连接。 | [配置验证](../../PersonalLibrary/PersonalLibraryTests/ExternalBoundaryTests.swift) |
| 恢复中断残留整库副本 | 成功打开活动书库后才清理废弃代次，并保护活动和正在准备的恢复目录。 | [中断恢复及清理](../../PersonalLibrary/PersonalLibraryTests/LibraryBackupTests.swift) |

最终发布源码在 iOS 26.5 模拟器运行 757 项单元及集成测试、5 项 UI 测试，762 项全部通过，零失败、零跳过。配套离线工具 pytest 69 项全部通过，Ruff 检查通过。Xcode Analyze 为零分析器警告；构建另有 4 条编译警告。

iPhone 18 Pro 从 `0.69 (1)` 覆盖安装到 `0.70 (1)`。解锁后已启动「私人图书馆」并确认应用进程运行。2026-12-27 已核对远端标签 `v0.70` 指向安装版本对应的提交 `ca6ffb6`。 [发布提交](https://github.com/jykojin/PersonalLibrary/commit/ca6ffb685cbbbac39852e8fdd1a6bdfce46bc59b)
