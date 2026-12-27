import SwiftUI
import UniformTypeIdentifiers
import XNUBoxCore

/// Вкладка `Packages` — строгий чёрно-белый менеджер пакетов Procursus ARM64.
/// Чистый поиск, 1-строчный монохромный баннер ошибки с `Retry`, редактируемый URL репозитория
/// и одновысотные строки с кнопками `GET` / `REMOVE`.
struct PackagesView: View {
    @ObservedObject var packages: PackageManager

    @State private var query: String = ""
    @State private var scope: PackageScope = .available
    @State private var showRepoEditor: Bool = false
    @State private var showLocalDebImporter: Bool = false
    @State private var busyPackageName: String?

    enum PackageScope: String, CaseIterable {
        case available = "Available"
        case installed = "Installed"
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: XNUTheme.blockSpacing) {
                    searchBar
                    actionRow
                    if showRepoEditor {
                        repoEditorCard
                    }
                    if let errorText = packages.lastError {
                        errorStrip(errorText)
                    } else if let status = packages.statusMessage, !status.isEmpty {
                        statusStrip(status)
                    }
                    scopeBar
                    packageList
                }
                .padding(.horizontal, XNUTheme.pagePadding)
                .padding(.vertical, XNUTheme.blockSpacing)
            }
            .background(XNUTheme.black)
        }
        .background(XNUTheme.black)
        .fileImporter(
            isPresented: $showLocalDebImporter,
            allowedContentTypes: [.data, .item]
        ) { result in
            if case let .success(url) = result {
                Task {
                    _ = try? await packages.installLocalDeb(from: url)
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        ZStack {
            HStack {
                Text("\(packages.index.count)")
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .monospacedDigit()
                    .frame(minWidth: 32, alignment: .leading)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        showRepoEditor.toggle()
                    }
                } label: {
                    Image(systemName: showRepoEditor ? "xmark" : "slider.horizontal.3")
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(XNUTheme.white)
                        .frame(width: 32, height: 32, alignment: .trailing)
                }
                .buttonStyle(.plain)
            }

            Text("Packages")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(XNUTheme.white)
                .lineLimit(1)
        }
        .padding(.horizontal, XNUTheme.pagePadding)
        .frame(height: 44)
        .background(XNUTheme.black)
        .overlay(alignment: .bottom) {
            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
        }
    }

    // MARK: - Search & Actions

    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(XNUTheme.secondary)

            TextField("Search packages", text: $query)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 13, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .tint(XNUTheme.white)

            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(XNUTheme.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
        )
    }

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                Task { await packages.refreshIndex() }
            } label: {
                HStack(spacing: 6) {
                    if packages.isRefreshing {
                        ProgressView()
                            .tint(XNUTheme.black)
                            .scaleEffect(0.7)
                    }
                    Text(packages.isRefreshing ? "Updating…" : "Refresh Index")
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(MonoPrimaryButtonStyle())
            .disabled(packages.isRefreshing)

            Button {
                showLocalDebImporter = true
            } label: {
                Text("Local .deb")
                    .lineLimit(1)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(MonoSecondaryButtonStyle())
        }
    }

    private var repoEditorCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Repository")
                    .font(.system(size: 12, weight: .semibold, design: .monospaced))
                    .foregroundStyle(XNUTheme.white)
                Spacer()
                Button("Default") {
                    packages.resetDefaultRepository()
                }
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
            }

            TextField("Base URL", text: $packages.repositoryBaseURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(XNUTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))

            TextField("Distribution path", text: $packages.distributionPath)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XNUTheme.white)
                .padding(.horizontal, 10)
                .frame(height: 36)
                .background(XNUTheme.elevated)
                .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
        }
        .xnuCard()
    }

    private func errorStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            MonoStatusBadge(.error)
            Text(message)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Button("Retry") {
                Task { await packages.refreshIndex() }
            }
            .buttonStyle(MonoSecondaryButtonStyle(compact: true))
        }
        .padding(.horizontal, 12)
        .frame(height: 44)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                .strokeBorder(XNUTheme.white.opacity(0.28), lineWidth: 0.5)
        )
    }

    private func statusStrip(_ message: String) -> some View {
        HStack(spacing: 8) {
            Text("●")
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
            Text(message)
                .font(.system(size: 11, weight: .regular, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous)
                .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
        )
    }

    private var scopeBar: some View {
        HStack(spacing: 4) {
            ForEach(PackageScope.allCases, id: \.self) { item in
                let active = scope == item
                let count = item == .available ? packages.index.count : packages.installed.count
                Button {
                    scope = item
                } label: {
                    Text("\(item.rawValue) (\(count))")
                        .font(.system(size: 12, weight: active ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(active ? XNUTheme.black : XNUTheme.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 34)
                        .background(active ? XNUTheme.white : Color.clear)
                        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(3)
        .background(XNUTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: XNUTheme.cardRadius, style: .continuous)
                .strokeBorder(XNUTheme.hairline, lineWidth: 0.5)
        )
    }

    // MARK: - Package List

    @ViewBuilder
    private var packageList: some View {
        if scope == .installed {
            let items = filteredInstalled
            if items.isEmpty {
                emptyBox("No installed packages")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, pkg in
                        packageRow(
                            name: pkg.name,
                            subtitle: "\(pkg.version) · \(pkg.installedFiles.count) files",
                            isInstalled: true,
                            isBusy: busyPackageName == pkg.name
                        ) {
                            _ = try? packages.uninstall(name: pkg.name)
                        }
                        if idx < items.count - 1 {
                            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
                        }
                    }
                }
                .xnuCard(padding: 0)
            }
        } else {
            let items = Array(packages.search(query).prefix(100))
            if items.isEmpty {
                emptyBox(packages.index.isEmpty ? "Tap Refresh Index to load Procursus ARM64" : "No matching packages")
            } else {
                VStack(spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.element.id) { idx, pkg in
                        let alreadyInstalled = packages.installed.contains(where: { $0.name == pkg.name })
                        packageRow(
                            name: pkg.name,
                            subtitle: pkg.version,
                            isInstalled: alreadyInstalled,
                            isBusy: busyPackageName == pkg.name
                        ) {
                            if alreadyInstalled {
                                _ = try? packages.uninstall(name: pkg.name)
                            } else {
                                busyPackageName = pkg.name
                                Task {
                                    defer { busyPackageName = nil }
                                    _ = try? await packages.installFromIndex(name: pkg.name)
                                }
                            }
                        }
                        if idx < items.count - 1 {
                            Rectangle().fill(XNUTheme.hairline).frame(height: 0.5)
                        }
                    }
                }
                .xnuCard(padding: 0)
            }
        }
    }

    private func packageRow(
        name: String,
        subtitle: String,
        isInstalled: Bool,
        isBusy: Bool,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(XNUTheme.white)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11, weight: .regular, design: .monospaced))
                    .foregroundStyle(XNUTheme.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            if isBusy {
                ProgressView()
                    .tint(XNUTheme.white)
                    .scaleEffect(0.75)
                    .frame(width: 68, height: 30)
            } else if isInstalled {
                Button("REMOVE", action: action)
                    .buttonStyle(MonoSecondaryButtonStyle(compact: true))
            } else {
                Button("GET", action: action)
                    .buttonStyle(MonoPrimaryButtonStyle(compact: true))
            }
        }
        .padding(.horizontal, XNUTheme.cardPadding)
        .frame(height: 56)
    }

    private func emptyBox(_ text: String) -> some View {
        VStack(spacing: 8) {
            Text("○")
                .font(.system(size: 20, design: .monospaced))
                .foregroundStyle(XNUTheme.muted)
            Text(text)
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(XNUTheme.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .xnuCard()
    }

    private var filteredInstalled: [InstalledDebPackage] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return packages.installed }
        return packages.installed.filter { $0.name.lowercased().contains(trimmed) }
    }
}
