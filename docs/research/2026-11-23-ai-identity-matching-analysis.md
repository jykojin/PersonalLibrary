# AI 补全 ISBN、书名和作者身份匹配分析

分析日期：2026-11-23。基线：当前 v0.69，HEAD db22066。范围：当前代码、既有规格/测试与生产匹配函数的离线回放；未调用用户 AI 配置、未读取手机数据、未修改应用代码。当前用户具体失败书目及原始模型响应尚未提供，因此下面区分代码确定行为与需要真实响应确认的原因。

## 结论

当前不只是豆瓣查 ISBN：普通智能补全使用豆瓣 → Goodreads → Open Library，扫码 ISBN 查询使用豆瓣 → Open Library → Google Books → Goodreads。AI 专用入口会跳过普通来源。AI 的身份判断不是再向豆瓣发请求，而是把模型响应的 `identity.matched_title / matched_author / matched_isbn` 与本地草稿做确定性比较。

频繁提示可能来自三类不同情况：真实 ISBN/版本冲突；本地与来源的标题/作者写法差异；模型未提供 ISBN 凭据。第三类目前与第一类共用“ISBN 不一致”文案。外部源身份确认没有被保存成可传递的证据，后续 AI 事实与 AI 简介分别再次检索和核验。

## 1. 当前完整调用链

1. 添加/编辑/批量/微信读书把当前数据转换成 `BookDraft`。
2. `EnrichmentCoordinator.enrich`：`.full` 先执行普通检索；`.aiOnly` 跳过普通来源；`.aiIntroductionOnly` 只生成 AI 简介。
3. 普通来源适配器：有格式有效 ISBN 时先按 ISBN 查来源，要求来源独立提供 ISBN 凭据、ISBN 等价、已知书名与作者匹配；未找到或拒绝且有书名时再做书名/作者回退。
4. AI 事实响应：完整 JSON/status → identity 总闸门 → 每个候选字段的来源和类型验证 → 只补空值。
5. AI 简介响应：独立 JSON/status/schema → 再核 identity → 四个 section、纯文本、长度、研究来源、重复等验证。
6. Outcome 写回时保留用户并发编辑。AI 不能直接修改 ISBN，也不纠正非空书名/作者。

代码定位：
- [EnrichmentCoordinator](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/EnrichmentCoordinator.swift)，第 52–85 行。
- [ISBNMetadataSourceAdapter](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/ISBNMetadataSourceAdapter.swift)，第 18–119 行。
- [AIEnrichmentContract](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIEnrichmentContract.swift)，第 112–227 行。
- [AIIntroductionContract](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIIntroductionContract.swift)，第 55–84 行。

## 2. ISBN：比较与查证是两个不同步骤

`BookIdentityMatcher` 先清除非数字/X 字符、统一 X 大小写；接受 10 位或 13 位格式，并可将 ISBN-10 转成对应的 978 ISBN-13 比较。因此连字符、空格、合法的 10/13 位表示差异本身不会造成拒绝。

但 `hasValidISBN` 只验证长度和字符，不验证校验位，也不检查 13 位是否以 978/979 开头。离线回放中 `9787108036682`（将已知号码最后一位改错）仍被视为格式有效。这样的存量错号可能成为强制匹配锚点；外部源返回正确号码时也会被拒绝。是否影响当前用户的某本书，需要核对该书数据。

本地有格式有效 ISBN 时，模型必须回传等价号码。未回传、返回空字符串、回传另一版本号码均会拒绝。错误提示先检查 ISBN，因此缺号也显示“ISBN 不一致：库内 …，AI 核实为 空”，没有独立区分“未核实”与“证据冲突”。

更深的边界：`identity.matched_isbn` 本身只是模型回传的字符串，不携带绑定到该 ISBN 的独立来源字段。百炼官方事实阶段能把候选字段的引用编号绑定到平台搜索结果 URL，但这不证明对应网页正文含该 ISBN。`AIResearchSourceValidator` 本身也只核验 URL 形态及目的地，并不抓取正文。

代码定位：[BookIdentityMatcher](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/BookIdentityMatcher.swift)，第 75–76、99–112、172–203 行；[AIResearchSourceValidator](../../PersonalLibrary/PersonalLibrary/Services/Enrichment/AIResearchSourceValidator.swift)，第 5–23 行。

## 3. 书名与作者规则

书名先做繁简、宽度、大小写、重音、标点归一化，并移除特定版次/装帧字样。剩余标题原则上全等。冒号副标题只在 ISBN 锚点下兼容；AI 事实阶段还要求本地作者已知并匹配，AI 简介阶段本地作者未知时仍可凭 ISBN 兼容。普通来源适配器使用默认 exact 策略，不继承 AI 阶段的冒号副标题兼容。

宣传语兼容只处理特定尾句、装帧标签、上下卷/册标签，并依赖 ISBN 与已知作者匹配。一般宣传括注没有通用识别，是否出现“版”“修订”等关键词又会影响旧版次正则，所以不能概括为统一的宽松/严格匹配。

作者会分隔多作者，去国籍/朝代前缀、中文姓名后的外文原名括注及特定署名后缀，再比较姓名集合是否有交集。至少一个规范化姓名相同即可，并非所有合著作者集合全等。纯中文名与纯英文原名之间没有别名/译名映射。无空格的“艾恺著”没有被当作署名后缀处理；“未知作者”与空字符串被视为未知，“未知”仍被当成真实姓名。

还存在明确的版本策略差异：普通来源 ISBN 查询失败/被拒绝后，书名回退传入 `requestedISBN: nil`，主动取消 ISBN 约束，允许同作品另一版本。现有测试 `Open Library ISBN 未命中后可按书名作者回退到另一版本`（`ISBNLookupEnrichmentTests.swift` 第 455 行）明确锁定这一行为。随后字段矩阵仍允许来源填入出版日期、页数、定价等该来源支持的字段，没有按“只有作品匹配/具体版本匹配”分级；AI 却要求本地 ISBN 严格等价。这会造成普通补全能通过、AI 验证又拒绝的体验，也意味着扩大书名回退渠道前应先限制版本敏感字段。

## 4. 已运行生产代码回放

回放直接编译仓库的 `BookTextNormalizer.swift` 与 `BookIdentityMatcher.swift`，没有另写一套匹配算法。下表包含文档已记载的模式和人为构造的边界例，不代表从当前手机取得的真实 AI 响应。

| 输入与候选差异 | 当前结果 |
| --- | --- |
| 不绝文脉 / 不绝文脉：芝大中华文明课；同 ISBN、作者含国籍与外文括注；AI 模式 | 通过 |
| 杜甫的红衣（全网活人感历史小说的神来之作） / 杜甫的红衣；无 ISBN，同作者 | 书名不一致 |
| 示例图书（全网重磅推荐） / 示例图书；同 ISBN、同作者 | 书名不一致 |
| 艾恺著 / 艾恺 | 作者不一致 |
| 艾恺 著 / 艾恺 | 通过 |
| 艾恺 / Guy S. Alitto | 作者不一致 |
| 未知 / 艾恺 | 作者不一致 |
| 未知作者 / 艾恺；同 ISBN、同书名 | 通过 |
| 本地有 ISBN、模型未返回 ISBN | ISBN 不一致，AI 值显示为空 |
| 无 ISBN 的主标题 / 冒号副标题 | 书名不一致 |
| 普通来源主标题 / 冒号副标题；同 ISBN、同作者 | 书名不一致 |
| 0306406152 / 9780306406157 | 等价，通过 |
| 错校验位 9787108036682 | 仍被当成格式有效 ISBN |
| 示例图书（上卷·精装版） / 示例图书；同 ISBN、同作者 | 通过，暴露旧正则过度删除卷次信息 |

最后一项尤其说明不能盲目删括号：旧 `titleWithoutEditionDecoration` 会删除整个含“版”等关键词的括注，`normalizedTitle` 先判为相同后，后续保留卷次的锚定策略无法再阻止它。套装和单卷有时共用 ISBN，需保护单册/卷次语义。

复现文件保留在 `/private/tmp/personal-library-identity-analysis/main.swift`，这是临时分析文件，系统清理后需重建。

已执行命令：

```sh
swiftc -module-cache-path /private/tmp/personal-library-identity-analysis/module-cache \
  PersonalLibrary/PersonalLibrary/Services/Enrichment/BookTextNormalizer.swift \
  PersonalLibrary/PersonalLibrary/Services/Enrichment/BookIdentityMatcher.swift \
  /private/tmp/personal-library-identity-analysis/main.swift \
  -o /private/tmp/personal-library-identity-analysis/replay
/private/tmp/personal-library-identity-analysis/replay
```

输出含“已复现：无ISBN宣传括注造成身份拒绝”。本次未执行整套 iOS build/test，未修复匹配逻辑。

## 5. 其他会放大问题的因素

- **重复核验**：`BookDraft` 与普通来源 Outcome 没有携带 VerifiedIdentity、来源 ISBN 证据、来源规范标题/作者别名。普通补全命中并不免除后续两次 AI identity 校验。
- **检索问题与锚点不一致**：事实阶段最后一条 user 查询只有书名、作者、目标字段；ISBN/出版社仍在 system book_data 里。这是此前修正百炼搜索偏向作者的设计，不等于 ISBN 没发送。但“只有 ISBN、书名为空”的记录缺少明确 ISBN-only 查询路径，工程纪要已列待办。
- **真实错误不会自动纠正**：已有的错误作者、错误 ISBN 被当成输入真值。普通结果和 AI 只补空值，因此添加更多来源也不会自动修正这些锚点。
- **整次拒绝与部分保留**：AI 事实 identity 失败会拒绝该响应所有事实字段；普通来源已获得的字段仍保留。AI 简介可继续单独尝试，即使成功，整体 AI 状态仍保留事实验证拒绝，因此“有报错”不必然等于“全部未补全”。
- **重试**：AI 简介身份失败不再触发无效重写；事实身份失败也不会通过简单 JSON 重试挽回。需要更换检索/查证依据，而非只增加重试次数。

## 6. 建议的改进顺序（尚未实施）

1. 拆分“输入 ISBN 无效”“未取得来源侧 ISBN”“来源 ISBN 冲突”“标题/作者写法差异”“作品匹配但版本未确认”等状态。先保留两侧值和来源，减少用户误判。
2. 在统一补全里增加独立的多源身份查证结果，携带来源、版次、规范标题、作者及经来源证明的别名。普通来源已经查证时复用证据；AI-only 也先做小范围身份查证。AI 输出不能自行覆盖可信身份。
3. 基于证据修正作者角色/占位值与标题装饰规则，保留卷次、续篇、译者、版次等实质差异；作者中英别名来自可信来源或用户确认，不直接靠字符串模糊相似度。
4. 区分作品级 AI 阅读简介与版本级出版字段：页数、定价、日期继续核对具体版本；如果只能确定同一作品，版本事实留空，简介采用规则另行设计，并避免生成未经确认的该版细节。
5. 接入渠道先评估已有 Google Books 普通来源 Adapter，并把 Open Library legacy Books 查询迁向具体 edition JSON；中文书的出版社/图书馆/三民资料和授权书目服务另见渠道研究。每项来源仅采用自身提供且已核对版本的字段，来源缺失或冲突不猜填。

渠道核查：[ISBN 查证渠道研究](2026-11-23-isbn-verification-channels.md)。
