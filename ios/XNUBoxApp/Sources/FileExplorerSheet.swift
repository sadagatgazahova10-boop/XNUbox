import SwiftUI
import XNUBoxCore

/// Минималистичный чёрно-белый проводник по `$HOME` / `rootfs`, открываемый из меню терминала `⋯ -> Files`.
struct FileExplorerSheet: View {
    @ObservedObject var workspace: RuntimeWorkspace
    @Environment(\.dismiss) private var dismiss

    @State private var currentDir: URL
    @State private var entries: [FileItem] = []
    @State private var selectedPreviewText: String?
    @State private var selectedFileName: String?

    struct FileItem: Identifiable {
        let id: String
        let url: URL
        let name: String
        let isDirectory: Bool
        let sizeBytes: Int64
    }

    init(workspace: RuntimeWorkspace) {
        self.workspace = workspace
        _currentDir = State(initialValue: workspace.paths.home)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            pathBar
            if let preview = selectedPreviewText, let title = selectedFileName {
                filePreview(title: title, content: preview)
            } else {
                fileList
            }
        }
        .background(XNUTheme.black.ignoresSafeArea())
        .onAppear { reload() }
    }

    private var header: some View {
        ZStack {
            HStack {
                if selectedPreviewText != nil {
                    Button("Back") {
                        selectedPreviewText = nil
                        selectedFileName = nil
                    }
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
                } else if currentDir.standardizedFileURL.path != workspace.paths.root.standardizedFileURL.path {
                    Button("Up") {
                        let parent = currentDir.deletingLastPathComponent().standardizedFileURL
                        let rootPath = workspace.paths.root.standardizedFileURL.path
                        if parent.path.hasPrefix(rootPath) {
                            currentDir = parent
                            reload()
                        }
                    }
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .font(.system(size: 13, weight: .medium, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
            }

            Text("Files")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XNUTheme.white)
                .lineLimit(1)
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .frame(height: 44)
        .overlay(alignment: .bottom) {
            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
        }
    }

    private var pathBar: some View {
        HStack(spacing: 8) {
            Text(relativeDisplayPath)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .lineLimit(1)
                .truncationMode(.head)
            Spacer()
            Button("HOME") {
                selectedPreviewText = nil
                selectedFileName = nil
                currentDir = workspace.paths.home
                reload()
            }
            .buttonStyle(MonoSecondaryButtonStyle(compact: true))
            Button("ROOT") {
                selectedPreviewText = nil
                selectedFileName = nil
                currentDir = workspace.paths.root
                reload()
            }
            .buttonStyle(MonoSecondaryButtonStyle(compact: true))
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .padding(.vertical, 8)
        .background(XNUTheme.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
        }
    }

    private var fileList: some View {
        ScrollView {
            if entries.isEmpty {
                VStack(spacing: 8) {
                    Text("○")
                        .font(.system(size: 24, design: .monospaced))
                        .foregroundStyle(XNUTheme.muted)
                    Text("Empty directory")
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(XNUTheme.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.top, 64)
            } else {
                LazyVStack(spacing: 0) {
                    ForEach(entries) { item in
                        Button {
                            if item.isDirectory {
                                currentDir = item.url
                                reload()
                            } else {
                                openFile(item)
                            }
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: item.isDirectory ? "folder" : "doc.text")
                                    .font(.system(size: 14, weight: .regular))
                                    .foregroundStyle(item.isDirectory ? XNUTheme.white : XNUTheme.secondary)
                                    .frame(width: 20)

                                Text(item.name)
                                    .font(.system(size: 13, weight: .regular, design: .monospaced))
                                    .foregroundStyle(XNUTheme.white)
                                    .lineLimit(1)

                                Spacer()

                                Text(item.isDirectory ? "DIR" : formatSize(item.sizeBytes))
                                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                                    .foregroundStyle(XNUTheme.muted)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, XNUTheme.pagePadding)
                            .frame(height: XNUTheme.rowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        Rectangle()
                            .fill(XNUTheme.hairline)
                            .frame(height: 0.5)
                            .padding(.leading, XNUTheme.pagePadding)
                    }
                }
            }
        }
    }

    private func filePreview(title: String, content: String) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
                Text(content)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(XNUTheme.pagePadding)
        }
    }

    private var relativeDisplayPath: String {
        let root = workspace.paths.root.standardizedFileURL.path
        let cur = currentDir.standardizedFileURL.path
        if cur.hasPrefix(root) {
            let suffix = String(cur.dropFirst(root.count))
            return suffix.isEmpty ? "/" : suffix
        }
        return cur
    }

    private func reload() {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: currentDir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []
        )) ?? []

        entries = urls.map { url in
            let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            return FileItem(
                id: url.path,
                url: url,
                name: url.lastPathComponent,
                isDirectory: vals?.isDirectory ?? false,
                sizeBytes: Int64(vals?.fileSize ?? 0)
            )
        }
        .sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    private func openFile(_ item: FileItem) {
        selectedFileName = item.name
        if item.sizeBytes > 128 * 1024 {
            selectedPreviewText = "File too large to preview (\(formatSize(item.sizeBytes)))."
            return
        }
        if let data = try? Data(contentsOf: item.url),
           let text = String(data: data, encoding: .utf8) {
            selectedPreviewText = text.isEmpty ? "(empty file)" : text
        } else {
            selectedPreviewText = "Binary file (\(formatSize(item.sizeBytes)))."
        }
    }

    private func formatSize(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        return String(format: "%.1f MB", Double(bytes) / (1024.0 * 1024.0))
    }
}
