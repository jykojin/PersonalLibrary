import SwiftUI
import SwiftData

/// 设置页面
struct ImportExportView: View {
    @Environment(\.modelContext) private var modelContext

    @AppStorage(EnrichmentPreference.storageKey) private var preference = EnrichmentPreference.combined

    // 存储设置
    @State private var storageLocation: StorageLocation = StorageManager.shared.currentLocation
    @State private var showingStorageChangeAlert = false

    private static let syncDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    /// 应用版本号 — 由 project.yml 的 MARKETING_VERSION 写入 Info.plist
    /// 与 git push tag 保持一致（push 前先更新 MARKETING_VERSION）
    private static let appVersion: String = {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "未知"
        return "v\(v)"
    }()

    var body: some View {
        List {
            // MARK: - 微信读书
            Section {
                NavigationLink(destination: WeReadSyncView()) {
                    HStack {
                        Label("微信读书同步", systemImage: "book.and.wreath")
                        Spacer()
                        if let lastSync = WeReadSyncService.lastSyncDate {
                            Text(Self.syncDateFormatter.string(from: lastSync))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            } header: {
                Text("微信读书")
            } footer: {
                Text("同步和批量导入微信读书书架")
            }

            Section {
                Picker("智能数据补全方式", selection: $preference) {
                    ForEach(EnrichmentPreference.allCases, id: \.self) { method in
                        Text(method.title).tag(method)
                    }
                }
                NavigationLink(destination: AISettingsView()) {
                    Label("AI智能补全设置", systemImage: "sparkles")
                }
            } header: {
                Text("智能服务")
            } footer: {
                Text("配置 AI 平台、接口地址、API 密钥、联网方式和模型")
            }

            // MARK: - 数据维护
            Section {
                NavigationLink(destination: DataMaintenanceView()) {
                    Label("数据维护", systemImage: "wrench.and.screwdriver")
                }
            } header: {
                Text("数据维护")
            } footer: {
                Text("管理作者、出版社、标签，批量修改名称，繁转简等")
            }

            // MARK: - 数据备份
            Section {
                NavigationLink(destination: DataBackupView()) {
                    Label("数据备份", systemImage: "externaldrive")
                }
            } header: {
                Text("数据备份")
            } footer: {
                Text("备份/恢复数据库，导入/导出书单")
            }

            // MARK: - 应用日志
            Section {
                NavigationLink(destination: LogViewerView()) {
                    Label("应用日志", systemImage: "doc.text.magnifyingglass")
                }
            }

            // MARK: - 存储位置
            Section {
                if let config = modelContext.container.configurations.first, !config.isStoredInMemoryOnly {
                    Text(config.cloudKitContainerIdentifier == nil ? "当前书库仅存储在本机" : "当前书库已配置 iCloud")
                } else {
                    Text("当前书库为临时内存存储")
                }
                if StorageManager.shared.availableLocations.count > 1 {
                    ForEach(StorageManager.shared.availableLocations, id: \.self) { location in
                        Button {
                            if location != storageLocation {
                                storageLocation = location
                                showingStorageChangeAlert = true
                            }
                        } label: {
                            HStack {
                                Label(location.description, systemImage: location.icon)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if location == storageLocation {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.blue)
                                }
                            }
                        }
                    }
                }
            } header: {
                Text("数据存储位置")
            } footer: {
                if StorageManager.shared.availableLocations.count > 1 {
                    Text("选择下次启动时使用的存储方式。")
                }
            }

            // MARK: - 关于
            Section {
                HStack {
                    Label("版本", systemImage: "info.circle")
                    Spacer()
                    Text(Self.appVersion)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("关于")
            }
        }
        .navigationTitle("设置")
        .alert("切换存储位置", isPresented: $showingStorageChangeAlert) {
            Button("确认切换", role: .destructive) {
                StorageManager.shared.currentLocation = storageLocation
            }
            Button("取消", role: .cancel) {
                storageLocation = StorageManager.shared.currentLocation
            }
        } message: {
            Text("将数据存储位置切换为「\(storageLocation.description)」？\n\n切换后需要重启 App 才能生效。")
        }
    }
}

// MARK: - Share Sheet (UIActivityViewController wrapper)

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}

#Preview {
    NavigationStack {
        ImportExportView()
    }
    .modelContainer(for: [Book.self, Bookshelf.self, Tag.self, ReadingRecord.self], inMemory: true)
}
