import Foundation

@main
struct PowerFlowCalculatorTests {
    static var passed = 0
    static var failed = 0

    static func expect(_ condition: Bool, _ name: String) {
        if condition {
            passed += 1
        } else {
            failed += 1
            print("❌ FAIL: \(name)")
        }
    }

    static func expectApprox(_ actual: Double, _ expected: Double, tol: Double = 0.05, _ name: String) {
        if abs(actual - expected) <= tol {
            passed += 1
        } else {
            failed += 1
            print("❌ FAIL: \(name) — expected \(expected), got \(actual)")
        }
    }

    static func main() {
        testSignedInt64Decoding()
        testBatteryOnlyAndBatteryWithUsb()
        testChargingThreeWaySplitWhenPstrEqualsDcIn()
        testChargingThreeWaySplitWhenPstrExcludesBattery()
        testBypassMode()
        testHybridAssistDebounce()

        print("PowerFlowCalculatorTests: \(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }

    static func testSignedInt64Decoding() {
        let negU64 = NSNumber(value: UInt64(18446744073709534647))
        expect(PowerFlowCalculator.signedInt64(from: negU64) == -16969, "UInt64 bitPattern decodes to -16969")
        expect(PowerFlowCalculator.signedInt64(from: NSNumber(value: Int64(-1365))) == -1365, "Negative Int64 decodes to -1365")
        expect(PowerFlowCalculator.signedInt64(from: NSNumber(value: Int64(2439))) == 2439, "Positive Int64 decodes to 2439")
        expect(PowerFlowCalculator.signedInt64(from: nil) == nil, "nil returns nil")
    }

    static func testBatteryOnlyAndBatteryWithUsb() {
        let baseInput = PowerFlowInput(
            externalConnected: false,
            batteryIsCharging: false,
            batteryFullyCharged: false,
            notChargingReason: 0,
            chargerCurrentmA: 0,
            voltageV: 12.21,
            positiveChargeWatts: 0.0,
            dischargeWatts: 16.97,
            rawDischargeSignedWatts: -16.97,
            adapterRatingW: 0.0,
            pmuAdapterInW: 0.0,
            pmuSystemLoadW: 16.97,
            pmuBatterySignedW: -16.97,
            smcSystemW: 16.97,
            smcAdapterW: nil,
            usbOutW: 7.74,
            previousConsecutiveHybridTicks: 0,
            previousLastChargeWatts: 0.0,
            previousLastValidMachineWatts: 9.0
        )

        let out = PowerFlowCalculator.resolve(baseInput)
        expect(out.state == .battery, "Unplugged state is .battery")
        expectApprox(out.adapterWatts, 0.0, "Adapter watts is 0 on battery")
        expectApprox(out.batteryWatts, -16.97, "Battery outflow is -16.97W")
        expectApprox(out.systemWatts, 9.23, "Laptop internal watts separates 7.74W USB out")
    }

    static func testChargingThreeWaySplitWhenPstrEqualsDcIn() {
        // 固件中 PSTR == PDTR (总输入含电池充电)
        let input = PowerFlowInput(
            externalConnected: true,
            batteryIsCharging: false, // 模拟 80% 附近驱动标示滞后但物理电流仍在充入
            batteryFullyCharged: false,
            notChargingReason: 1,
            chargerCurrentmA: 0,
            voltageV: 12.80,
            positiveChargeWatts: 15.0,
            dischargeWatts: 0.0,
            rawDischargeSignedWatts: 0.0,
            adapterRatingW: 65.0,
            pmuAdapterInW: 24.8,
            pmuSystemLoadW: 9.8,
            pmuBatterySignedW: 15.0,
            smcSystemW: 24.8,
            smcAdapterW: 24.8,
            usbOutW: 2.5,
            previousConsecutiveHybridTicks: 0,
            previousLastChargeWatts: 0.0,
            previousLastValidMachineWatts: 7.3
        )

        let out = PowerFlowCalculator.resolve(input)
        expect(out.state == .charging, "Hardware charge current overrides notChargingReason")
        expectApprox(out.batteryWatts, 15.0, "Battery gets 15.0W")
        expectApprox(out.systemWatts, 7.3, "Laptop gets 7.3W")
        expectApprox(out.adapterWatts, 24.8, "Adapter conserves 15.0 + 7.3 + 2.5 = 24.8W")
    }

    static func testChargingThreeWaySplitWhenPstrExcludesBattery() {
        // 固件中 PSTR == SystemLoad (不含电池充电)
        let input = PowerFlowInput(
            externalConnected: true,
            batteryIsCharging: true,
            batteryFullyCharged: false,
            notChargingReason: 0,
            chargerCurrentmA: 2463,
            voltageV: 12.94,
            positiveChargeWatts: 31.57,
            dischargeWatts: 0.0,
            rawDischargeSignedWatts: 0.0,
            adapterRatingW: 65.0,
            pmuAdapterInW: 55.42,
            pmuSystemLoadW: 23.85,
            pmuBatterySignedW: 31.57,
            smcSystemW: 23.85,
            smcAdapterW: 55.42,
            usbOutW: 10.90,
            previousConsecutiveHybridTicks: 0,
            previousLastChargeWatts: 0.0,
            previousLastValidMachineWatts: 12.95
        )

        let out = PowerFlowCalculator.resolve(input)
        expect(out.state == .charging, "Active charging state")
        expectApprox(out.batteryWatts, 31.57, "Battery gets 31.57W")
        expectApprox(out.systemWatts, 12.95, "Laptop gets 23.85 - 10.90 = 12.95W")
        expectApprox(out.adapterWatts, 55.42, "Adapter equals 31.57 + 12.95 + 10.90 = 55.42W")
    }

    static func testBypassMode() {
        let input = PowerFlowInput(
            externalConnected: true,
            batteryIsCharging: false,
            batteryFullyCharged: false,
            notChargingReason: 16777216,
            chargerCurrentmA: 0,
            voltageV: 12.57,
            positiveChargeWatts: 0.0,
            dischargeWatts: 0.0,
            rawDischargeSignedWatts: 0.0,
            adapterRatingW: 65.0,
            pmuAdapterInW: 9.75,
            pmuSystemLoadW: 9.75,
            pmuBatterySignedW: 0.0,
            smcSystemW: 9.23,
            smcAdapterW: 9.10,
            usbOutW: 0.0,
            previousConsecutiveHybridTicks: 0,
            previousLastChargeWatts: 0.0,
            previousLastValidMachineWatts: 9.0
        )

        let out = PowerFlowCalculator.resolve(input)
        expect(out.state == .bypass, "Zero current enters .bypass")
        expectApprox(out.batteryWatts, 0.0, "Battery watts is 0 in bypass")
        expectApprox(out.systemWatts, 9.23, "System watts aligns with SMC PSTR")
        expectApprox(out.adapterWatts, 9.23, "Adapter equals system watts")
    }

    static func testHybridAssistDebounce() {
        var input = PowerFlowInput(
            externalConnected: true,
            batteryIsCharging: false,
            batteryFullyCharged: false,
            notChargingReason: 0,
            chargerCurrentmA: 0,
            voltageV: 11.8,
            positiveChargeWatts: 0.0,
            dischargeWatts: 10.0,
            rawDischargeSignedWatts: -10.0,
            adapterRatingW: 30.0,
            pmuAdapterInW: 30.0,
            pmuSystemLoadW: 40.0,
            pmuBatterySignedW: -10.0,
            smcSystemW: 40.0,
            smcAdapterW: 30.0,
            usbOutW: 0.0,
            previousConsecutiveHybridTicks: 2,
            previousLastChargeWatts: 0.0,
            previousLastValidMachineWatts: 30.0
        )

        let out = PowerFlowCalculator.resolve(input)
        expect(out.state == .hybrid, "3rd consecutive overload tick triggers .hybrid")
        expectApprox(out.adapterWatts, 30.0, "Adapter contributes 30W")
        expectApprox(out.batteryWatts, -10.0, "Battery assists -10W")
        expectApprox(out.systemWatts, 40.0, "System receives 40W")

        input.previousConsecutiveHybridTicks = 0
        let outEarly = PowerFlowCalculator.resolve(input)
        expect(outEarly.state != .hybrid, "1st tick does not trigger .hybrid before debounce")
    }
}
