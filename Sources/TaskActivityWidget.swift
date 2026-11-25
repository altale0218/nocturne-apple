import ActivityKit
import SwiftUI
import WidgetKit

@main
struct NocturneTaskWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NocturneTaskAttributes.self) { context in
            VStack(alignment: .leading, spacing: 9) {
                Label(title(context), systemImage: icon(context))
                    .font(.headline)
                    .lineLimit(1)
                taskDetails(context)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Image(systemName: icon(context))
                        .font(.system(size: 16, weight: .semibold))
                        .accessibilityHidden(true)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(title(context))
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    taskDetails(context)
                        .padding(.top, 3)
                }
            } compactLeading: {
                Image(systemName: icon(context))
                    .accessibilityLabel(Text(title(context)))
            } compactTrailing: {
                if context.isStale {
                    Image(systemName: "ellipsis").accessibilityLabel("等待任务更新")
                } else if let interval = context.state.testInterval {
                    Text(timerInterval: interval, countsDown: true)
                        .monospacedDigit().lineLimit(1).frame(width: 42)
                } else if let percent = context.state.percent {
                    Text("\(percent)%").monospacedDigit().lineLimit(1)
                } else {
                    Image(systemName: "ellipsis").accessibilityLabel("正在处理")
                }
            } minimal: {
                Image(systemName: icon(context))
                    .accessibilityLabel(Text(title(context)))
            }
        }
    }

    private func taskDetails(_ context: ActivityViewContext<NocturneTaskAttributes>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(context.isStale ? "等待任务更新" : context.state.testInterval != nil ? "剩余时间" : context.state.phase)
                    .lineLimit(1)
                    .layoutPriority(0)
                Spacer(minLength: 0)
                if !context.isStale, let interval = context.state.testInterval {
                    Text(timerInterval: interval, countsDown: true)
                        .frame(width: 48, alignment: .trailing)
                } else if !context.isStale, let metric = metric(context.state) {
                    Text(metric).minimumScaleFactor(0.8).layoutPriority(1)
                }
            }
            .font(.caption)
            .monospacedDigit()
            .lineLimit(1)
            if let interval = context.state.testInterval {
                ProgressView(timerInterval: interval, countsDown: false).labelsHidden()
            } else if let percent = context.state.percent {
                ProgressView(value: Double(percent), total: 100)
            }
        }
    }

    private func icon(_ context: ActivityViewContext<NocturneTaskAttributes>) -> String {
        switch context.attributes.kind {
        case .test: return "timer"
        case .duplicateReview: return "square.on.square"
        case .sync: return "arrow.left.arrow.right"
        case .cache: return "photo.on.rectangle"
        }
    }

    private func title(_ context: ActivityViewContext<NocturneTaskAttributes>) -> String {
        switch context.attributes.kind {
        case .test: return "灵动岛测试"
        case .duplicateReview: return "重复检查"
        case .sync: return "图库同步"
        case .cache: return "缩略图准备"
        }
    }

    private func metric(_ state: NocturneTaskAttributes.ContentState) -> String? {
        if let done = state.done, let total = state.total, total > 0 {
            return "\(bytes(done)) / \(bytes(total))"
        }
        if let done = state.itemsDone, let total = state.itemsTotal, total > 0 {
            return "\(done)/\(total) 项"
        }
        return state.percent.map { "\($0)%" }
    }

    private func bytes(_ count: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: count, countStyle: .file)
    }
}
