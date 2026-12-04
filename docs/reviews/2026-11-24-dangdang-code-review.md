# 当当数据源代码审查与测试

日期：2026-11-24。范围：新增当当作为 ISBN 扫码与普通补全来源，以及相应来源顺序、提示和回归测试。基线为 `db220668d00b7638f54ae476b6a032faee9e8323`（v0.69），审查对象为未提交工作区的固定快照，包含新增文件。

审查按 `code-review` 技能分为两个独立方向。需求来源为 `docs/superpowers/specs/2026-11-23-dangdang-source-design.md`；规范来源为 `CLAUDE.md`、`PROJECT_NOTES.md` 和技能的代码异味基线。两个方向分别复核，不合并或重新排序发现。

## Standards

初审发现两项，均已解决：

1. **自营候选提前返回，未检测出版日期／页数冲突。** 与规格承诺和项目的验证要求不符。现在先收集匹配候选，优先选择自营证据级，再在该级内检测冲突；冲突字段留空。回归：`clearsConflictingSelfOperatedFields`。
2. **桌面访问错误被无效移动回退掩盖。** 桌面遇到验证页或网络错误，移动页又没有有效书目时，原错误不能变成正常无资料。现在仅在移动页取得有效书目时清除桌面失败。回归：`preservesDesktopFailureWhenMobileFallbackFails`、`invalidMobileISBNDoesNotClearDesktopFailure`。

最终复核：**未发现待处理项**。v4 增补的既有 AI 超时测试最多等待 1 秒观察客户端取消，仍保留取消断言；未取消请求时仍失败。硬截止及时返回由相邻独立测试验证，生产代码未变。

## Spec

初审发现两项，后续复核补充一个同类边界，均已解决：

1. **当前商品 ISBN 可能误取简介中推荐书的号码。** 违反“来源侧 ISBN 独立核验”的身份约束。回放中，第二册详情没有 ISBN 字段，简介却提到第一册 ISBN，可能被当成第一册。现在仅读取当前商品结构化详情；移动页允许原页题名里的完整合法 ISBN 作为回退凭据，字段与题名凭据冲突时拒绝。简介、推荐商品和其他区域的 ISBN 不参与身份确认。回归：`ignoresISBNOfRecommendedBook`。
2. **桌面访问失败被无效移动回退掩盖。** 违反“不能将访问验证页归类为正常无资料”的要求。404、无有效书目或“ISBN: 无”的移动页不能抹去桌面错误。v2 复核发现“ISBN: 无”仍被当成非空凭据，v3 已复用 `BookIdentityMatcher.hasValidISBN` 修正。

另验证合法图书正文出现“安全验证”字样时不应误判为验证页；识别改为页面标题与 WAF 特征。回归：`verificationWordsInBookContentAreAllowed`。

最终复核：**未发现待处理项**。推荐书 ISBN 不再用于当前商品；桌面 WAF 加移动 404 或无效 ISBN 均保留访问错误；具有合法题名 ISBN 的移动页仍能取得《解球II：伊斯灵顿战术室》。v4 测试等待未削弱超时和取消要求，无新增业务范围。

## 验证证据

- 2026-11-23 历史验证：完整 build + test，630 项通过，包含 3 项既有 UI 测试。当当最初有 12 条测试方法。
- 2026-11-24：审查发现先补失败回归再修复，当前当当测试为 17 条方法，另含参数案例。
- v2 完整 build + test：634 项通过、0 失败、0 跳过。
- v3 完整测试：635 项中 634 通过；既有 `stopsAtIntroductionDeadline` 的立即取消标记断言失败。硬截止会先返回，再由取消中的客户端异步记录标记；v4 为观察标记增加最多 1 秒等待，保持原断言。随后一轮因模拟器 `Busy / Failed to launch` 无法启动，重启测试模拟器后复跑。
- 曾尝试定向重复命令，但 `.xcresult` 显示执行数为 0，因此不计入通过证据。
- 最终 v4 完整 build + test：退出码 0，`.xcresult` 的 `result=Passed`、`totalTestCount=635`、`passedTests=635`、失败与跳过均为 0。其中 632 项单元／集成测试、3 项 UI 测试；参数化案例合计 672 次执行。最终结果存档为 `/private/tmp/PersonalLibrary-Dangdang-Final-20261124.xcresult`。

测试命令在同步后的临时工程 `/private/tmp/PersonalLibrary-dangdang/PersonalLibrary` 内运行：

```sh
xcodebuild -quiet -project PersonalLibrary.xcodeproj \
  -scheme PersonalLibrary \
  -destination 'platform=iOS Simulator,id=230F698B-902D-4099-96D0-C3FD5B4E6374' \
  -derivedDataPath /private/tmp/PersonalLibrary-Dangdang-DerivedData \
  CODE_SIGNING_ALLOWED=NO build test
```

测试环境：Xcode 27.2、iPhone 16 Pro 模拟器、iOS 26.5。测试副本的 9 个改动 Swift 文件与最终审查快照逐字节一致。日常当当测试使用 HTTP 回放，不访问互联网。

此前独立联网探针通过实际 `ISBNLookupService.lookupFromDangdang` 查询 `9787547878620`，取得《解球II：伊斯灵顿战术室》及来源确认标记；探针已移出日常测试，结果见 `/private/tmp/PersonalLibrary-Dangdang-Live-9787547878620.xcresult`。未手动验证摄像头扫码，未安装手机、提交或发布。

## 固定快照

| 轮次 | 补丁 SHA256 | 快照目录 |
| --- | --- | --- |
| 初审 | `88fedf4e544b89e44491b56f55513cacdc0c65c81513233e75d0ea18dda2c526` | `/private/tmp/PersonalLibrary-dangdang-review-20261124` |
| v2 | `41664afe6343d7426c9c8ee9928d4c9699dd21fd2366bbf9b331f4e869475b9c` | `/private/tmp/PersonalLibrary-dangdang-review-20261124-v2` |
| v3 | `b4b787c532bdd0ddf38711b59910ee57b6d4a6baa484cc70c753e7c7838eb1ee` | `/private/tmp/PersonalLibrary-dangdang-review-20261124-v3` |
| v4 | `860825f7597c326816d88e3b71afa3a15e10574ed8ef7605260508285f245d45` | `/private/tmp/PersonalLibrary-dangdang-review-20261124-v4` |

每个目录包含 `patch.diff`、`manifest.json` 和 `workspace`。v4 业务代码与 v3 完全一致，仅增补既有 AI 超时测试的观察等待。最终测试后的文档更新仅记录结果，不修改已审查的业务代码。

审查结论：Standards 待处理 0 项；Spec 待处理 0 项。

## 2026-11-26 真机安装补记

用户明确授权有线安装。当前9个改动Swift文件与v4固定快照一致，无新增业务代码。临时工程使用既有开发者签名配置完成真机build（退出码0），产物codesign校验通过；通过devicectl覆盖安装到“多洛霍夫”iPhone 14 Plus（iOS 27.2）。手机版本从0.68更新为0.69，应用标识保持`com.joe.PersonalLibrary`，启动命令成功。未卸载应用、未手动摄像头扫码、未提交或发布。

安装与启动证据：`/private/tmp/PersonalLibrary-Dangdang-Device-Install-20261126.json`、`/private/tmp/PersonalLibrary-Dangdang-Device-Launch-20261126.json`、`/private/tmp/PersonalLibrary-Dangdang-Device-After-20261126.json`。
