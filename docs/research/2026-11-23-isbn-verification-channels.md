# 豆瓣以外的 ISBN 查证渠道

核查日期：2026-11-23。范围：公开官方文档和网页，只读查询；未读取或使用用户密钥，未调用用户 AI 配置，未修改应用代码或书库数据。本记录区分**文档承诺的接口能力**、**实际读取到的网页证据**与**尚未验证的覆盖/接入条件**。

## 结论

可以扩展查证渠道，但“有查询入口”不等于“查到的记录就是当前版本”，也不等于“可供 iOS 自动调用的公开 API”。

- **优先评估 Open Library 的具体 edition 接口和 Google Books 正式接口。** Open Library 已有 ISBN→edition JSON 入口，旧 `/api/books` 已被官方标为 legacy；Google Books 支持 ISBN 检索并返回标识符，但要安排项目身份、配额和网络可达性，不能仅凭某次无 key 请求成功就承诺长期无 key 使用。[OL Books 文档](https://openlibrary.org/dev/docs/api/books)、[Google 使用指南](https://developers.google.com/books/docs/v1/using)
- **中文书的重要补充是出版社官网、国家版本数据中心、图书馆目录和三民商品页。** 前两者分别提供出版社产品证据和国内 ISBN/CIP/实物馆藏数据；这些渠道在本轮核实的是网页能力，不能描述成已有可直接接入的公共 JSON API。[PDC 资源介绍](https://pdc.capub.cn/help.html#/introduce/resources)、[国家图书馆](https://www.nlc.cn/)、[出版社实证页](http://www.bbtpress.com/bookview/23472.html)、[三民实证页](https://www.sanmin.com.tw/product/index/012553943)
- **ISBNdb 是付费候选，中文覆盖需要样本试验。** 官方宣传非英语、本地版、绝版书覆盖，不足以证明本书库的简体、繁体和大陆新书命中率。[ISBNdb 定价与功能](https://isbndb.com/isbn-database)
- **缺少 ISBN、无命中、超时、配额耗尽、明确 ISBN 冲突应分别表示。** 新渠道不能消除错误的匹配规则；这属于应用策略建议，不能用“模型搜索过了”代替同版次来源证据。

## 渠道对照

以下 iOS 接入列是基于公开接口性质作出的工程建议，本轮未对 App、手机或后台做连通测试。

| 渠道 | 已核实性质及能力 | 接入、认证与成本 | 中文覆盖和证据限制 |
| --- | --- | --- | --- |
| Open Library | 正式公开 REST/JSON；ISBN 10/13 可定位 edition；Search 默认返回 work；旧 Books API 是 legacy | 低频用户查证可评估 iOS 直接调用；无密钥的公开查询。默认 1 请求/秒，带应用 User-Agent 和联系方式 3 请求/秒；应缓存，不能做批量采集或高流量商业后台 | 本轮未做中文 ISBN 命中率测试；开放可编辑目录，记录不等于登记机构认证；必须落到具体 edition |
| Google Books | 正式 Books API v1；`q=isbn:...` 检索 volumes，结果有 `industryIdentifiers` | 公开数据不需要用户登录授权，但官方指南要求 API key 或 OAuth 标识项目；iOS 可评估直接调用或经后台集中管理配额。具体当前配额、计费及中国大陆网络可达性未验证 | 文档没有保证全部中文书覆盖；核对结果内 ISBN、书名、出版社、语言、载体；不能把价格自动当中国纸质书定价 |
| ISBNdb | 正式付费 REST API；`GET /book/{isbn}`，另有文本和批量入口 | 每次通过 `Authorization` header 带 API key；建议经后台，避免把付费共享密钥放入 App。Basic 月付 $14.99、5000 次/日、1 次/秒，7 天试用；免费网页账户没有 API 权限 | 本轮未注册、未调用付费 API；官方称覆盖多语言，不保证本书库中文命中率 |
| 国家版本数据中心 PDC | 国内 ISBN/CIP/馆藏网页查询；支持高级条件、数据导出与 ISBN 批量套录 | 实测未登录 ISBN 搜索跳到登录页；个人和机构权限不同，会员升级联系商务。未核实第三方正式 API、授权合同、API 配额或价格 | 官方所列图书 ISBN 库 2009 至今、CIP 库 2000 至今、馆藏库 1949 至今；这些时间范围不保证每个 ISBN 完整命中 |
| 国家图书馆 OPAC / 文津搜索 | 官网明确提供馆藏目录检索，链接到 OPAC 和文津搜索 | 本轮 OPAC HTTP 访问空响应；没有验证通用公共 ISBN JSON API。人工核对候选，机构编目服务另行申请评估 | 馆藏书目有价值，但本轮未完成某 ISBN 的目录检索；“馆藏目录”不保证全市场图书覆盖 |
| 出版社官网 | 图书产品详情网页，可给 ISBN、作者、版次和出版字段 | 按出版社站点分别评估；本轮未找到统一公开 API 或自动抓取许可。网页可用于人工查证或具有合规访问能力的后端/检索工具获取原页证据 | 同出版社同版次页面通常更直接，但字段也要核实；站内搜 ISBN 无结果不意味着没有产品页 |
| 三民书店 | 网页检索支持 ISBN；实证商品页包含 ISBN13、作者、出版社、出版日、装订、页数与价格 | 本轮未验证正式公开 API、批量接入授权或限流承诺；人工查证候选 | 实证覆盖了一本大陆简体书；不能据此量化整库覆盖。书店数据与出版社可能冲突 |

来源：Open Library [API 使用规则](https://openlibrary.org/developers/api)、[Books/edition 文档](https://openlibrary.org/dev/docs/api/books)、[Search 文档](https://openlibrary.org/dev/docs/api/search)；Google [使用指南](https://developers.google.com/books/docs/v1/using)、[volumes.list](https://developers.google.com/books/docs/v1/reference/volumes/list)、[Volume 字段](https://developers.google.com/books/docs/v1/reference/volumes)；ISBNdb [API v2](https://isbndb.com/apidocs/v2)、[定价](https://isbndb.com/isbn-database)；PDC [资源](https://pdc.capub.cn/help.html#/introduce/resources)、[功能](https://pdc.capub.cn/help_functionality.html#/introduce/functionality)、[会员](https://pdc.capub.cn/help_membership.html#/introduce/membership)；[国家图书馆](https://www.nlc.cn/)、[联合编目中心](http://olcc.nlc.cn/)；[广西师大出版社](http://www.bbtpress.com/bookview/23472.html)、[三民](https://www.sanmin.com.tw/product/index/012553943)。价格和规则按核查日网页记录，可能变化。

## Open Library：查具体版本，避免把作品聚合当 ISBN 证据

官方定义：work 是相似 editions 的逻辑集合，可以包含翻译和增订版本；出版社、ISBN、封面属于 edition 的具体出版信息。ISBN 10/13 入口会重定向到 edition；加 `.json` 可取 JSON。无需先拿作品聚合结果推导版次。[Books/edition 文档](https://openlibrary.org/dev/docs/api/books)

文档中的正式示例：

```text
https://openlibrary.org/isbn/9780140328721.json
https://openlibrary.org/books/OL7353617M.json
https://openlibrary.org/works/OL45804W/editions.json
```

这些是官方文档示例，本轮没有请求上述示例书数据，也没有测试任一中文书在这些接口的命中。使用 ISBN 入口后仍应核对响应的版次标识符和出版信息，而不是仅凭请求 URL 宣告匹配。

Search 默认返回 work；可请求 `editions` 字段，但文档说明当前只展示一条相关 edition，语言、可读性、封面等会影响最佳 edition 选择。搜索 schema 也不保证稳定。作品结果里的多个 ISBN 或出版年份不能随意与顶层标题拼成同一版书的事实。[Search 文档](https://openlibrary.org/dev/docs/api/search)

旧接口仍在文档中：

```text
https://openlibrary.org/api/books?bibkeys=ISBN:9780980200447&jscmd=data&format=json
```

`jscmd=data` 可返回 title/subtitle、authors、identifiers、publishers、publish_date、number_of_pages 等；但官方已明确把它列为 **Legacy Book API，可能未来停用**，建议考虑 Search。ISBN 单本查证还可采用上面的 ISBN/edition 入口。[Books 文档](https://openlibrary.org/dev/docs/api/books)

API 当前要求用户触发、有用且适量的查询，鼓励缓存；默认 1 请求/秒，提供应用 User-Agent 和联系方式后为 3 请求/秒。官方反对抓 HTML、分散 IP、数百单书请求及高流量商业后台；大批数据应使用月度 dumps 或联系机构。不能因接口免费就把个人书库全量循环补齐视为没有限制。[API 使用规则](https://openlibrary.org/developers/api)

## Google Books：正式 ISBN 查询，但查回标识符后才校验

查询形式来自官方 `isbn:` 关键字及 volumes.list REST endpoint：

```text
GET https://www.googleapis.com/books/v1/volumes?q=isbn:ISBN_VALUE&key=PROJECT_API_KEY
```

这是请求结构示意，不含真实密钥。官方指南说每个请求需标识应用；公开数据可以 API key 或 OAuth token，检索本身不需要访问个人数据的 Authorization header。**“不需要用户认证”与“无需项目 key”不同。** 本轮未使用任何 key，没有验证实际 API 配额；不引用未经核实的“每天 1000 次”或“永久完全免费”等数值。[使用指南](https://developers.google.com/books/docs/v1/using)、[volumes.list](https://developers.google.com/books/docs/v1/reference/volumes/list)

返回字段包括 `volumeInfo.title/subtitle/authors/publisher/publishedDate/industryIdentifiers/pageCount/language`；标识类型可能是 `ISBN_10`、`ISBN_13`、`ISSN`、`OTHER`。应以响应内 ISBN 核对查询，不能仅取首条标题或把 `OTHER` 当 ISBN。`printType` 的 BOOK/MAGAZINE 只区分出版物类型，不证明纸质精装/平装。[Volume 字段](https://developers.google.com/books/docs/v1/reference/volumes)

`saleInfo` 是与 Google eBookstore/可购买性相关的信息，可因请求国家而异；`listPrice` 带币种，`retailPrice` 是销售价格，`isEbook` 标识电子书。它们不能直接替代中国纸质书版权页的人民币定价。具体纸质/电子版 ISBN 和字段缺失仍需确认。[Volume 字段](https://developers.google.com/books/docs/v1/reference/volumes)

## ISBNdb：付费正式接口，先验证中文样本再决定采购

官方 v2 文档提供 `GET https://api2.isbndb.com/book/{isbn}`；每次请求的 API key 必须置于 `Authorization` header，不接受 query 参数。还有 `POST /books` 和文本搜索入口。字段可能不出现，文档要求把 missing 与 null 一样处理。404 代表该数据库中没有记录；429 表示分钟或每日限制触发，日限在 UTC 00:00 重置。[API v2 文档](https://isbndb.com/apidocs/v2)

核查日月付方案：Basic $14.99 / 5000 daily searches / 1 call per second；Premium $35.99 / 15000 / 3；Pro $99.99 / 50000 / 5。免费账户提供逐本浏览器查阅，**没有 API 权限**；Basic 页面标示 7 天试用。套餐及端点限制应以实际订阅和响应 header 为准。[定价页](https://isbndb.com/isbn-database)

官方宣称涵盖非英语书、本地版本、罕见和绝版书，并列出 ISBN、title、author、publisher、language、edition、format 等元数据。没有找到证明本书库中文覆盖的统计；本轮没有注册或付费查询。建议在采购前按大陆简体新旧版、繁体、增订版、套装、电子版分别抽样，比对具体 ISBN 命中和字段可信度。这是建议，不是本轮已完成的测量。

## 国内权威网页：PDC、图书馆与出版社

PDC 官方介绍明确列出：图书 ISBN 数据库 2009 至今、音像电子 ISBN 库 2015 至今、CIP 库 2000 至今、实物样本馆藏库 1949 至今；馆藏数据按实物制作 CNMARC。出版机构数据库范围为中国、不含港澳台。因此不能把大陆 ISBN 登记数据的权威性延伸成全部繁体/海外中文书覆盖。[PDC 数据资源](https://pdc.capub.cn/help.html#/introduce/resources)

本次在 PDC 首页输入 `9787559860774` 并点击搜索，进入 `login.html#/login`，未登录、未绕过验证，**未查得该 ISBN 的 PDC 结果**。官方会员页说明个人查询显示前 10 条、没有下载权限；机构会员/VIP有不同权益，升级联系商务。功能页说明网页支持 EXCEL/CNMARC 导出及 ISBN 批量套录，单次最多 5000 条；这并非正式公共 API 文档。本轮未核实自动查询第三方合同、API endpoint、API 认证、费用或限流，不能把网页内部请求当公开接口使用保证。[PDC 首页](https://pdc.capub.cn/)、[会员体系](https://pdc.capub.cn/help_membership.html#/introduce/membership)、[主要功能](https://pdc.capub.cn/help_functionality.html#/introduce/functionality)

国家图书馆官网明确链接 [OPAC](http://opac.nlc.cn/) 与 [文津搜索](http://find.nlc.cn/)。OPAC 本轮 HTTP 请求为空响应，未完成 ISBN 检索；不据此断言服务永久不可用。全国图书馆联合编目中心存在机构服务、商业用户协议和下载权限，但本轮未验证个人 App 可用的公共 API、费用和协议条件。可把图书馆列为人工核对/机构合作候选，而非现成免费 REST 适配器。[国家图书馆官网](https://www.nlc.cn/)、[联合编目中心](http://olcc.nlc.cn/)

出版社官网的实证可复用同版本产品页：广西师大出版社《南怀瑾的最后100天（增订版）》列 `9787559860774`、王国平、2023-08-01、精装、376 页、定价 88；三民同 ISBN 页列同作者/出版社/日期和人民币定价 88，但页数是 356。**两页验证 ISBN/书名关系，同时证明多来源也会有字段冲突。** 本次再次读取两页；出版社是 HTTP，不能据此放宽 App TLS 要求。页数尚未通过实书核实。[出版社页](http://www.bbtpress.com/bookview/23472.html)、[三民页](https://www.sanmin.com.tw/product/index/012553943)、[2026-09-26 已有研究](2026-09-26-nan-last-100-days-publication-metadata.md)

本轮未发现上述出版社、三民、国家图书馆和 PDC 的通用公开 ISBN JSON API 文档，含义是**未验证**，不是证明其不存在。三民商品页提供 ISBN 检索入口和大陆简体书信息，不证明可批量自动抓取或保证覆盖。

## ISBN 身份边界与匹配策略建议

国际 ISBN 机构规则说明：修订文本、新语言版本、装帧/格式、书名或出版社变更通常需要新 ISBN；无文本和装订变化的重印保留 ISBN，价格变化不需要新 ISBN。宣传营销变化本身也不能成为另发 ISBN 的理由。因此宣传括注和重印日期不应自动构成“另一 ISBN”，但不能把真正的增订、译本、载体变化当排版噪声。[ISBN 分配规则](https://www.isbn-international.org/content/isbn-assignment)

套装整体有 ISBN，单独销售的分册各有 ISBN；分册上可能列出全部号码。联合出版还可能出现不同出版社的号码。电子格式/DRM或使用约束不同可需要独立 ISBN，部分单平台电子书不严格需要 ISBN。故“响应列出不同号码”需要先区分冲突、等价 ISBN10/13、套装/分册、联合出版和纸电版本，不能仅凭同书名接受所有号码。[ISBN 分配规则](https://www.isbn-international.org/content/isbn-assignment)、[电子书 ISBN 指南](https://www.isbn-international.org/content/guidelines-assignment-e-books/26)

建议把查证结果保留为以下事实和状态，而不是布尔“匹配/不匹配”：

- 查询 ISBN 与响应明确列出的 ISBN；同一号码的 10/13 等价规范化；响应所指的具体 edition/volume/product。
- 来源原页 URL、取证日期、作者、出版社、语言、版次、载体、套装/分册说明及字段冲突。
- 明确证实同版次、明确冲突、仅有作品级候选、缺少 ISBN 无法证实、无命中、访问失败、认证/配额失败。

上述为工程建议。模型可帮忙找到出版社、图书馆或商品页，但模型结论/搜索摘要本身不是 ISBN 登记数据。只有实际引用的具体原页明确给出 ISBN 与该书版本关系时，才形成可复核证据；没有看到网页不能让模型根据记忆造 ISBN。用户已有 Goodreads 渠道不在本轮正式 API 核实范围，不能由此报告“Goodreads 仍有公开可申请 API”。本轮没有进行全书库覆盖测试，平台任何“海量/多语言”描述均不保证本书库可查全。
