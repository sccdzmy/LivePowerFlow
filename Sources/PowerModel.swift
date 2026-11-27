import Foundation
import Combine
import AppKit
import IOKit
import IOKit.ps
import CoreGraphics
import MachO

public struct SubsystemPower {
    public var displayWatts: Double = 0.0       // 屏幕物理总功耗 (来自 AppleARMBacklight 硬件寄存器)
    public var brightnessPercent: Int = 100     // 屏幕亮度百分比
    public var brightnessNits: Double = 168.0   // 硬件精确流明 (nits)
    public var displayMaxNits: Double = 525.0   // 面板标定最大 SDR 亮度 (lMaxProduct)
    public var brightnessMicroAmps: Int = 0     // LED 背光驱动微安电流 (BrightnessMicroAmps)

    public var socWatts: Double = 0.0           // SoC 芯片总功耗 (来自 Apple Silicon Energy Model)
    public var cpuWatts: Double = 0.0           // CPU 实际功耗 (直接读取)
    public var gpuWatts: Double = 0.0           // GPU 实际功耗 (直接读取)
    public var aneWatts: Double = 0.0           // 神经网络 ANE 功耗 (直接读取)
    public var cpuUsagePercent: Double = 0.0    // CPU 负载 (E/P 核驻留率)

    public var dramWatts: Double = 0.0          // 统一内存 DRAM 功耗 (来自 Apple DRAM Energy Model 直接读取)

    public var diskWatts: Double = 0.0          // NVMe 固态硬盘物理功耗 (来自内部 IOBlockStorageDriver 吞吐与活跃占空比)
    public var diskReadMBs: Double = 0.0        // 实时读取速度 (MB/s)
    public var diskWriteMBs: Double = 0.0       // 实时写入速度 (MB/s)

    public var usbOutWatts: Double = 0.0        // USB 接口外供 (来自 Type-C Port Controller PowerOutDetails 直接读取)
    public var usbOutVoltage: Double = 0.0      // USB-C 输出电压 (V)
    public var usbOutCurrent: Double = 0.0      // USB-C 输出电流 (A)
    public var attachedUsbPorts: Int = 0        // 外接受电设备数量
}

private typealias DisplayServicesGetBrightnessType = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32

// MARK: - 兜底用 macmon JSON 数据结构 (仅当原生 IOReport/SMC 不可用时启用)
private struct MacmonMetrics: Codable {
    let all_power: Double?
    let cpu_power: Double?
    let gpu_power: Double?
    let ane_power: Double?
    let ram_power: Double?
    let sys_power: Double?
    let cpu_usage_pct: Double?

    struct Temp: Codable {
        let cpu_temp_avg: Double?
        let gpu_temp_avg: Double?
    }
    let temp: Temp?
}

private struct BatteryTelemetrySnapshot {
    var externalConnected: Bool = false
    var batteryPercent: Int = 100
    var batteryHealthPercent: Int = 100
    var batteryIsCharging: Bool = false
    var batteryFullyCharged: Bool = false
    var notChargingReason: Int = 0
    var chargerCurrentmA: Int = 0
    var cycles: Int = 0
    var batteryTempC: Double = 0.0
    var voltageV: Double = 0.0
    var amperageA: Double = 0.0
    var positiveChargeWatts: Double = 0.0
    var dischargeWatts: Double = 0.0
    var rawDischargeSignedWatts: Double = 0.0
    var adapterRatingW: Double = 0.0
    var pmuAdapterInW: Double = 0.0
    var pmuSystemLoadW: Double = 0.0
    var pmuBatterySignedW: Double = 0.0
    var timeToFullMins: Int = -1
    var timeToEmptyMins: Int = -1
    var rawTimeRemaining: Int = 0
    var rawCurrentCapacityMAh: Double = 0.0
    var usbOutWatts: Double = 0.0
    var usbOutVoltage: Double = 0.0
    var usbOutCurrent: Double = 0.0
    var attachedUsbPorts: Int = 0
}

public class PowerModel: ObservableObject {
    @Published public var state: PowerSourceState = .battery
    @Published public var batteryPercent: Int = 100
    @Published public var batteryHealthPercent: Int = 100
    @Published public var isExternalConnected: Bool = false
    @Published public var isCharging: Bool = false

    // 核心物理功率 (全量由硬件 ADC / 电表通道直采，遵循物理能量守恒)
    @Published public var adapterWatts: Double = 0.0      // 充电器实际实时输入功率
    @Published public var adapterRatedWatts: Double = 0.0 // 充电器 PD 协商额定规格 (仅展示)
    @Published public var adapterVoltage: Double = 0.0    // SMC VD0R 实时直流输入电压 (V)
    @Published public var adapterCurrent: Double = 0.0    // SMC ID0R 实时直流输入电流 (A)
    @Published public var batteryWatts: Double = 0.0      // 充入为正，放电为负，旁路待机为 0
    @Published public var systemWatts: Double = 0.0       // 电脑自身整机硬件实时功耗

    // 硬件细分
    @Published public var subsystem = SubsystemPower()

    // 60 秒实时总功耗历史趋势 (内存环形队列，用于 Sparkline 展示)
    @Published public var powerHistory: [Double] = []

    // 硬件基础指标
    @Published public var temperature: Double = 0.0       // CPU 核心簇温度
    @Published public var gpuTemperature: Double = 0.0    // GPU 核心簇温度
    @Published public var cycleCount: Int = 0
    @Published public var voltage: Double = 0.0
    @Published public var amperage: Double = 0.0
    @Published public var timeRemainingMinutes: Int = 0
    @Published public var timeRemainingSystemMins: Int = 0

    // 专用后台串行队列与动态定时器
    private let telemetryQueue = DispatchQueue(label: "com.local.LivePowerFlow.telemetry", qos: .utility)
    private var pollTimer: DispatchSourceTimer?
    private var isPopoverVisible: Bool = false
    private var wakeObserver: NSObjectProtocol?

    // 原生直采引擎 (零外部 CLI 依赖)
    private var ioReportReader: NativeIOReportReader?
    private var smcReader: NativeSMCReader?

    // DisplayServices 兜底句柄
    private var displayServicesHandle: UnsafeMutableRawPointer?
    private var getBrightnessFunc: DisplayServicesGetBrightnessType?

    // macmon 兜底通道 (仅在原生引擎受限时自动激活)
    private var macmonProcess: Process?
    private var macmonPipe: Pipe?
    private var fallbackSocWatts: Double = 0.0
    private var fallbackCpuWatts: Double = 0.0
    private var fallbackGpuWatts: Double = 0.0
    private var fallbackAneWatts: Double = 0.0
    private var fallbackDramWatts: Double = 0.0
    private var fallbackSysWatts: Double = 0.0
    private var fallbackCpuUsage: Double = 0.0
    private var fallbackTemp: Double = 0.0
    private var fallbackGpuTemp: Double = 0.0
    private var hasFallbackMacmon: Bool = false

    // 缓存 IOReport 瞬时采样结果
    private var latestIOReport = IOReportSnapshot()
    private var hasIOReportSample: Bool = false

    // 内部 NVMe 固态硬盘硬件采样器 (使用单调纳秒计时)
    private var lastDiskReadBytes: Int64 = 0
    private var lastDiskWriteBytes: Int64 = 0
    private var lastDiskActiveNs: Int64 = 0
    private var lastDiskTimestampNs: UInt64 = 0
    private var cachedDiskReadMBs: Double = 0.0
    private var cachedDiskWriteMBs: Double = 0.0
    private var cachedDiskWatts: Double = 0.18

    // 状态防抖动与历史锚点
    private var lastExternalConnected: Bool = false
    private var consecutiveHybridTicks: Int = 0
    private var lastChargeWatts: Double = 0.0
    private var lastValidMachineWatts: Double = 0.0
    private var smoothedDischargeWatts: Double = 0.0
    private var localHistoryBuffer: [Double] = []

    public init() {
        if let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW) {
            displayServicesHandle = handle
            if let sym = dlsym(handle, "DisplayServicesGetBrightness") {
                getBrightnessFunc = unsafeBitCast(sym, to: DisplayServicesGetBrightnessType.self)
            }
        }

        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.handleSystemWake()
        }

        telemetryQueue.async { [weak self] in
            self?.setupAndStartTelemetry()
        }
    }

    deinit {
        if let observer = wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        pollTimer?.cancel()
        pollTimer = nil
        stopMacmonFallback()
        if let handle = displayServicesHandle {
            dlclose(handle)
        }
    }

    /// 弹窗打开时切回 1.0s 全量采样，关闭后自动降频至 2.5s 轻量采样以减少后台唤醒
    public func setPopoverVisible(_ visible: Bool) {
        telemetryQueue.async { [weak self] in
            guard let self = self, self.isPopoverVisible != visible else { return }
            self.isPopoverVisible = visible
            self.rescheduleTimer(interval: visible ? 1.0 : 2.5)
            if visible {
                self.ioReportReader?.resetBaseline()
                self.sampleAllTelemetryOnQueue(detailedSubsystems: true)
                self.telemetryQueue.asyncAfter(deadline: .now() + 0.20) { [weak self] in
                    self?.sampleAllTelemetryOnQueue(detailedSubsystems: true)
                }
            }
        }
    }

    private func handleSystemWake() {
        telemetryQueue.async { [weak self] in
            guard let self = self else { return }
            self.ioReportReader?.resetBaseline()
            self.lastDiskTimestampNs = 0
            self.lastDiskReadBytes = 0
            self.lastDiskWriteBytes = 0
            self.lastDiskActiveNs = 0
            self.telemetryQueue.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                guard let self = self else { return }
                self.sampleAllTelemetryOnQueue(detailedSubsystems: self.isPopoverVisible)
            }
        }
    }

    // MARK: - 初始化原生内核 & SMC 遥测管线
    private func setupAndStartTelemetry() {
        let ioReader = NativeIOReportReader()
        let smc = NativeSMCReader()
        self.ioReportReader = ioReader
        self.smcReader = smc

        if !ioReader.isAvailable || !smc.isAvailable {
            startMacmonFallback()
        }

        // 首帧立即采样，并于 250ms 后采集首个完整的 IOReport 能量差值窗口
        sampleAllTelemetryOnQueue(detailedSubsystems: true)
        telemetryQueue.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.sampleAllTelemetryOnQueue(detailedSubsystems: true)
        }

        rescheduleTimer(interval: isPopoverVisible ? 1.0 : 2.5)
    }

    private func rescheduleTimer(interval: Double) {
        pollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: telemetryQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self = self else { return }
            self.sampleAllTelemetryOnQueue(detailedSubsystems: self.isPopoverVisible)
        }
        timer.resume()
        self.pollTimer = timer
    }

    public func refresh() {
        telemetryQueue.async { [weak self] in
            guard let self = self else { return }
            self.sampleAllTelemetryOnQueue(detailedSubsystems: self.isPopoverVisible)
        }
    }

    // MARK: - 兜底 macmon 通道 (正常情况零开销不启动)
    private func startMacmonFallback() {
        guard macmonProcess == nil else { return }
        let candidates = ["/opt/homebrew/bin/macmon", "/usr/local/bin/macmon", "/usr/bin/macmon"]
        guard let bin = candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) else {
            return
        }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: bin)
        proc.arguments = ["pipe", "-i", "1000"]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        var lineBuffer = ""
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            lineBuffer += text
            while let newlineIndex = lineBuffer.firstIndex(of: "\n") {
                let line = String(lineBuffer[..<newlineIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
                lineBuffer.removeSubrange(...newlineIndex)
                guard line.contains("all_power"), let lineData = line.data(using: .utf8) else { continue }
                if let m = try? JSONDecoder().decode(MacmonMetrics.self, from: lineData) {
                    self?.telemetryQueue.async {
                        self?.updateFallbackMetrics(m)
                    }
                }
            }
        }

        proc.terminationHandler = { [weak self] _ in
            self?.telemetryQueue.asyncAfter(deadline: .now() + 3.0) {
                if self?.macmonProcess != nil {
                    self?.macmonProcess = nil
                    self?.startMacmonFallback()
                }
            }
        }

        do {
            try proc.run()
            self.macmonProcess = proc
            self.macmonPipe = pipe
        } catch {
            self.macmonProcess = nil
        }
    }

    private func stopMacmonFallback() {
        macmonPipe?.fileHandleForReading.readabilityHandler = nil
        macmonProcess?.terminate()
        macmonProcess = nil
        macmonPipe = nil
    }

    private func updateFallbackMetrics(_ m: MacmonMetrics) {
        hasFallbackMacmon = true
        if let all = m.all_power {
            fallbackSocWatts = all
            fallbackCpuWatts = m.cpu_power ?? 0.0
            fallbackGpuWatts = m.gpu_power ?? 0.0
            fallbackAneWatts = m.ane_power ?? 0.0
        }
        if let ram = m.ram_power { fallbackDramWatts = ram }
        if let sys = m.sys_power, sys > 0.1 { fallbackSysWatts = sys }
        if let pct = m.cpu_usage_pct { fallbackCpuUsage = pct * 100.0 }
        if let t = m.temp?.cpu_temp_avg, t > 0 { fallbackTemp = t }
        if let gt = m.temp?.gpu_temp_avg, gt > 0 { fallbackGpuTemp = gt }
    }

    // MARK: - 1. 内部 NVMe 固态硬盘硬件读取 (显式过滤 Internal 物理盘并结合吞吐+活跃占空比)
    private func updateDiskMetrics(pcieWatts: Double) {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iterator) == kIOReturnSuccess else {
            return
        }
        defer { IOObjectRelease(iterator) }

        var internalReadBytes: Int64 = 0
        var internalWriteBytes: Int64 = 0
        var internalActiveTimeNs: Int64 = 0
        var foundInternal = false

        var fallbackReadBytes: Int64 = 0
        var fallbackWriteBytes: Int64 = 0
        var fallbackActiveNs: Int64 = 0

        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }

            var props: Unmanaged<CFMutableDictionary>?
            guard IORegistryEntryCreateCFProperties(entry, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
                  let dict = props?.takeRetainedValue() as? [String: Any],
                  let stats = dict["Statistics"] as? [String: Any] else {
                continue
            }

            let rBytes = PowerFlowCalculator.signedInt64(from: stats["Bytes (Read)"]) ?? 0
            let wBytes = PowerFlowCalculator.signedInt64(from: stats["Bytes (Write)"]) ?? 0
            let rTimeNs = PowerFlowCalculator.signedInt64(from: stats["Total Time (Read)"]) ?? 0
            let wTimeNs = PowerFlowCalculator.signedInt64(from: stats["Total Time (Write)"]) ?? 0

            fallbackReadBytes += rBytes
            fallbackWriteBytes += wBytes
            fallbackActiveNs += rTimeNs + wTimeNs

            var parent: io_registry_entry_t = 0
            if IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS, parent != 0 {
                defer { IOObjectRelease(parent) }
                if let proto = IORegistryEntryCreateCFProperty(parent, "Protocol Characteristics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any],
                   let location = proto["Physical Interconnect Location"] as? String,
                   location == "Internal" {
                    foundInternal = true
                    internalReadBytes += rBytes
                    internalWriteBytes += wBytes
                    internalActiveTimeNs += rTimeNs + wTimeNs
                }
            }
        }

        let totalR = foundInternal ? internalReadBytes : fallbackReadBytes
        let totalW = foundInternal ? internalWriteBytes : fallbackWriteBytes
        let totalActNs = foundInternal ? internalActiveTimeNs : fallbackActiveNs
        let nowNs = DispatchTime.now().uptimeNanoseconds

        if lastDiskTimestampNs > 0 && nowNs > lastDiskTimestampNs {
            let dtSec = max(0.05, Double(nowNs - lastDiskTimestampNs) / 1_000_000_000.0)
            let dR = max(0, totalR - lastDiskReadBytes)
            let dW = max(0, totalW - lastDiskWriteBytes)
            let dActNs = max(0, totalActNs - lastDiskActiveNs)

            cachedDiskReadMBs = Double(dR) / (dtSec * 1024.0 * 1024.0)
            cachedDiskWriteMBs = Double(dW) / (dtSec * 1024.0 * 1024.0)

            let activeDuty = min(1.0, Double(dActNs) / (dtSec * 1_000_000_000.0))
            let throughputW = (cachedDiskReadMBs + cachedDiskWriteMBs) * 0.012
            let ioActivityW = activeDuty * 0.85
            cachedDiskWatts = 0.18 + min(2.8, max(throughputW, ioActivityW) + min(1.2, pcieWatts * 0.5))
        }

        lastDiskReadBytes = totalR
        lastDiskWriteBytes = totalW
        lastDiskActiveNs = totalActNs
        lastDiskTimestampNs = nowNs
    }

    // MARK: - 2. AppleARMBacklight 显示器背光硬件直采 (含微安电流 / 标定最大亮度 / 息屏清零)
    private func readHardwareDisplayMetrics() -> (nits: Double, maxNits: Double, ratio: Double, microAmps: Int, isActive: Bool) {
        if CGDisplayIsAsleep(CGMainDisplayID()) != 0 {
            return (0.0, 525.0, 0.0, 0, false)
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleARMBacklight"))
        if service != 0 {
            defer { IOObjectRelease(service) }
            var props: Unmanaged<CFMutableDictionary>?
            if IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
               let dict = props?.takeRetainedValue() as? [String: Any],
               let params = dict["IODisplayParameters"] as? [String: Any] {

                let br = (params["brightness"] as? [String: Any])?["value"] as? Int ?? 0
                let brMax = max(1, (params["brightness"] as? [String: Any])?["max"] as? Int ?? 65536)
                let mNits = (params["BrightnessMilliNits"] as? [String: Any])?["value"] as? Int ?? 0
                let uAmps = (params["BrightnessMicroAmps"] as? [String: Any])?["value"] as? Int ?? 0

                var calibratedMaxNits = 525.0
                if let cal = dict["backlight-calibration-parameters"] as? [String: Any],
                   let lMaxProd = cal["lMaxProduct"] as? Int, lMaxProd > 6553600 {
                    let parsed = Double(lMaxProd) / 65536.0
                    if parsed >= 250.0 && parsed <= 2000.0 {
                        calibratedMaxNits = parsed
                    }
                }

                if br <= 0 || uAmps <= 0 {
                    return (0.0, calibratedMaxNits, 0.0, 0, false)
                }

                let ratio = max(0.0, min(1.0, Double(br) / Double(brMax)))
                let nits = max(0.0, Double(mNits) / 1000.0)
                return (nits: nits, maxNits: calibratedMaxNits, ratio: ratio, microAmps: uAmps, isActive: true)
            }
        }

        var b: Float = 0.5
        if let getBrightness = getBrightnessFunc {
            _ = getBrightness(CGMainDisplayID(), &b)
        }
        let ratio = max(0.0, min(1.0, Double(b)))
        return (nits: ratio * 500.0, maxNits: 500.0, ratio: ratio, microAmps: 0, isActive: ratio > 0.005)
    }

    // MARK: - 3. 统一读取 IOPS + AppleSmartBattery + USB Port Controller
    private func readBatteryAndPortTelemetry() -> BatteryTelemetrySnapshot? {
        var snap = BatteryTelemetrySnapshot()

        var iopsCapacity = -1
        var iopsCurrentmA = 0
        if let psInfo = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let sources = IOPSCopyPowerSourcesList(psInfo)?.takeRetainedValue() as? [CFTypeRef] {
            for src in sources {
                if let desc = IOPSGetPowerSourceDescription(psInfo, src)?.takeUnretainedValue() as? [String: Any] {
                    if desc[kIOPSPowerSourceStateKey] as? String == kIOPSACPowerValue {
                        snap.externalConnected = true
                    }
                    if let chg = desc[kIOPSIsChargingKey] as? Bool, chg {
                        snap.batteryIsCharging = true
                    }
                    if let cap = desc[kIOPSCurrentCapacityKey] as? Int {
                        iopsCapacity = cap
                    }
                    if let cur = PowerFlowCalculator.signedInt64(from: desc["Current"]) {
                        iopsCurrentmA = Int(cur)
                    }
                    if let tFull = desc[kIOPSTimeToFullChargeKey] as? Int {
                        snap.timeToFullMins = tFull
                    }
                    if let tEmpty = desc[kIOPSTimeToEmptyKey] as? Int {
                        snap.timeToEmptyMins = tEmpty
                    }
                }
            }
        }

        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }

        var props: Unmanaged<CFMutableDictionary>?
        guard IORegistryEntryCreateCFProperties(service, &props, kCFAllocatorDefault, 0) == KERN_SUCCESS,
              let dict = props?.takeRetainedValue() as? [String: Any] else {
            return nil
        }

        snap.externalConnected = snap.externalConnected || (dict["ExternalConnected"] as? Bool ?? false)
        let rawCap = dict["CurrentCapacity"] as? Int ?? 100
        snap.batteryPercent = iopsCapacity >= 0 ? iopsCapacity : rawCap

        // 计算电池健康度 (AppleRawMaxCapacity / DesignCapacity)
        let designCap = dict["DesignCapacity"] as? Double ?? 0.0
        let rawMaxCap = dict["AppleRawMaxCapacity"] as? Double ?? (dict["NominalChargeCapacity"] as? Double ?? 0.0)
        if designCap > 100.0 && rawMaxCap > 100.0 {
            snap.batteryHealthPercent = min(100, max(1, Int(((rawMaxCap / designCap) * 100.0).rounded())))
        }

        snap.cycles = dict["CycleCount"] as? Int ?? 0
        snap.batteryTempC = (dict["Temperature"] as? Double ?? 0.0) / 100.0
        snap.rawTimeRemaining = dict["TimeRemaining"] as? Int ?? 0
        snap.rawCurrentCapacityMAh = dict["AppleRawCurrentCapacity"] as? Double ?? (Double(snap.batteryPercent) * 55.0)

        let vRaw = dict["Voltage"] as? Double ?? 0.0
        snap.voltageV = vRaw / 1000.0

        snap.batteryIsCharging = snap.batteryIsCharging || (dict["IsCharging"] as? Bool ?? false)
        snap.batteryFullyCharged = dict["FullyCharged"] as? Bool ?? false
        if let chargerData = dict["ChargerData"] as? [String: Any] {
            snap.notChargingReason = chargerData["NotChargingReason"] as? Int ?? 0
            snap.chargerCurrentmA = Int(PowerFlowCalculator.signedInt64(from: chargerData["ChargingCurrent"]) ?? 0)
        }

        let ampInstant = PowerFlowCalculator.signedInt64(from: dict["InstantAmperage"]) ?? 0
        let ampAvg = PowerFlowCalculator.signedInt64(from: dict["Amperage"]) ?? 0
        let ampIops = Int64(iopsCurrentmA)

        let posAmps = max(0, max(ampInstant, max(ampAvg, ampIops)))
        snap.positiveChargeWatts = (Double(posAmps) / 1000.0) * snap.voltageV

        let activeAmp = ampInstant != 0 ? ampInstant : (ampAvg != 0 ? ampAvg : ampIops)
        snap.amperageA = Double(activeAmp) / 1000.0
        snap.rawDischargeSignedWatts = (Double(min(0, activeAmp)) / 1000.0) * snap.voltageV
        snap.dischargeWatts = abs(snap.rawDischargeSignedWatts)

        if let telemetry = dict["PowerTelemetryData"] as? [String: Any] {
            if let loadMw = PowerFlowCalculator.signedInt64(from: telemetry["SystemLoad"]), abs(loadMw) > 100 {
                snap.pmuSystemLoadW = Double(abs(loadMw)) / 1000.0
            }
            if let sysInMw = PowerFlowCalculator.signedInt64(from: telemetry["SystemPowerIn"]), sysInMw > 100 {
                snap.pmuAdapterInW = Double(sysInMw) / 1000.0
            } else if let vIn = PowerFlowCalculator.signedInt64(from: telemetry["SystemVoltageIn"]),
                      let cIn = PowerFlowCalculator.signedInt64(from: telemetry["SystemCurrentIn"]),
                      vIn > 1000, cIn > 50 {
                snap.pmuAdapterInW = (Double(vIn) * Double(cIn)) / 1_000_000.0
            }
            if let bPwrMw = PowerFlowCalculator.signedInt64(from: telemetry["BatteryPower"]), abs(bPwrMw) > 100 {
                snap.pmuBatterySignedW = Double(bPwrMw) / 1000.0
            }
        }

        if let adapter = dict["AdapterDetails"] as? [String: Any], let w = adapter["Watts"] as? Double {
            snap.adapterRatingW = w
        }

        let usb = readUsbPowerOutMetrics(batteryDict: dict)
        snap.attachedUsbPorts = usb.count
        snap.usbOutWatts = usb.watts
        snap.usbOutVoltage = usb.voltageV
        snap.usbOutCurrent = usb.currentA

        return snap
    }

    // MARK: - USB-C 外部反向供电硬件真实遥测
    private func readUsbPowerOutMetrics(batteryDict: [String: Any]) -> (count: Int, watts: Double, voltageV: Double, currentA: Double) {
        if let outDetails = batteryDict["PowerOutDetails"] as? [[String: Any]] {
            var hwCount = 0
            var hwWatts = 0.0
            var maxVolt = 0.0
            var sumCurrentA = 0.0

            for port in outDetails {
                let cur = Int(PowerFlowCalculator.signedInt64(from: port["Current"]) ?? 0)
                let wattsRaw = port["Watts"] as? Double ?? Double(PowerFlowCalculator.signedInt64(from: port["Watts"]) ?? 0)
                let filtRaw = port["FilteredPower"] as? Double ?? Double(PowerFlowCalculator.signedInt64(from: port["FilteredPower"]) ?? 0)
                let vRaw = port["AdapterVoltage"] as? Double ?? Double(PowerFlowCalculator.signedInt64(from: port["AdapterVoltage"]) ?? 5000)

                if cur > 50 || filtRaw > 150.0 || wattsRaw > 150.0 {
                    hwCount += 1
                    let effectiveMw: Double
                    if filtRaw > 100.0 {
                        effectiveMw = filtRaw
                    } else if wattsRaw > 100.0 {
                        effectiveMw = wattsRaw
                    } else {
                        effectiveMw = (vRaw * Double(cur)) / 1000.0
                    }
                    hwWatts += effectiveMw / 1000.0
                    maxVolt = max(maxVolt, vRaw / 1000.0)
                    sumCurrentA += Double(max(0, cur)) / 1000.0
                }
            }
            return (hwCount, hwWatts, maxVolt, sumCurrentA)
        }

        let fallback = scanConnectedExternalUSBDevices()
        return (fallback.count, fallback.watts, fallback.watts > 0 ? 5.0 : 0.0, fallback.watts / 5.0)
    }

    private func scanConnectedExternalUSBDevices() -> (count: Int, watts: Double) {
        var count = 0
        var totalWatts = 0.0

        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOUSBHostDevice"), &iterator) == kIOReturnSuccess else {
            return (0, 0.0)
        }
        defer { IOObjectRelease(iterator) }

        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }

            var isBuiltIn = false
            if let prop = IORegistryEntryCreateCFProperty(entry, "built-in" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() {
                if let b = prop as? Bool {
                    isBuiltIn = b
                } else if let num = prop as? NSNumber {
                    isBuiltIn = num.boolValue
                }
            }

            if !isBuiltIn {
                var busPowerMA = 0
                if let sinkProp = IORegistryEntryCreateCFProperty(entry, "UsbPowerSinkAllocation" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
                   sinkProp.intValue > 0 {
                    busPowerMA = sinkProp.intValue
                } else if let pwrProp = IORegistryEntryCreateCFProperty(entry, "bMaxPower" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber,
                          pwrProp.intValue > 0 {
                    busPowerMA = min(1500, pwrProp.intValue * 2)
                }
                if busPowerMA >= 100 {
                    count += 1
                    totalWatts += (Double(busPowerMA) / 1000.0) * 5.0
                }
            }
        }
        return (count, totalWatts)
    }

    // MARK: - 4. 核心采集与能量守恒解算 (全后台串行执行，支持可见性降频)
    private func sampleAllTelemetryOnQueue(detailedSubsystems: Bool) {
        if detailedSubsystems, let ioSnap = ioReportReader?.sample() {
            latestIOReport = ioSnap
            hasIOReportSample = true
        }

        let smcSnap = smcReader?.sample()
        guard let bat = readBatteryAndPortTelemetry() else { return }

        let subBreakdown: SubsystemPower?
        if detailedSubsystems {
            let pcieW = hasIOReportSample ? latestIOReport.pcieWatts : 0.0
            updateDiskMetrics(pcieWatts: pcieW)
            subBreakdown = buildSubsystemPower(battery: bat)
        } else {
            subBreakdown = nil
        }

        let smcSystemW = smcSnap?.systemTotalWatts ?? (hasFallbackMacmon && fallbackSysWatts > 0.1 ? fallbackSysWatts : nil)
        let smcAdapterW = smcSnap?.adapterDcInWatts
        let adpV = smcSnap?.adapterVoltageV ?? 0.0
        let adpA = smcSnap?.adapterCurrentA ?? 0.0
        let dieTempC = smcSnap?.cpuTempAvg ?? (hasFallbackMacmon && fallbackTemp > 0 ? fallbackTemp : bat.batteryTempC)
        let gpuTempC = smcSnap?.gpuTempAvg ?? (hasFallbackMacmon && fallbackGpuTemp > 0 ? fallbackGpuTemp : 0.0)

        if bat.externalConnected != lastExternalConnected {
            lastExternalConnected = bat.externalConnected
            consecutiveHybridTicks = 0
        }

        let flow = PowerFlowCalculator.resolve(
            PowerFlowInput(
                externalConnected: bat.externalConnected,
                batteryIsCharging: bat.batteryIsCharging,
                batteryFullyCharged: bat.batteryFullyCharged,
                notChargingReason: bat.notChargingReason,
                chargerCurrentmA: bat.chargerCurrentmA,
                voltageV: bat.voltageV,
                positiveChargeWatts: bat.positiveChargeWatts,
                dischargeWatts: bat.dischargeWatts,
                rawDischargeSignedWatts: bat.rawDischargeSignedWatts,
                adapterRatingW: bat.adapterRatingW,
                pmuAdapterInW: bat.pmuAdapterInW,
                pmuSystemLoadW: bat.pmuSystemLoadW,
                pmuBatterySignedW: bat.pmuBatterySignedW,
                smcSystemW: smcSystemW,
                smcAdapterW: smcAdapterW,
                usbOutW: bat.usbOutWatts,
                previousConsecutiveHybridTicks: consecutiveHybridTicks,
                previousLastChargeWatts: lastChargeWatts,
                previousLastValidMachineWatts: lastValidMachineWatts
            )
        )

        consecutiveHybridTicks = flow.consecutiveHybridTicks
        lastChargeWatts = flow.lastChargeWatts
        lastValidMachineWatts = flow.lastValidMachineWatts

        // 更新 60 点环形历史缓冲区 (记录整机实时总输入/输出功率)
        let trendSampleW = bat.externalConnected ? flow.adapterWatts : abs(flow.batteryWatts)
        if trendSampleW > 0.05 {
            localHistoryBuffer.append(trendSampleW)
            if localHistoryBuffer.count > 60 {
                localHistoryBuffer.removeFirst(localHistoryBuffer.count - 60)
            }
        }
        let historyCopy = localHistoryBuffer

        // 预估充满 / 实时动态续航时间
        let calculatedTimeMins: Int
        let systemReportedMins: Int
        if flow.state == .charging {
            let chg = (bat.timeToFullMins > 0 && bat.timeToFullMins < 1440) ? bat.timeToFullMins : ((bat.rawTimeRemaining > 0 && bat.rawTimeRemaining < 1440) ? bat.rawTimeRemaining : 0)
            calculatedTimeMins = chg
            systemReportedMins = chg
            smoothedDischargeWatts = 0.0
        } else if flow.state == .battery {
            systemReportedMins = (bat.timeToEmptyMins > 0 && bat.timeToEmptyMins < 1440) ? bat.timeToEmptyMins : ((bat.rawTimeRemaining > 0 && bat.rawTimeRemaining < 1440) ? bat.rawTimeRemaining : 0)
            let outW = abs(flow.batteryWatts)
            smoothedDischargeWatts = smoothedDischargeWatts < 0.5 ? outW : (smoothedDischargeWatts * 0.70 + outW * 0.30)
            let remainingWh = (bat.rawCurrentCapacityMAh * bat.voltageV) / 1000.0
            let physHours = remainingWh / max(1.0, smoothedDischargeWatts)
            calculatedTimeMins = Int(min(1440, max(1, physHours * 60.0)))
        } else {
            calculatedTimeMins = 0
            systemReportedMins = 0
            smoothedDischargeWatts = 0.0
        }

        DispatchQueue.main.async {
            if self.state != flow.state { self.state = flow.state }
            if self.batteryPercent != bat.batteryPercent { self.batteryPercent = bat.batteryPercent }
            if self.batteryHealthPercent != bat.batteryHealthPercent { self.batteryHealthPercent = bat.batteryHealthPercent }
            if self.isExternalConnected != bat.externalConnected { self.isExternalConnected = bat.externalConnected }
            let charging = (flow.state == .charging)
            if self.isCharging != charging { self.isCharging = charging }

            if abs(self.adapterWatts - flow.adapterWatts) > 0.05 { self.adapterWatts = flow.adapterWatts }
            if abs(self.adapterRatedWatts - bat.adapterRatingW) > 0.5 { self.adapterRatedWatts = bat.adapterRatingW }
            if abs(self.adapterVoltage - adpV) > 0.05 { self.adapterVoltage = adpV }
            if abs(self.adapterCurrent - adpA) > 0.02 { self.adapterCurrent = adpA }
            if abs(self.batteryWatts - flow.batteryWatts) > 0.05 { self.batteryWatts = flow.batteryWatts }
            if abs(self.systemWatts - flow.systemWatts) > 0.05 { self.systemWatts = flow.systemWatts }

            if let sub = subBreakdown {
                self.subsystem = sub
            }
            if self.isPopoverVisible || self.powerHistory.isEmpty {
                self.powerHistory = historyCopy
            }
            if abs(self.temperature - dieTempC) > 0.2 { self.temperature = dieTempC }
            if abs(self.gpuTemperature - gpuTempC) > 0.2 { self.gpuTemperature = gpuTempC }
            if self.cycleCount != bat.cycles { self.cycleCount = bat.cycles }
            if abs(self.voltage - bat.voltageV) > 0.02 { self.voltage = bat.voltageV }
            if abs(self.amperage - bat.amperageA) > 0.02 { self.amperage = bat.amperageA }
            if self.timeRemainingMinutes != calculatedTimeMins { self.timeRemainingMinutes = calculatedTimeMins }
            if self.timeRemainingSystemMins != systemReportedMins { self.timeRemainingSystemMins = systemReportedMins }
        }
    }

    private func buildSubsystemPower(battery: BatteryTelemetrySnapshot) -> SubsystemPower {
        var sub = SubsystemPower()

        let hwDisplay = readHardwareDisplayMetrics()
        sub.brightnessPercent = Int((hwDisplay.ratio * 100.0).rounded())
        sub.brightnessNits = hwDisplay.nits
        sub.displayMaxNits = hwDisplay.maxNits
        sub.brightnessMicroAmps = hwDisplay.microAmps
        if hwDisplay.isActive {
            let nitsRatio = min(1.0, max(0.0, hwDisplay.nits / max(100.0, hwDisplay.maxNits)))
            let backlightW = 3.20 * pow(nitsRatio, 1.30)
            sub.displayWatts = 0.45 + backlightW
        } else {
            sub.displayWatts = 0.0
        }

        if hasIOReportSample {
            sub.cpuWatts = latestIOReport.cpuWatts
            sub.gpuWatts = latestIOReport.gpuWatts
            sub.aneWatts = latestIOReport.aneWatts
            sub.socWatts = sub.cpuWatts + sub.gpuWatts + sub.aneWatts
            sub.cpuUsagePercent = latestIOReport.cpuUsagePercent
            sub.dramWatts = latestIOReport.dramWatts
        } else if hasFallbackMacmon {
            sub.cpuWatts = fallbackCpuWatts
            sub.gpuWatts = fallbackGpuWatts
            sub.aneWatts = fallbackAneWatts
            sub.socWatts = fallbackSocWatts > 0.01 ? fallbackSocWatts : (fallbackCpuWatts + fallbackGpuWatts + fallbackAneWatts)
            sub.cpuUsagePercent = fallbackCpuUsage
            sub.dramWatts = fallbackDramWatts
        }

        sub.diskWatts = cachedDiskWatts
        sub.diskReadMBs = cachedDiskReadMBs
        sub.diskWriteMBs = cachedDiskWriteMBs

        sub.attachedUsbPorts = battery.attachedUsbPorts
        sub.usbOutWatts = battery.usbOutWatts
        sub.usbOutVoltage = battery.usbOutVoltage
        sub.usbOutCurrent = battery.usbOutCurrent

        return sub
    }
}
