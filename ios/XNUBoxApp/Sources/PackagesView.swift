import SwiftUI
import UniformTypeIdentifiers
import XNUBoxCore

struct PackagesView: View {
    @ObservedObject var packages: PackageManager
    @State private var searchQuery = ""
    @State private var showDebImporter = false
    @State private var importError: String?

    var body: some View {
        VStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Пакеты Procursus ARM64")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(XNUTheme.textPrimary)
                    Spacer()
                    StatusChip(label: "STAGE", value: packages.currentStage.rawValue, tint: XNUTheme.cyan)
                }

                TextField("URL репозитория", text: $packages.repositoryBaseURL)
                    .font(.system(size: 11.5, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(8)
                    .background(RoundedRectangle(cornerRadius: 8).fill(XNUTheme.obsidian.opacity(0.6)))
                    .foregroundStyle(XNUTheme.textPrimary)

                HStack(spacing: 8) {
                    Button("Обновить индекс") {
                        Task { await packages.refreshIndex() }
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(XNUTheme.cyan)

                    Button("Локальный .deb") {
                        showDebImporter = true
                    }
                    .buttonStyle(.bordered)
                    .tint(XNUTheme.mint)
                }

                if let msg = packages.statusMessage {
                    Text(msg)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(XNUTheme.textMuted)
                }
                if let importError {
                    Text(importError)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(XNUTheme.coral)
                }
            }
            .padding(12)
            .xnuGlass()
            .padding(.horizontal, 12)

            TextField("Поиск по имени или описанию", text: $searchQuery)
                .font(.system(size: 12.5, design: .monospaced))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .xnuGlass(cornerRadius: 10)
                .padding(.horizontal, 12)
                .foregroundStyle(XNUTheme.textPrimary)

            ScrollView {
                LazyVStack(spacing: 8) {
                    if !packages.installed.isEmpty {
                        Section {
                            ForEach(packages.installed) { pkg in
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack {
                                        Text("\(pkg.name) \(pkg.version)")
                                            .font(.system(size: 12, weight: .bold, design: .monospaced))
                                            .foregroundStyle(XNUTheme.mint)
                                        Spacer()
                                        Text(pkg.architecture)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(XNUTheme.textMuted)
                                        Button("Remove") {
                                            do {
                                                _ = try packages.uninstall(name: pkg.name)
                                                importError = nil
                                            } catch {
                                                importError = error.localizedDescription
                                            }
                                        }
                                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                                        .buttonStyle(.bordered)
                                        .tint(XNUTheme.coral)
                                    }
                                    Text(pkg.patchSummary)
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .foregroundStyle(XNUTheme.textMuted)
                                }
                                .padding(10)
                                .xnuGlass(cornerRadius: 10, border: XNUTheme.mint.opacity(0.25))
                            }
                        } header: {
                            HStack {
                                Text("Установленные (\(packages.installed.count))")
                                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                                    .foregroundStyle(XNUTheme.mint)
                                Spacer()
                            }
                        }
                    }

                    let results = packages.search(searchQuery).prefix(80)
                    if results.isEmpty {
                        Text("Индекс пуст. Нажмите «Обновить индекс» (при наличии сети загрузится Procursus Packages) или импортируйте локальный .deb.")
                            .font(.system(size: 12))
                            .foregroundStyle(XNUTheme.textMuted)
                            .multilineTextAlignment(.center)
                            .padding(24)
                    } else {
                        ForEach(Array(results)) { item in
                            HStack(alignment: .top, spacing: 10) {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("\(item.name) \(item.version)")
                                        .font(.system(size: 12, weight: .bold, design: .monospaced))
                                        .foregroundStyle(XNUTheme.textPrimary)
                                    Text(item.description)
                                        .font(.system(size: 11))
                                        .foregroundStyle(XNUTheme.textMuted)
                                        .lineLimit(2)
                                }
                                Spacer()
                                Button("Install") {
                                    Task {
                                        do {
                                            _ = try await packages.installFromIndex(name: item.name)
                                            importError = nil
                                        } catch {
                                            importError = error.localizedDescription
                                        }
                                    }
                                }
                                .font(.system(size: 11, weight: .bold, design: .monospaced))
                                .buttonStyle(.bordered)
                                .tint(XNUTheme.cyan)
                            }
                            .padding(10)
                            .xnuGlass(cornerRadius: 10)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 12)
            }
        }
        .padding(.top, 8)
        .background(XNUTheme.obsidian.ignoresSafeArea())
        .fileImporter(
            isPresented: $showDebImporter,
            allowedContentTypes: [.data],
            allowsMultipleSelection: false
        ) { result in
            if case let .success(urls) = result, let url = urls.first {
                Task {
                    do {
                        _ = try await packages.installLocalDeb(from: url)
                        importError = nil
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            }
        }
    }
}
