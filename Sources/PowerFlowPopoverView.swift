import SwiftUI
import AppKit
import ServiceManagement

// MARK: - 整体弹窗面板 (纯正 Mac 单层原生 Popover 架构)
struct PowerFlowPopoverView: View {
    @ObservedObject var model: PowerModel

    @State private var isPowerBtnHovered = false
    @State private var isLaunchBtnHovered = false
    @State private var launchAtLoginEnabled = false

    var body: some View {
        VStack(spacing: 10) {
            // --- 顶部状态栏 ---
            HStack(alignment: .center) {
                HStack(spacing: 5) {
                    Image(systemName: "bolt.horizontal.fill")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundColor(.orange)
                    Text("POWER FLOW")
                        .font(.system(size: 10, weight: .heavy, design: .rounded))
                        .tracking(0.8)
                        .foregroundColor(.primary.opacity(0.82))
                }

                Spacer()

                // 供电模式胶囊
                HStack(spacing: 4) {
                    Circle()
                        .fill(stateColor)
                        .frame(width: 5.5, height: 5.5)
                        .shadow(color: stateColor.opacity(0.8), radius: 2)
                    Text(model.state.rawValue)
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundColor(stateColor)
                }
                .padding(.horizontal, 7.5)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(stateColor.opacity(0.12))
                        .overlay(Capsule().stroke(stateColor.opacity(0.25), lineWidth: 0.8))
                )
                .help(stateTooltip)

                // 电池电量气泡 (含健康度)
                HStack(spacing: 3.5) {
                    Image(systemName: batteryIcon)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundColor(model.isCharging ? .mint : .primary)
                    Text("\(model.batteryPercent)%")
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                }
                .foregroundColor(.primary)
                .padding(.horizontal, 7)
                .padding(.vertical, 3.5)
                .background(
                    Capsule()
                        .fill(Color.primary.opacity(0.06))
                        .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.8))
                )
                .help("当前电池电量: \(model.batteryPercent)%\n电池健康度: \(model.batteryHealthPercent)%")
            }
            .padding(.horizontal, 2)

            // --- 核心：基于实际模块坐标与高度动态生成的 3 级全流向能量桑基图 ---
            LivePowerFlowSankey(model: model)

            // --- 60 秒实时总功耗趋势微图 (Sparkline) ---
            if model.powerHistory.count >= 2 {
                PowerSparklineView(
                    samples: model.powerHistory,
                    accentColor: model.isExternalConnected ? .blue : .orange
                )
            }

            // --- 底部精炼指标行 ---
            HStack(spacing: 8) {
                HStack(spacing: 4.5) {
                    Image(systemName: "arrow.left.arrow.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(netFlowColor)
                    Text(netFlowText)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4.5)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(7)
                .pointingHand()
                .help("电池实时净功率流向")

                HStack(spacing: 4.5) {
                    Image(systemName: "clock")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundColor(.blue)
                    Text(timeText)
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4.5)
                .frame(maxWidth: .infinity)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(7)
                .pointingHand()
                .help(timeTooltip)
            }
            .foregroundColor(.secondary)

            Divider()
                .opacity(0.18)

            // --- 底部硬件传感器参数、开机自启与退出 ---
            HStack {
                HStack(spacing: 10) {
                    Label(String(format: "%.1f°C", model.temperature), systemImage: "thermometer.medium")
                        .help(tempTooltip)
                    Label("\(model.cycleCount)次循环", systemImage: "arrow.triangle.2.circlepath")
                        .help("电池循环次数: \(model.cycleCount) 次 · 健康度 \(model.batteryHealthPercent)%")
                    Label(String(format: "%.2fV", model.voltage), systemImage: "bolt.shield")
                        .help("电池实时电压: \(String(format: "%.2fV", model.voltage)) · 电流: \(String(format: "%.2fA", model.amperage))")
                }
                .font(.system(size: 9.5, weight: .medium))
                .foregroundColor(.secondary.opacity(0.85))

                Spacer()

                HStack(spacing: 4) {
                    Button(action: toggleLaunchAtLogin) {
                        Image(systemName: launchAtLoginEnabled ? "bolt.badge.checkmark.fill" : "bolt.badge.clock")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundColor(launchAtLoginEnabled ? .mint : (isLaunchBtnHovered ? .primary : .secondary.opacity(0.65)))
                            .padding(5)
                            .background(
                                Circle()
                                    .fill(isLaunchBtnHovered ? Color.primary.opacity(0.08) : Color.clear)
                            )
                            .scaleEffect(isLaunchBtnHovered ? 1.12 : 1.0)
                            .animation(.spring(response: 0.2), value: isLaunchBtnHovered)
                    }
                    .buttonStyle(.plain)
                    .pointingHand()
                    .onHover { isLaunchBtnHovered = $0 }
                    .help(launchAtLoginEnabled ? "开机自启动: 已开启（点击关闭）" : "开机自启动: 未开启（点击开启）")

                    Button(action: {
                        NSApplication.shared.terminate(nil)
                    }) {
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(isPowerBtnHovered ? .red : .secondary.opacity(0.65))
                            .padding(5)
                            .background(
                                Circle()
                                    .fill(isPowerBtnHovered ? Color.red.opacity(0.15) : Color.clear)
                            )
                            .scaleEffect(isPowerBtnHovered ? 1.15 : 1.0)
                            .animation(.spring(response: 0.2), value: isPowerBtnHovered)
                    }
                    .buttonStyle(.plain)
                    .pointingHand()
                    .onHover { isPowerBtnHovered = $0 }
                    .help("退出 Live Power Flow")
                }
            }
            .padding(.horizontal, 2)
        }
        .padding(13)
        .frame(width: 366)
        .background(
            VisualEffectBlur(material: .popover, blendingMode: .behindWindow)
        )
        .onAppear {
            model.setPopoverVisible(true)
            refreshLaunchAtLoginState()
        }
        .onDisappear {
            model.setPopoverVisible(false)
        }
    }

    private func refreshLaunchAtLoginState() {
        launchAtLoginEnabled = (SMAppService.mainApp.status == .enabled)
    }

    private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            print("LaunchAtLogin toggle failed: \(error)")
        }
        refreshLaunchAtLoginState()
    }

    private var tempTooltip: String {
        if model.gpuTemperature > 1.0 {
            return String(format: "CPU 核心均温: %.1f°C · GPU 核心均温: %.1f°C", model.temperature, model.gpuTemperature)
        }
        return String(format: "处理器实时温度: %.1f°C", model.temperature)
    }

    private var stateColor: Color {
        switch model.state {
        case .charging: return .mint
        case .hybrid: return .orange
        case .bypass: return .cyan
        case .battery: return .orange
        }
    }

    private var stateTooltip: String {
        switch model.state {
        case .charging: return "正在使用外部适配器向电池充电"
        case .hybrid: return "当前整机高负荷消耗超过了充电器额定功率，电池正在协助供电"
        case .bypass: return "外接电源直通电脑供电，电池处于待机状态"
        case .battery: return "正在由纯电池放电供电"
        }
    }

    private var netFlowColor: Color {
        if model.batteryWatts > 0.05 {
            return .mint
        } else if model.batteryWatts < -0.05 {
            return .orange
        }
        return .secondary
    }

    private var netFlowText: String {
        switch model.state {
        case .charging:
            return String(format: "充入: +%.1fW", model.batteryWatts)
        case .hybrid:
            return String(format: "协助: -%.1fW", abs(model.batteryWatts))
        case .bypass:
            return "电源直供 (0.0W)"
        case .battery:
            return String(format: "放电: -%.1fW", abs(model.batteryWatts))
        }
    }

    private var timeText: String {
        switch model.state {
        case .charging:
            return formatMinutes(model.timeRemainingMinutes, prefix: "充满")
        case .hybrid:
            return "充电器已拉满"
        case .bypass:
            return "电源已连接"
        case .battery:
            return formatMinutes(model.timeRemainingMinutes, prefix: "续航")
        }
    }

    private var timeTooltip: String {
        switch model.state {
        case .charging:
            return "预计充满时间: \(formatMinutes(model.timeRemainingMinutes, prefix: ""))\n(来自系统官方充电功率滑动积分)"
        case .battery:
            let sysTimeStr = model.timeRemainingSystemMins > 0 ? formatMinutes(model.timeRemainingSystemMins, prefix: "") : "计算中..."
            let physTimeStr = formatMinutes(model.timeRemainingMinutes, prefix: "")
            return "实时动态续航: \(physTimeStr)\n(基于当前 \(String(format: "%.1fW", abs(model.batteryWatts))) 电池输出与可用电量实时换算)\n\nmacOS 慢速平滑时间: \(sysTimeStr)\n(苹果系统慢速历史指数移动平均，随负荷变动延迟较大)"
        case .hybrid:
            return "当前高负荷下外部输入不足，电池正在放电协助"
        case .bypass:
            return "外部电源直通电脑硬件供电，电池待机无需充电"
        }
    }

    private var batteryIcon: String {
        let p = model.batteryPercent
        if model.isCharging { return "battery.100percent.bolt" }
        if p >= 90 { return "battery.100" }
        if p >= 75 { return "battery.75" }
        if p >= 50 { return "battery.50" }
        if p >= 25 { return "battery.25" }
        return "battery.0"
    }

    private func formatMinutes(_ mins: Int, prefix: String) -> String {
        guard mins > 0 && mins < 1000 else { return "计算中..." }
        let h = mins / 60
        let m = mins % 60
        if h > 0 {
            return "\(prefix) \(h)h \(m)m"
        }
        return "\(prefix) \(m)分"
    }
}

// MARK: - 60 秒极简功耗趋势微图 (Sparkline)
private struct PowerSparklineView: View {
    let samples: [Double]
    let accentColor: Color

    var body: some View {
        let minVal = samples.min() ?? 0.0
        let maxVal = samples.max() ?? 1.0
        let avgVal = samples.reduce(0.0, +) / Double(max(1, samples.count))
        let latestVal = samples.last ?? 0.0

        HStack(spacing: 8) {
            Text("60s")
                .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                .foregroundColor(.secondary.opacity(0.75))

            Canvas { context, size in
                guard samples.count >= 2 else { return }
                let low = max(0.0, minVal * 0.85)
                let high = max(low + 2.0, maxVal * 1.1)
                let span = high - low

                var linePath = Path()
                var areaPath = Path()

                for (idx, val) in samples.enumerated() {
                    let x = CGFloat(idx) / CGFloat(samples.count - 1) * size.width
                    let normY = CGFloat((val - low) / span)
                    let y = size.height - max(2.0, min(size.height - 2.0, normY * (size.height - 4.0) + 2.0))
                    let pt = CGPoint(x: x, y: y)
                    if idx == 0 {
                        linePath.move(to: pt)
                        areaPath.move(to: CGPoint(x: x, y: size.height))
                        areaPath.addLine(to: pt)
                    } else {
                        linePath.addLine(to: pt)
                        areaPath.addLine(to: pt)
                    }
                }
                areaPath.addLine(to: CGPoint(x: size.width, y: size.height))
                areaPath.closeSubpath()

                context.fill(
                    areaPath,
                    with: .linearGradient(
                        Gradient(colors: [accentColor.opacity(0.28), accentColor.opacity(0.02)]),
                        startPoint: CGPoint(x: 0, y: 0),
                        endPoint: CGPoint(x: 0, y: size.height)
                    )
                )
                context.stroke(
                    linePath,
                    with: .color(accentColor.opacity(0.85)),
                    style: StrokeStyle(lineWidth: 1.4, lineCap: .round, lineJoin: .round)
                )
            }
            .frame(height: 18)

            Text(String(format: "均 %.1fW", avgVal))
                .font(.system(size: 9, weight: .medium, design: .rounded))
                .foregroundColor(.secondary)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04))
        .cornerRadius(7)
        .help(String(format: "最近 %d 次采样趋势\n当前: %.1fW · 均值: %.1fW · 峰值: %.1fW · 谷值: %.1fW", samples.count, latestVal, avgVal, maxVal, minVal))
    }
}
