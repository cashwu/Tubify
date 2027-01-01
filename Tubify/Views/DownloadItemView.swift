import SwiftUI
import AppKit

/// 單個下載項目視圖
struct DownloadItemView: View {
    let task: DownloadTask
    let onRemove: () -> Void
    let onRetry: () -> Void
    let onShowInFinder: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    /// 確認改名後呼叫；已完成任務改檔失敗時回傳 .failed 並顯示錯誤提示
    let onRename: (String) -> TaskRenameResult

    @State private var isHovering = false
    @State private var showDeleteAlert = false
    @State private var showErrorDetails = false
    @State private var showRenameSheet = false
    /// 改名失敗的訊息先暫存，等改名視窗關閉後再顯示，避免 sheet 與 alert 同時呈現
    @State private var pendingRenameError: String?
    @State private var renameErrorMessage: String?
    @State private var downieErrorMessage: String?

    private static let errorFallbackSummary = String(localized: "無法取得錯誤詳細資訊")

    private func presentRename() {
        showRenameSheet = true
    }

    /// 複製 URL 到剪貼簿
    private func copyURL() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(task.url, forType: .string)
    }

    /// 複製完整錯誤訊息到剪貼簿
    private func copyErrorDetails() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(errorDetails, forType: .string)
    }

    /// 用預設瀏覽器打開 URL
    private func openInBrowser() {
        if let url = URL(string: task.url) {
            NSWorkspace.shared.open(url)
        }
    }

    private func sendToDownie() {
        Task {
            do {
                try await DownieHandoff.live.send(task)
            } catch {
                downieErrorMessage = error.localizedDescription
            }
        }
    }

    /// 檢查是否為 Safari cookies 權限相關錯誤
    private var isPermissionError: Bool {
        guard let error = task.errorMessage else { return false }
        // 只有當錯誤訊息明確提到 Safari cookies 時才視為權限問題
        let isCookiesError = error.contains("cookies") || error.contains("Safari") ||
                             error.contains("Cookies.binarycookies")
        let isPermError = error.contains("Operation not permitted") || error.contains("Permission denied")
        return isCookiesError && isPermError
    }

    private var errorDetails: String {
        guard let errorMessage = task.errorMessage,
              !errorMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return Self.errorFallbackSummary
        }
        return errorMessage
    }

    static func errorSummary(for errorMessage: String?) -> String {
        guard let firstLine = errorMessage?
            .split(whereSeparator: \Character.isNewline)
            .lazy
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }) else {
            return errorFallbackSummary
        }

        guard firstLine.count > 160 else { return firstLine }
        return String(firstLine.prefix(159)) + "…"
    }

    static func statusText(for task: DownloadTask) -> String {
        switch task.status {
        case .postLive:
            return "直播處理中 (請稍後重試)"
        default:
            return task.status.displayText
        }
    }

    static func showsRetryControl(for task: DownloadTask) -> Bool {
        task.status == .failed || task.status == .cancelled || task.status == .scheduled || task.status == .livestreaming || task.status == .postLive
    }

    var body: some View {
        HStack(spacing: 12) {
            // 縮圖
            thumbnailView

            // 資訊
            VStack(alignment: .leading, spacing: 4) {
                // 標題
                titleView

                // URL
                Text(task.url)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                // 進度條和狀態
                HStack(spacing: 8) {
                    if task.status == .downloading {
                        ProgressView(value: task.progress)
                            .progressViewStyle(.linear)


                        Text("\(Int(task.progress * 100))%")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    } else {
                        statusBadge
                    }


                }
            }

            Spacer()

            // 操作按鈕
            actionButtons
        }
        .padding(12)
        .background {
            RoundedRectangle(cornerRadius: 8)
                .fill(isHovering ? Color.secondary.opacity(0.1) : Color.clear)
        }
        .onHover { hovering in
            isHovering = hovering
        }
        .alert(task.status == .downloading ? "取消下載" : "移除項目", isPresented: $showDeleteAlert) {
            Button("取消", role: .cancel) {}
            Button(task.status == .downloading ? "取消下載" : "移除", role: .destructive) {
                onRemove()
            }
        } message: {
            Text(task.status == .downloading ? "確定要取消正在進行的下載嗎？" : "確定要從列表中移除此項目嗎？")
        }
        .alert("下載錯誤", isPresented: $showErrorDetails) {
            Button("複製") {
                copyErrorDetails()
            }
            Button("關閉", role: .cancel) {}
        } message: {
            Text(errorDetails)
        }
        .sheet(isPresented: $showRenameSheet, onDismiss: {
            renameErrorMessage = pendingRenameError
            pendingRenameError = nil
        }) {
            RenameTitleView(currentName: task.displayTitle) { name in
                if case .failed(let message) = onRename(name) {
                    pendingRenameError = message
                }
            }
        }
        .alert("無法重新命名", isPresented: Binding(
            get: { renameErrorMessage != nil },
            set: { if !$0 { renameErrorMessage = nil } }
        )) {
            Button("確定", role: .cancel) {}
        } message: {
            Text(renameErrorMessage ?? "")
        }
        .alert("無法送到 Downie", isPresented: Binding(
            get: { downieErrorMessage != nil },
            set: { if !$0 { downieErrorMessage = nil } }
        )) {
            Button("確定", role: .cancel) {}
        } message: {
            Text(downieErrorMessage ?? "")
        }
        .contextMenu {
            if task.isRenamable {
                Button(action: presentRename) {
                    Label("重新命名…", systemImage: "pencil")
                }
            }

            Button {
                copyURL()
            } label: {
                Label("複製連結", systemImage: "doc.on.doc")
            }

            Button {
                openInBrowser()
            } label: {
                Label("在瀏覽器中打開", systemImage: "safari")
            }

            if DownieHandoff.live.canSend(task) {
                Button(action: sendToDownie) {
                    Label("送到 Downie", systemImage: "arrow.up.forward.app")
                }
            }
        }
    }

    // MARK: - 標題

    /// 雙擊、或以 Tab 聚焦後按 Enter 開啟改名視窗（R1）；播放清單佔位任務不提供改名入口
    @ViewBuilder
    private var titleView: some View {
        let title = Text(task.displayTitle)
            .font(.headline)
            .lineLimit(2)
            .foregroundStyle(.primary)

        if task.isRenamable {
            title
                .focusable()
                .onKeyPress(.return) {
                    presentRename()
                    return .handled
                }
                .onTapGesture(count: 2, perform: presentRename)
                .help("雙擊以重新命名")
                .accessibilityLabel(task.displayTitle)
                .accessibilityHint("重新命名")
                .accessibilityAddTraits(.isButton)
                .accessibilityAction(.default, presentRename)
                .accessibilityAction(named: "重新命名", presentRename)
        } else {
            title
        }
    }

    // MARK: - 縮圖視圖

    @ViewBuilder
    private var thumbnailView: some View {
        if let thumbnailURL = task.thumbnailURL,
           let url = URL(string: thumbnailURL) {
            AsyncImage(url: url) { phase in
                switch phase {
                case .empty:
                    thumbnailPlaceholder
                case .success(let image):
                    image
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 120, height: 68)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                case .failure:
                    thumbnailPlaceholder
                @unknown default:
                    thumbnailPlaceholder
                }
            }
        } else {
            thumbnailPlaceholder
        }
    }

    private var thumbnailPlaceholder: some View {
        RoundedRectangle(cornerRadius: 6)
            .fill(Color.secondary.opacity(0.2))
            .frame(width: 120, height: 68)
            .overlay {
                Image(systemName: "play.rectangle")
                    .font(.title)
                    .foregroundStyle(.secondary)
            }
    }

    // MARK: - 狀態標籤

    @ViewBuilder
    private var statusBadge: some View {
        HStack(spacing: 4) {
            switch task.status {
            case .pending:
                Image(systemName: "clock")
                Text("等待中")
            case .fetchingInfo:
                ProgressView()
                    .controlSize(.small)
                Text("獲取資訊中...")
            case .waitingForMediaSelection:
                Image(systemName: "list.bullet.circle")
                    .foregroundStyle(.blue)
                Text("等待選擇下載選項")
            case .downloading:
                ProgressView()
                    .controlSize(.small)
                Text("下載中")
            case .paused:
                Image(systemName: "pause.circle.fill")
                    .foregroundStyle(.yellow)
                Text("已暫停")
            case .completed:
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                Text("完成")
            case .failed:
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(Self.errorSummary(for: task.errorMessage))
                    .lineLimit(1)
                Button("詳細資訊") {
                    showErrorDetails = true
                }
                .buttonStyle(.link)
                if isPermissionError {
                    Button("前往設定") {
                        PermissionService.shared.openFullDiskAccessSettings()
                    }
                    .buttonStyle(.link)
                    .font(.callout)
                }
            case .cancelled:
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.orange)
                Text("已取消")
            case .scheduled:
                Image(systemName: "clock.badge.exclamationmark")
                    .foregroundStyle(.yellow)
                if let date = task.premiereDate {
                    Text(formatPremiereTime(date))
                } else {
                    Text("尚未首播")
                }
            case .livestreaming:
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(.orange)
                if let endTime = task.expectedEndTime {
                    Text("首播串流中 (預計 \(formatExpectedEndTime(endTime)) 播放完成)")
                } else {
                    Text("首播串流中")
                }
            case .postLive:
                Image(systemName: "gearshape.2")
                    .foregroundStyle(.purple)
                Text(Self.statusText(for: task))
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    /// 格式化首播時間顯示
    private func formatPremiereTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: date) + " 首播 (預計時間)"
    }

    /// 格式化預計播完時間顯示
    private func formatExpectedEndTime(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: date)
    }

    // MARK: - 操作按鈕

    @ViewBuilder
    private var actionButtons: some View {
        HStack(spacing: 8) {
            // 在 Finder 中顯示（已完成時）
            if task.status == .completed {
                Button(action: onShowInFinder) {
                    Image(systemName: "folder")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("在 Finder 中顯示")
                .help("在 Finder 中顯示")
            }

            // 暫停按鈕（下載中或等待中時顯示）
            if task.status == .downloading || task.status == .pending {
                Button(action: onPause) {
                    Image(systemName: "pause.circle")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("暫停")
                .help("暫停")
            }

            // 繼續按鈕（暫停時顯示）
            if task.status == .paused {
                Button(action: onResume) {
                    Image(systemName: "play.circle")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("繼續")
                .help("繼續")
            }

            // 重試按鈕（失敗、取消、首播尚未開始、首播串流中或直播處理中時）
            if Self.showsRetryControl(for: task) {
                Button(action: onRetry) {
                    Image(systemName: "arrow.clockwise")
                        .font(.title2)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("重試")
                .help("重試")
            }

            // 移除/取消按鈕
            Button(action: {
                showDeleteAlert = true
            }) {
                Image(systemName: task.status == .downloading ? "xmark.circle" : "trash")
                    .font(.title2)
                    .foregroundStyle(task.status == .downloading ? .orange : .secondary)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(task.status == .downloading ? "取消下載" : "移除")
            .help(task.status == .downloading ? "取消下載" : "移除")
        }
        .opacity(isHovering ? 1 : 0.5)
    }
}

#Preview {
    VStack(spacing: 0) {
        DownloadItemView(
            task: DownloadTask(
                url: "https://www.youtube.com/watch?v=dQw4w9WgXcQ",
                title: "Rick Astley - Never Gonna Give You Up",
                thumbnailURL: "https://i.ytimg.com/vi/dQw4w9WgXcQ/mqdefault.jpg",
                status: .downloading,
                progress: 0.45
            ),
            onRemove: {},
            onRetry: {},
            onShowInFinder: {},
            onPause: {},
            onResume: {},
            onRename: { _ in .unchanged }
        )

        Divider()

        DownloadItemView(
            task: DownloadTask(
                url: "https://www.youtube.com/watch?v=abc123",
                title: "Some Video Title That Is Very Long And Will Be Truncated",
                status: .pending
            ),
            onRemove: {},
            onRetry: {},
            onShowInFinder: {},
            onPause: {},
            onResume: {},
            onRename: { _ in .unchanged }
        )

        Divider()

        DownloadItemView(
            task: DownloadTask(
                url: "https://www.youtube.com/watch?v=paused123",
                title: "Paused Video Example",
                status: .paused
            ),
            onRemove: {},
            onRetry: {},
            onShowInFinder: {},
            onPause: {},
            onResume: {},
            onRename: { _ in .unchanged }
        )

        Divider()

        DownloadItemView(
            task: DownloadTask(
                url: "https://www.youtube.com/watch?v=xyz789",
                title: "Completed Video",
                status: .completed
            ),
            onRemove: {},
            onRetry: {},
            onShowInFinder: {},
            onPause: {},
            onResume: {},
            onRename: { _ in .unchanged }
        )
    }
    .padding()
    .frame(width: 600)
}
