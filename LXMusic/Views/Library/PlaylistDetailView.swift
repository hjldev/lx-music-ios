import SwiftUI
import UniformTypeIdentifiers

/// Displays tracks inside a local/custom playlist with search filtering, reordering,
/// online sync (if linked to a remote songlist), and `.lxmc` export.
struct PlaylistDetailView: View {
    let listId: String
    let accentColor: Color

    @Environment(AppEnvironment.self) private var env
    @Environment(LibraryStore.self) private var library
    @Environment(PlayerController.self) private var player
    @Environment(FavoriteCacheStore.self) private var favoriteCache
    @Environment(UserApiStore.self) private var userApiStore

    @State private var filterText = ""
    @State private var isSyncing = false
    @State private var showClearConfirm = false
    @State private var showClearCacheConfirm = false
    @State private var showExporter = false
    @State private var exportDoc: LXMCExportDocument?

    private var isLoveList: Bool {
        listId == BuiltInListID.love
    }

    private var playlist: UserPlaylist? {
        library.playlist(for: listId)
    }

    private var displayedTracks: [MusicInfo] {
        let all = playlist?.list ?? []
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter {
            $0.name.lowercased().contains(q)
                || $0.singer.lowercased().contains(q)
                || $0.meta.albumName.lowercased().contains(q)
        }
    }

    var body: some View {
        let allTracks = playlist?.list ?? []

        Group {
            if allTracks.isEmpty {
                ContentUnavailableView(
                    "歌单还是空的",
                    systemImage: "music.note",
                    description: Text("可以从搜索、排行榜或歌单广场添加喜欢的歌曲")
                )
            } else {
                List {
                    Section {
                        HStack(spacing: 12) {
                            Button {
                                player.playFromLibrary(listId: listId, index: 0)
                            } label: {
                                Label("播放全部（\(allTracks.count)）", systemImage: "play.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(accentColor)

                            if playlist?.source != nil && playlist?.sourceListId != nil {
                                Button {
                                    Task { await syncOnline() }
                                } label: {
                                    if isSyncing {
                                        ProgressView()
                                            .frame(width: 24)
                                    } else {
                                        Label("同步更新", systemImage: "arrow.clockwise")
                                            .font(.subheadline.weight(.medium))
                                    }
                                }
                                .buttonStyle(.bordered)
                                .tint(accentColor)
                                .disabled(isSyncing)
                            }
                        }
                        .listRowSeparator(.hidden)

                        if isLoveList {
                            favoriteCacheBanner(tracks: allTracks)
                                .listRowSeparator(.hidden)
                        }
                    }

                    Section {
                        ForEach(Array(displayedTracks.enumerated()), id: \.element.id) { idx, track in
                            MusicRowView(
                                track: track,
                                index: idx,
                                showSourceBadge: true,
                                accentColor: accentColor,
                                onTap: {
                                    if let realIdx = allTracks.firstIndex(where: { $0.id == track.id }) {
                                        player.playFromLibrary(listId: listId, index: realIdx)
                                    }
                                },
                                onRemove: {
                                    library.removeTracks(ids: [track.id], from: listId)
                                    env.showToast("已移除「\(track.name)」")
                                }
                            )
                        }
                        .onDelete { offsets in
                            guard filterText.isEmpty else { return }
                            library.removeTracks(at: offsets, from: listId)
                        }
                        .onMove { from, to in
                            guard filterText.isEmpty else { return }
                            library.moveTracks(in: listId, from: from, to: to)
                        }
                    }
                }
                .listStyle(.plain)
                .searchable(text: $filterText, prompt: "在歌单内搜索歌曲或歌手")
                .safeAreaInset(edge: .bottom) {
                    if player.currentTrack != nil {
                        Color.clear.frame(height: 76)
                    }
                }
            }
        }
        .navigationTitle(playlist?.displayName ?? "歌单")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !allTracks.isEmpty && filterText.isEmpty {
                    EditButton()
                }
                Menu {
                    if let pl = playlist, !pl.list.isEmpty {
                        Button {
                            if let data = try? LXMCBackupCodec.exportSinglePlaylistLXMC(pl) {
                                exportDoc = LXMCExportDocument(data: data)
                                showExporter = true
                            }
                        } label: {
                            Label("导出此歌单 (.lxmc)", systemImage: "square.and.arrow.up")
                        }
                        if isLoveList && favoriteCache.cachedCount > 0 {
                            Button(role: .destructive) {
                                showClearCacheConfirm = true
                            } label: {
                                Label("清空收藏缓存（\(favoriteCache.formattedTotalSize)）", systemImage: "internaldrive")
                            }
                        }
                        Button(role: .destructive) {
                            showClearConfirm = true
                        } label: {
                            Label("清空歌单", systemImage: "trash")
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .confirmationDialog("确认清空「\(playlist?.displayName ?? "")」内的全部歌曲？", isPresented: $showClearConfirm, titleVisibility: .visible) {
            Button("清空全部", role: .destructive) {
                library.clearTracks(in: listId)
                env.showToast("已清空歌单")
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("确认清空全部收藏歌曲的本地离线缓存？", isPresented: $showClearCacheConfirm, titleVisibility: .visible) {
            Button("清空缓存", role: .destructive) {
                favoriteCache.clearAllCaches()
                env.showToast("已清空收藏离线缓存")
            }
            Button("取消", role: .cancel) {}
        }
        .fileExporter(
            isPresented: $showExporter,
            document: exportDoc,
            contentType: .data,
            defaultFilename: "lx_list_part_\(playlist?.displayName ?? "playlist").lxmc"
        ) { result in
            if case .success = result {
                env.showToast("歌单已导出")
            }
        }
    }

    @ViewBuilder
    private func favoriteCacheBanner(tracks: [MusicInfo]) -> some View {
        let cachedInList = favoriteCache.cachedCount(in: tracks)
        let uncachedCount = max(0, tracks.count - cachedInList)

        HStack(spacing: 10) {
            Image(systemName: favoriteCache.isDownloadingAny ? "arrow.down.circle" : "checkmark.icloud")
                .font(.body)
                .foregroundStyle(cachedInList == tracks.count && !tracks.isEmpty ? .green : accentColor)

            VStack(alignment: .leading, spacing: 2) {
                Text("离线缓存：\(cachedInList) / \(tracks.count) 首")
                    .font(.caption.weight(.semibold))
                Text(
                    favoriteCache.isDownloadingAny
                        ? "正在后台缓存（剩余 \(favoriteCache.activeDownloadCount) 首）· 已占用 \(favoriteCache.formattedTotalSize)"
                        : "已占用 \(favoriteCache.formattedTotalSize)"
                )
                .font(.caption2)
                .foregroundStyle(.secondary)
            }

            Spacer()

            if favoriteCache.isDownloadingAny {
                Button("停止") {
                    favoriteCache.cancelAllPending()
                    env.showToast("已停止缓存队列")
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else if uncachedCount > 0 {
                Button("缓存全部") {
                    guard userApiStore.activeScript != nil && userApiStore.runtimeStatus.isInitialized else {
                        env.showToast("请先在「设置 -> 自定义音源」配置并启用音源")
                        return
                    }
                    favoriteCache.enqueueAll(tracks)
                    env.showToast("开始缓存 \(uncachedCount) 首未缓存歌曲")
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .tint(accentColor)
                .controlSize(.small)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func syncOnline() async {
        isSyncing = true
        defer { isSyncing = false }
        do {
            let count = try await library.syncOnlinePlaylist(id: listId)
            env.showToast("同步完成，共 \(count) 首歌曲")
        } catch {
            env.showToast("同步失败：\(error.localizedDescription)")
        }
    }
}
