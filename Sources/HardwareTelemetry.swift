import Foundation
import IOKit

// MARK: - Apple Silicon 原生 IOReport 内核遥测引擎 (零外部依赖，直接读取 Energy Model 与 CPU Stats)

public struct IOReportSnapshot {
    public var cpuWatts: Double = 0.0
    public var gpuWatts: Double = 0.0
    public var aneWatts: Double = 0.0
    public var dramWatts: Double = 0.0
    public var dispEngineWatts: Double = 0.0
    public var pcieWatts: Double = 0.0
    public var cpuUsagePercent: Double = 0.0
}

public final class NativeIOReportReader {
    private typealias CopyChannelsInGroupFn = @convention(c) (CFString?, CFString?, UInt64, UInt64, UInt64) -> Unmanaged<CFDictionary>?
    private typealias MergeChannelsFn = @convention(c) (CFMutableDictionary, CFDictionary, CFTypeRef?) -> Void
    private typealias CreateSubscriptionFn = @convention(c) (UnsafeMutableRawPointer?, CFMutableDictionary, UnsafeMutablePointer<Unmanaged<CFMutableDictionary>?>, UInt64, CFTypeRef?) -> UnsafeMutableRawPointer?
    private typealias CreateSamplesFn = @convention(c) (UnsafeMutableRawPointer, CFMutableDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias CreateSamplesDeltaFn = @convention(c) (CFDictionary, CFDictionary, CFTypeRef?) -> Unmanaged<CFDictionary>?
    private typealias IterateSamplesFn = @convention(c) (CFDictionary, @convention(block) (CFDictionary) -> Int32) -> Void
    private typealias GetStringFn = @convention(c) (CFDictionary) -> Unmanaged<CFString>?
    private typealias SimpleGetIntValFn = @convention(c) (CFDictionary, Int32) -> Int64
    private typealias StateGetCountFn = @convention(c) (CFDictionary) -> Int32
    private typealias StateGetNameForIndexFn = @convention(c) (CFDictionary, Int32) -> Unmanaged<CFString>?
    private typealias StateGetResidencyFn = @convention(c) (CFDictionary, Int32) -> Int64

    private var libHandle: UnsafeMutableRawPointer?
    private var createSamples: CreateSamplesFn?
    private var createSamplesDelta: CreateSamplesDeltaFn?
    private var iterateSamples: IterateSamplesFn?
    private var getGroup: GetStringFn?
    private var getChannelName: GetStringFn?
    private var getUnitLabel: GetStringFn?
    private var simpleGetIntVal: SimpleGetIntValFn?
    private var stateGetCount: StateGetCountFn?
    private var stateGetName: StateGetNameForIndexFn?
    private var stateGetResidency: StateGetResidencyFn?

    private var subscriptionRef: AnyObject?
    private var subscribedChannels: CFMutableDictionary?
    private var prevSample: CFDictionary?
    private var prevTimestampNs: UInt64 = 0

    public var isAvailable: Bool { subscriptionRef != nil }

    public init() {
        guard let handle = dlopen("/usr/lib/libIOReport.dylib", RTLD_NOW) else { return }
        self.libHandle = handle

        guard let copyChSym = dlsym(handle, "IOReportCopyChannelsInGroup"),
              let mergeSym = dlsym(handle, "IOReportMergeChannels"),
              let createSubSym = dlsym(handle, "IOReportCreateSubscription"),
              let createSampSym = dlsym(handle, "IOReportCreateSamples"),
              let createDeltaSym = dlsym(handle, "IOReportCreateSamplesDelta"),
              let iterSym = dlsym(handle, "IOReportIterate"),
              let getGrpSym = dlsym(handle, "IOReportChannelGetGroup"),
              let getNmSym = dlsym(handle, "IOReportChannelGetChannelName"),
              let getUnitSym = dlsym(handle, "IOReportChannelGetUnitLabel"),
              let getIntSym = dlsym(handle, "IOReportSimpleGetIntegerValue"),
              let stCntSym = dlsym(handle, "IOReportStateGetCount"),
              let stNmSym = dlsym(handle, "IOReportStateGetNameForIndex"),
              let stResSym = dlsym(handle, "IOReportStateGetResidency") else {
            return
        }

        let copyChannelsInGroup = unsafeBitCast(copyChSym, to: CopyChannelsInGroupFn.self)
        let mergeChannels = unsafeBitCast(mergeSym, to: MergeChannelsFn.self)
        let createSubscription = unsafeBitCast(createSubSym, to: CreateSubscriptionFn.self)

        self.createSamples = unsafeBitCast(createSampSym, to: CreateSamplesFn.self)
        self.createSamplesDelta = unsafeBitCast(createDeltaSym, to: CreateSamplesDeltaFn.self)
        self.iterateSamples = unsafeBitCast(iterSym, to: IterateSamplesFn.self)
        self.getGroup = unsafeBitCast(getGrpSym, to: GetStringFn.self)
        self.getChannelName = unsafeBitCast(getNmSym, to: GetStringFn.self)
        self.getUnitLabel = unsafeBitCast(getUnitSym, to: GetStringFn.self)
        self.simpleGetIntVal = unsafeBitCast(getIntSym, to: SimpleGetIntValFn.self)
        self.stateGetCount = unsafeBitCast(stCntSym, to: StateGetCountFn.self)
        self.stateGetName = unsafeBitCast(stNmSym, to: StateGetNameForIndexFn.self)
        self.stateGetResidency = unsafeBitCast(stResSym, to: StateGetResidencyFn.self)

        guard let energyCh = copyChannelsInGroup("Energy Model" as CFString, nil, 0, 0, 0)?.takeRetainedValue(),
              let subDict = CFDictionaryCreateMutableCopy(kCFAllocatorDefault, 0, energyCh) else {
            return
        }

        if let cpuStats = copyChannelsInGroup("CPU Stats" as CFString, "CPU Core Performance States" as CFString, 0, 0, 0)?.takeRetainedValue() {
            mergeChannels(subDict, cpuStats, nil)
        }

        var subedOut: Unmanaged<CFMutableDictionary>?
        guard let sub = createSubscription(nil, subDict, &subedOut, 0, nil),
              let subed = subedOut?.takeRetainedValue() else {
            return
        }

        self.subscriptionRef = Unmanaged<AnyObject>.fromOpaque(sub).takeRetainedValue()
        self.subscribedChannels = subed
        self.prevSample = createSamples?(sub, subed, nil)?.takeRetainedValue()
        self.prevTimestampNs = DispatchTime.now().uptimeNanoseconds
    }

    deinit {
        subscriptionRef = nil
        subscribedChannels = nil
        prevSample = nil
        if let handle = libHandle {
            dlclose(handle)
        }
    }

    /// 系统唤醒或采样中断后重置能量差分基线，避免跨休眠首帧出现功耗尖峰
    public func resetBaseline() {
        guard let subObj = subscriptionRef,
              let subed = subscribedChannels,
              let createSamples = createSamples else {
            prevSample = nil
            prevTimestampNs = 0
            return
        }
        let subPtr = Unmanaged.passUnretained(subObj).toOpaque()
        self.prevSample = createSamples(subPtr, subed, nil)?.takeRetainedValue()
        self.prevTimestampNs = DispatchTime.now().uptimeNanoseconds
    }

    /// 采集上一采样周期至今的能量增量并换算为实时平均功率 (W)
    public func sample() -> IOReportSnapshot? {
        guard let subObj = subscriptionRef,
              let subed = subscribedChannels,
              let createSamples = createSamples,
              let createSamplesDelta = createSamplesDelta,
              let iterateSamples = iterateSamples,
              let getGroup = getGroup,
              let getChannelName = getChannelName,
              let getUnitLabel = getUnitLabel,
              let simpleGetIntVal = simpleGetIntVal,
              let stateGetCount = stateGetCount,
              let stateGetName = stateGetName,
              let stateGetResidency = stateGetResidency else {
            return nil
        }

        let sub = Unmanaged.passUnretained(subObj).toOpaque()
        guard let curSample = createSamples(sub, subed, nil)?.takeRetainedValue() else { return nil }
        let curNs = DispatchTime.now().uptimeNanoseconds

        defer {
            self.prevSample = curSample
            self.prevTimestampNs = curNs
        }

        guard let prev = prevSample, curNs > prevTimestampNs else { return nil }
        let dtSec = Double(curNs - prevTimestampNs) / 1_000_000_000.0
        guard dtSec >= 0.05 else { return nil }

        guard let delta = createSamplesDelta(prev, curSample, nil)?.takeRetainedValue() else { return nil }

        var snap = IOReportSnapshot()
        var cpuEnergyFromTotal: Double?
        var ecpuSum = 0.0
        var pcpuSum = 0.0
        var gpuNanoW: Double?
        var gpuMilliW: Double?

        var totalBusyResidency = 0.0
        var totalCoreResidency = 0.0

        iterateSamples(delta) { chSample in
            let group = getGroup(chSample)?.takeUnretainedValue() as String? ?? ""
            let name = getChannelName(chSample)?.takeUnretainedValue() as String? ?? ""
            let unit = getUnitLabel(chSample)?.takeUnretainedValue() as String? ?? ""

            if group == "Energy Model" {
                let rawVal = simpleGetIntVal(chSample, 0)
                let watts: Double
                switch unit {
                case "mJ": watts = Double(rawVal) / (dtSec * 1_000.0)
                case "uJ": watts = Double(rawVal) / (dtSec * 1_000_000.0)
                case "nJ": watts = Double(rawVal) / (dtSec * 1_000_000_000.0)
                default: watts = 0.0
                }
                guard watts >= 0.0 else { return 0 }

                if name == "CPU Energy" {
                    cpuEnergyFromTotal = watts
                } else if name == "ECPU" {
                    ecpuSum = watts
                } else if name == "PCPU" {
                    pcpuSum = watts
                } else if name == "GPU Energy" {
                    gpuNanoW = (gpuNanoW ?? 0.0) + watts
                } else if name == "GPU" {
                    gpuMilliW = (gpuMilliW ?? 0.0) + watts
                } else if name == "ANE" || name.hasPrefix("ANE") && !name.contains("DTL") {
                    snap.aneWatts += watts
                } else if name == "DRAM" {
                    snap.dramWatts = watts
                } else if name == "DISP" {
                    snap.dispEngineWatts = watts
                } else if name.contains("PCIe") || name.hasPrefix("apciec") {
                    snap.pcieWatts += watts
                }
            } else if group == "CPU Stats" {
                let count = stateGetCount(chSample)
                var busy: Int64 = 0
                var idle: Int64 = 0
                for idx in 0..<count {
                    let st = stateGetName(chSample, idx)?.takeUnretainedValue() as String? ?? ""
                    let res = max(0, stateGetResidency(chSample, idx))
                    if st == "IDLE" || st == "OFF" || st == "DOWN" {
                        idle += res
                    } else {
                        busy += res
                    }
                }
                let tot = Double(busy + idle)
                if tot > 0 && (name.hasPrefix("ECPU") || name.hasPrefix("PCPU")) {
                    totalBusyResidency += Double(busy)
                    totalCoreResidency += tot
                }
            }
            return 0
        }

        snap.cpuWatts = cpuEnergyFromTotal ?? (ecpuSum + pcpuSum)
        snap.gpuWatts = gpuNanoW ?? gpuMilliW ?? 0.0
        if totalCoreResidency > 0 {
            snap.cpuUsagePercent = min(100.0, max(0.0, (totalBusyResidency / totalCoreResidency) * 100.0))
        }

        return snap
    }
}

// MARK: - AppleSMC 硬件系统管理控制器原生读取器 (1Hz 精准直采 PSTR / PDTR / 芯片温度)

public struct SMCSnapshot {
    public var systemTotalWatts: Double?   // PSTR: 整机系统功耗 (与 macmon sys_power 1:1)
    public var adapterDcInWatts: Double?   // PDTR / VD0R*ID0R: 适配器 DC-In 实时输入功耗
    public var adapterVoltageV: Double?    // VD0R: 适配器实时直流输入电压 (V)
    public var adapterCurrentA: Double?    // ID0R: 适配器实时直流输入电流 (A)
    public var batteryRailWatts: Double?   // PBAT: SMC 电池供电功耗 (若传感器可用)
    public var cpuTempAvg: Double?         // Tp* CPU 核心簇平均温度
    public var gpuTempAvg: Double?         // Tg* GPU 核心簇平均温度
}

public final class NativeSMCReader {
    private struct SMCKeyData {
        struct Vers {
            var major: CUnsignedChar = 0
            var minor: CUnsignedChar = 0
            var build: CUnsignedChar = 0
            var reserved: CUnsignedChar = 0
            var release: CUnsignedShort = 0
        }
        struct PLimitData {
            var version: UInt16 = 0
            var length: UInt16 = 0
            var cpuPLimit: UInt32 = 0
            var gpuPLimit: UInt32 = 0
            var memPLimit: UInt32 = 0
        }
        struct KeyInfo {
            var dataSize: UInt32 = 0
            var dataType: UInt32 = 0
            var dataAttributes: UInt8 = 0
        }

        var key: UInt32 = 0
        var vers = Vers()
        var pLimitData = PLimitData()
        var keyInfo = KeyInfo()
        var padding: UInt16 = 0
        var result: UInt8 = 0
        var status: UInt8 = 0
        var data8: UInt8 = 0
        var data32: UInt32 = 0
        var bytes: (
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
            UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8
        ) = (0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0)
    }

    private var conn: io_connect_t = 0
    private var keyInfoCache: [String: (key: UInt32, size: UInt32, type: String)] = [:]
    private var unsupportedKeys: Set<String> = []
    private var cpuTempKeys: [String] = []
    private var gpuTempKeys: [String] = []

    public var isAvailable: Bool { conn != 0 }

    public init() {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { return }
        defer { IOObjectRelease(service) }

        var c: io_connect_t = 0
        guard IOServiceOpen(service, mach_task_self_, 0, &c) == KERN_SUCCESS else { return }
        self.conn = c

        discoverTemperatureKeys()
    }

    deinit {
        if conn != 0 {
            IOServiceClose(conn)
        }
    }

    private func fourCC(_ s: String) -> UInt32 {
        var res: UInt32 = 0
        for b in s.utf8 { res = (res << 8) | UInt32(b) }
        return res
    }

    private func fromFourCC(_ v: UInt32) -> String {
        let bytes = [
            UInt8((v >> 24) & 0xff),
            UInt8((v >> 16) & 0xff),
            UInt8((v >> 8) & 0xff),
            UInt8(v & 0xff)
        ]
        return String(bytes: bytes, encoding: .ascii) ?? "????"
    }

    private func callSMC(_ input: inout SMCKeyData) -> SMCKeyData? {
        guard conn != 0 else { return nil }
        var output = SMCKeyData()
        let structSize = MemoryLayout<SMCKeyData>.stride
        var outSize = structSize
        let kr = IOConnectCallStructMethod(conn, 2, &input, structSize, &output, &outSize)
        return (kr == KERN_SUCCESS && output.result == 0) ? output : nil
    }

    private func discoverTemperatureKeys() {
        guard let totalVal = readRawKeyBytes("#KEY"), totalVal.bytes.count >= 4 else { return }
        let b = totalVal.bytes
        let totalCount = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        var foundCpu: [String] = []
        var foundGpu: [String] = []

        for idx in 0..<totalCount {
            var inp = SMCKeyData()
            inp.data8 = 8 // SMC_CMD_READ_INDEX
            inp.data32 = idx
            if let out = callSMC(&inp) {
                let name = fromFourCC(out.key)
                if name.hasPrefix("Tp") {
                    foundCpu.append(name)
                } else if name.hasPrefix("Tg") {
                    foundGpu.append(name)
                }
            }
        }
        self.cpuTempKeys = foundCpu
        self.gpuTempKeys = foundGpu
    }

    private func readRawKeyBytes(_ name: String) -> (type: String, bytes: [UInt8])? {
        guard !unsupportedKeys.contains(name), conn != 0 else { return nil }

        let meta: (key: UInt32, size: UInt32, type: String)
        if let cached = keyInfoCache[name] {
            meta = cached
        } else {
            var infoIn = SMCKeyData()
            let keyCode = fourCC(name)
            infoIn.key = keyCode
            infoIn.data8 = 9 // SMC_CMD_READ_KEYINFO
            guard let infoOut = callSMC(&infoIn), infoOut.keyInfo.dataSize > 0 else {
                unsupportedKeys.insert(name)
                return nil
            }
            let typeStr = fromFourCC(infoOut.keyInfo.dataType)
            meta = (keyCode, infoOut.keyInfo.dataSize, typeStr)
            keyInfoCache[name] = meta
        }

        var readIn = SMCKeyData()
        readIn.key = meta.key
        readIn.keyInfo.dataSize = meta.size
        readIn.data8 = 5 // SMC_CMD_READ_BYTES
        guard let readOut = callSMC(&readIn) else { return nil }

        var bytes: [UInt8] = []
        bytes.reserveCapacity(Int(meta.size))
        withUnsafeBytes(of: readOut.bytes) { raw in
            for i in 0..<min(Int(meta.size), 32) {
                bytes.append(raw[i])
            }
        }
        return (meta.type, bytes)
    }

    private func readFloatValue(_ name: String) -> Double? {
        guard let (dt, b) = readRawKeyBytes(name) else { return nil }
        if dt == "flt " && b.count == 4 {
            let bits = UInt32(b[0]) | (UInt32(b[1]) << 8) | (UInt32(b[2]) << 16) | (UInt32(b[3]) << 24)
            let val = Double(Float(bitPattern: bits))
            return val.isFinite ? val : nil
        } else if dt == "sp78" && b.count == 2 {
            let raw = Int16(bitPattern: (UInt16(b[0]) << 8) | UInt16(b[1]))
            return Double(raw) / 256.0
        } else if dt == "ioft" && b.count == 8 {
            var u: UInt64 = 0
            for i in 0..<8 { u |= UInt64(b[i]) << (i * 8) }
            return Double(u) / 65536.0
        }
        return nil
    }

    public func sample() -> SMCSnapshot? {
        guard conn != 0 else { return nil }
        var snap = SMCSnapshot()

        if let pstr = readFloatValue("PSTR"), pstr >= 0.0 && pstr < 500.0 {
            snap.systemTotalWatts = pstr
        }

        if let vd = readFloatValue("VD0R"), let id = readFloatValue("ID0R"), vd > 1.0 && id >= 0.0 {
            snap.adapterVoltageV = vd
            snap.adapterCurrentA = id
        }

        if let pdtr = readFloatValue("PDTR"), pdtr >= 0.0 && pdtr < 500.0 {
            snap.adapterDcInWatts = pdtr
        } else if let vd = snap.adapterVoltageV, let id = snap.adapterCurrentA {
            snap.adapterDcInWatts = vd * id
        }

        if let pbat = readFloatValue("PBAT"), abs(pbat) < 500.0 {
            snap.batteryRailWatts = pbat
        }

        snap.cpuTempAvg = averageTemperature(for: cpuTempKeys)
        snap.gpuTempAvg = averageTemperature(for: gpuTempKeys)

        return snap
    }

    private func averageTemperature(for keys: [String]) -> Double? {
        guard !keys.isEmpty else { return nil }
        var sum = 0.0
        var count = 0
        for k in keys {
            if let t = readFloatValue(k), t > 10.0 && t < 125.0 {
                sum += t
                count += 1
            }
        }
        return count > 0 ? (sum / Double(count)) : nil
    }
}
