# PersonalLibrary — 项目初始化指引

## 前置条件

1. **安装 Xcode** — 从 App Store 下载 Xcode（免费，约 12GB）
2. 首次打开 Xcode 时同意 License 协议并安装附加组件

## 创建 Xcode 项目

在本目录安装 XcodeGen，并在首次构建时从示例建立本地签名配置。安装到真机时，在 `Config.xcconfig` 填写自己的开发团队和应用标识。

```sh
brew install xcodegen
test -f Config.xcconfig || cp Config.xcconfig.example Config.xcconfig
xcodegen generate
open PersonalLibrary.xcodeproj
```

`project.yml` 在生成工程时将仓库中的 `Package.resolved` 复制到 Xcode 工作区。升级依赖时，用 Xcode 解析并验证新版本，再将工作区的锁文件复制回本目录。命令行和 CI 使用 `-onlyUsePackageVersionsFromResolvedFile` 复现相同版本。

在 Xcode 中选择已安装的 iPhone 模拟器后按 ⌘R。自动选择模拟器、运行回归和检查实时目录服务的命令见 [README](../README.md)。

## 项目结构

```
PersonalLibrary/
├── PersonalLibraryApp.swift    # App 入口
├── ContentView.swift           # 主界面 (TabView)
├── Models/
│   ├── Book.swift              # 书籍模型 (SwiftData)
│   └── ReadingRecord.swift     # 阅读记录模型
├── Views/
│   ├── Books/
│   │   ├── BookListView.swift  # 书架列表
│   │   ├── BookDetailView.swift # 书籍详情
│   │   └── AddBookView.swift   # 添加新书
│   └── Reading/
│       ├── ReadingProgressView.swift  # 在读书籍
│       ├── AddReadingRecordView.swift # 记录阅读
│       └── StatisticsView.swift       # 阅读统计
├── Services/
│   └── BookService.swift       # 业务逻辑层
└── Assets.xcassets/            # 图标和颜色资源
```

## 技术栈

- **SwiftUI** — 声明式 UI 框架
- **SwiftData** — Apple 原生 ORM（数据自动持久化到本地）
- **iOS 17+** — 最低支持版本
- **Swift Testing** — 单元测试框架
