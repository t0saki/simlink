import SwiftUI

extension EnvironmentValues {
    /// 当前是不是左右分栏（regular 宽度）。详情页可据此决定要不要显示"返回"之外的关闭按钮等。
    @Entry var isSplitLayout = false
}

/// 信息、电话两个 tab 共用的列表 + 详情容器。
///
/// - 宽（Duo 展开、iPad）：真正的两栏，左列表右详情，详情为空时显示占位。
/// - 窄（Duo 折叠、普通 iPhone）：单栏的栈，选中即推入详情，返回即清空选中。
///
/// 选中项只由外部绑定驱动（通常绑到 `AppNavigation`），所以折叠/展开切换时选中的项不丢。
/// "什么时候算宽"只在这里判断：水平 size class 为 regular，或者竖直方向不是 compact 且可用宽度 ≥ 600pt。
/// 后一条是给 Duo 内屏（669pt）兜底：SDK 没写明它报哪个 size class，按宽度判断两种情况都对。
///
/// 用法：`sidebar` 必须是 `List(selection: $selection)`，行用 `.tag(id)` 或 `NavigationLink(value: id)`；
/// `detail` 会被包在一个 `NavigationStack` 里，可以继续 push。
struct AdaptiveSplitView<Selection: Hashable, Sidebar: View, Detail: View, Placeholder: View>: View {
    @Binding var selection: Selection?
    private let sidebar: Sidebar
    private let detail: (Selection) -> Detail
    private let placeholder: Placeholder

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// 只是布局测量值，不是选中状态。
    @State private var width: CGFloat?

    /// 低于这个宽度两栏会太挤（侧栏 300 + 详情至少 300）。
    static var minimumSplitWidth: CGFloat { 600 }

    init(
        selection: Binding<Selection?>,
        @ViewBuilder sidebar: () -> Sidebar,
        @ViewBuilder detail: @escaping (Selection) -> Detail,
        @ViewBuilder placeholder: () -> Placeholder
    ) {
        _selection = selection
        self.sidebar = sidebar()
        self.detail = detail
        self.placeholder = placeholder()
    }

    private var isSplit: Bool {
        #if DEBUG
        if let forced = DebugLayout.shared.forcedSplit { return forced }
        #endif
        if horizontalSizeClass == .regular { return true }
        guard verticalSizeClass != .compact, let width else { return false }
        return width >= Self.minimumSplitWidth
    }

    /// 单栏时显示哪一栏完全由选中项决定：代码里清空选中（删掉当前会话、深链回首页）也能退回列表，
    /// 而不是停在一个空的详情占位页上。
    private var compactColumn: Binding<NavigationSplitViewColumn> {
        Binding(
            get: { selection == nil ? .sidebar : .detail },
            set: { column in
                if column == .sidebar, selection != nil { selection = nil }
            }
        )
    }

    var body: some View {
        // 两栏时侧栏常驻（.all + 去掉侧栏开关），像系统"信息"那样不让列表被收起。
        NavigationSplitView(columnVisibility: .constant(.all), preferredCompactColumn: compactColumn) {
            sidebar
                .navigationSplitViewColumnWidth(min: 300, ideal: 340, max: 420)
                .toolbar(removing: .sidebarToggle)
        } detail: {
            NavigationStack {
                if let selection {
                    detail(selection)
                        // 换一个选中项就是换一个页面，避免沿用上一个的滚动位置和局部状态。
                        .id(selection)
                } else {
                    placeholder
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        // 按宽度判定为两栏时，让分栏容器也按 regular 排版；否则它会跟着系统的 compact 折成单栏。
        .environment(\.horizontalSizeClass, isSplit ? .regular : .compact)
        .environment(\.isSplitLayout, isSplit)
        #if DEBUG
        .frame(maxWidth: DebugLayout.shared.forcedSplit == false ? DebugLayout.compactWidth : .infinity)
        #endif
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width = $0 }
    }
}

#if DEBUG
/// 调试用：强制两栏 / 单栏，用来在 iPad 上模拟 Duo 折叠、展开的切换（`simlink://debug/layout?mode=…`）。
@MainActor
@Observable
final class DebugLayout {
    static let shared = DebugLayout()
    /// nil 跟随系统；false 强制单栏并把内容限宽成手机宽度。
    var forcedSplit: Bool?
    static let compactWidth: CGFloat = 390
}
#endif

#Preview("分栏") {
    @Previewable @State var selection: Int? = 2
    AdaptiveSplitView(selection: $selection) {
        List(1..<20, id: \.self, selection: $selection) { i in
            Text("第 \(i) 项").tag(i)
        }
        .navigationTitle("列表")
    } detail: { i in
        Text("详情 \(i)").navigationTitle("详情")
    } placeholder: {
        ContentUnavailableView("未选择", systemImage: "sidebar.left")
    }
}
