import Foundation

public enum PowerSourceState: String {
    case battery = "电池供电"
    case charging = "正在充电"
    case bypass = "电源直供"
    case hybrid = "混合辅助供电" // 负荷超过充电器，电池协助供电
}

public struct PowerFlowInput {
    public var externalConnected: Bool
    public var batteryIsCharging: Bool
    public var batteryFullyCharged: Bool
    public var notChargingReason: Int
    public var chargerCurrentmA: Int
    public var voltageV: Double
    public var positiveChargeWatts: Double
    public var dischargeWatts: Double
    public var rawDischargeSignedWatts: Double
    public var adapterRatingW: Double
    public var pmuAdapterInW: Double
    public var pmuSystemLoadW: Double
    public var pmuBatterySignedW: Double
    public var smcSystemW: Double?
    public var smcAdapterW: Double?
    public var usbOutW: Double
    public var previousConsecutiveHybridTicks: Int
    public var previousLastChargeWatts: Double
    public var previousLastValidMachineWatts: Double

    public init(
        externalConnected: Bool,
        batteryIsCharging: Bool,
        batteryFullyCharged: Bool,
        notChargingReason: Int,
        chargerCurrentmA: Int,
        voltageV: Double,
        positiveChargeWatts: Double,
        dischargeWatts: Double,
        rawDischargeSignedWatts: Double,
        adapterRatingW: Double,
        pmuAdapterInW: Double,
        pmuSystemLoadW: Double,
        pmuBatterySignedW: Double,
        smcSystemW: Double?,
        smcAdapterW: Double?,
        usbOutW: Double,
        previousConsecutiveHybridTicks: Int,
        previousLastChargeWatts: Double,
        previousLastValidMachineWatts: Double
    ) {
        self.externalConnected = externalConnected
        self.batteryIsCharging = batteryIsCharging
        self.batteryFullyCharged = batteryFullyCharged
        self.notChargingReason = notChargingReason
        self.chargerCurrentmA = chargerCurrentmA
        self.voltageV = voltageV
        self.positiveChargeWatts = positiveChargeWatts
        self.dischargeWatts = dischargeWatts
        self.rawDischargeSignedWatts = rawDischargeSignedWatts
        self.adapterRatingW = adapterRatingW
        self.pmuAdapterInW = pmuAdapterInW
        self.pmuSystemLoadW = pmuSystemLoadW
        self.pmuBatterySignedW = pmuBatterySignedW
        self.smcSystemW = smcSystemW
        self.smcAdapterW = smcAdapterW
        self.usbOutW = usbOutW
        self.previousConsecutiveHybridTicks = previousConsecutiveHybridTicks
        self.previousLastChargeWatts = previousLastChargeWatts
        self.previousLastValidMachineWatts = previousLastValidMachineWatts
    }
}

public struct PowerFlowOutput {
    public var state: PowerSourceState
    public var adapterWatts: Double
    public var batteryWatts: Double
    public var systemWatts: Double
    public var consecutiveHybridTicks: Int
    public var lastChargeWatts: Double
    public var lastValidMachineWatts: Double
}

/// 纯函数库：统一解析 IOKit 64 位有符号补码与三路能量守恒状态机
public enum PowerFlowCalculator {
    /// 修复 IOKit 负数以 UInt64 补码封装导致的 as? Double / Int64 溢出静默失败
    public static func signedInt64(from value: Any?) -> Int64? {
        if let num = value as? NSNumber {
            return Int64(bitPattern: num.uint64Value)
        }
        if let i = value as? Int64 { return i }
        if let u = value as? UInt64 { return Int64(bitPattern: u) }
        if let i = value as? Int { return Int64(i) }
        return nil
    }

    public static func resolve(_ input: PowerFlowInput) -> PowerFlowOutput {
        let usbOutW = max(0.0, input.usbOutW)

        if !input.externalConnected {
            // === 状态 1: 纯电池供电 ===
            let pmuDischargeW = input.pmuBatterySignedW < -0.3 ? abs(input.pmuBatterySignedW) : 0.0
            let totalOutW: Double
            if input.dischargeWatts > 0.3 {
                totalOutW = input.dischargeWatts
            } else if let sysW = input.smcSystemW, sysW > 0.3 {
                totalOutW = sysW
            } else if pmuDischargeW > 0.3 {
                totalOutW = pmuDischargeW
            } else {
                totalOutW = max(1.0, input.previousLastValidMachineWatts + usbOutW)
            }

            let laptopW = max(0.5, totalOutW - usbOutW)
            return PowerFlowOutput(
                state: .battery,
                adapterWatts: 0.0,
                batteryWatts: -totalOutW,
                systemWatts: laptopW,
                consecutiveHybridTicks: 0,
                lastChargeWatts: 0.0,
                lastValidMachineWatts: laptopW
            )
        }

        // === 插电状态 ===
        let chargerPositiveW = input.chargerCurrentmA > 100 ? (Double(input.chargerCurrentmA) / 1000.0) * input.voltageV : 0.0
        let hardwareChargeW = input.positiveChargeWatts > 0.3
            ? input.positiveChargeWatts
            : (input.pmuBatterySignedW > 0.5 ? input.pmuBatterySignedW : chargerPositiveW)
        let hardwareHasChargeCurrent = hardwareChargeW > 0.3
        let driverSaysCharging = input.batteryIsCharging || input.chargerCurrentmA > 50
        let isActivelyCharging = !input.batteryFullyCharged && (hardwareHasChargeCurrent || (driverSaysCharging && input.notChargingReason == 0))

        let currentSysRef = input.smcSystemW ?? (input.pmuSystemLoadW > 0.3 ? input.pmuSystemLoadW : input.previousLastValidMachineWatts)
        let isGenuineHybrid = input.adapterRatingW > 5.0
            && currentSysRef > (input.adapterRatingW + 1.0)
            && input.rawDischargeSignedWatts < -2.0
        let nextHybridTicks = isGenuineHybrid ? (input.previousConsecutiveHybridTicks + 1) : 0

        if nextHybridTicks >= 3 {
            // === 状态 2: 混合辅助供电 ===
            let rawIn = input.smcAdapterW ?? (input.pmuAdapterInW > 1.0 ? input.pmuAdapterInW : input.adapterRatingW)
            let adapterW = max(1.0, rawIn)
            let assistDischargeW = input.dischargeWatts > 0.5 ? -input.dischargeWatts : input.rawDischargeSignedWatts
            let laptopW = max(0.5, adapterW + abs(assistDischargeW) - usbOutW)
            return PowerFlowOutput(
                state: .hybrid,
                adapterWatts: adapterW,
                batteryWatts: assistDischargeW,
                systemWatts: laptopW,
                consecutiveHybridTicks: nextHybridTicks,
                lastChargeWatts: 0.0,
                lastValidMachineWatts: laptopW
            )
        }

        if isActivelyCharging {
            // === 状态 3: 正在充电 (三路分流: 适配器 -> 电池 + 电脑 + USB外供) ===
            let measuredChargeW: Double
            if hardwareChargeW > 0.3 {
                measuredChargeW = hardwareChargeW
            } else if input.previousLastChargeWatts > 0.5 {
                measuredChargeW = input.previousLastChargeWatts
            } else {
                measuredChargeW = 15.0
            }
            let nextLastChargeW = measuredChargeW > 0.5 ? measuredChargeW : input.previousLastChargeWatts

            let dcInRef = (input.smcAdapterW ?? 0.0) > 0.5 ? input.smcAdapterW! : input.pmuAdapterInW
            let machineAndUsbW: Double

            if let pstrW = input.smcSystemW, dcInRef > 0.5 {
                // 动态辨识 SMC 固件中 PSTR 是否含电池充电功率
                let pstrMatchesDcIn = abs(pstrW - dcInRef) < abs(pstrW - max(0.0, dcInRef - measuredChargeW))
                if pstrMatchesDcIn {
                    let netFromDcIn = dcInRef - measuredChargeW
                    machineAndUsbW = netFromDcIn >= max(1.0, usbOutW + 0.5)
                        ? netFromDcIn
                        : max(max(1.0, input.previousLastValidMachineWatts + usbOutW), usbOutW + 0.5)
                } else {
                    machineAndUsbW = max(1.0, pstrW)
                }
            } else if dcInRef > (measuredChargeW + usbOutW + 0.5) {
                machineAndUsbW = dcInRef - measuredChargeW
            } else if let pstrW = input.smcSystemW, pstrW > 0.5 {
                machineAndUsbW = pstrW
            } else if input.pmuSystemLoadW > 0.5 {
                machineAndUsbW = input.pmuSystemLoadW
            } else {
                machineAndUsbW = max(2.5, input.previousLastValidMachineWatts + usbOutW)
            }

            let laptopW = max(0.5, machineAndUsbW - usbOutW)
            return PowerFlowOutput(
                state: .charging,
                adapterWatts: measuredChargeW + laptopW + usbOutW,
                batteryWatts: measuredChargeW,
                systemWatts: laptopW,
                consecutiveHybridTicks: nextHybridTicks,
                lastChargeWatts: nextLastChargeW,
                lastValidMachineWatts: laptopW
            )
        }

        // === 状态 4: 电源直供 (电池不充电且隐藏) ===
        let totalMachineAndUsbW = input.smcSystemW
            ?? (input.smcAdapterW ?? (input.pmuSystemLoadW > 0.3 ? input.pmuSystemLoadW : max(2.5, input.previousLastValidMachineWatts + usbOutW)))
        let laptopW = max(0.5, totalMachineAndUsbW - usbOutW)
        return PowerFlowOutput(
            state: .bypass,
            adapterWatts: laptopW + usbOutW,
            batteryWatts: 0.0,
            systemWatts: laptopW,
            consecutiveHybridTicks: nextHybridTicks,
            lastChargeWatts: 0.0,
            lastValidMachineWatts: laptopW
        )
    }
}
