// 价签工具 ESLTool —— 单文件版本
// 一个文件装下：BLE 管理、参数模型、扫描/参数/OTA/调试 四个页面
// SwiftUI + CoreBluetooth，iOS 16+，无第三方依赖

import SwiftUI
import UIKit
import Foundation
import CoreBluetooth
import UniformTypeIdentifiers
import CryptoKit


/// 价签屏可调参数（与汉朔 / 云里物里 / 通用 ESL 工具对齐的常用项）
struct DeviceParams: Codable, Equatable {

    // MARK: 通信
    var serviceUUID: String = "FFE0"
    var writeCharUUID: String = "FFE1"
    var notifyCharUUID: String = "FFE2"

    // MARK: 射频
    var advIntervalMs: Int = 100      // 广播间隔 20~2000 ms
    var txPower: Int = 0              // 发射功率 -20 ~ +8 dBm
    var connIntervalMs: Int = 30      // 连接间隔 15~200 ms
    var mtu: Int = 185                // 期望 MTU 23~247

    // MARK: 屏幕
    var screenWidth: Int = 250
    var screenHeight: Int = 122
    var colorMode: Int = 0            // 0 黑白 / 1 黑白红 / 2 黑白黄
    var refreshMode: Int = 0          // 0 全刷 / 1 局刷
    var rotate: Int = 0               // 0 / 90 / 180 / 270
    var lowBatteryMv: Int = 2400      // 低电阈值 mV
    var wakeIntervalSec: Int = 60     // 唤醒周期 s

    // MARK: OTA
    var otaChunk: Int = 20            // 每包字节
    var otaDelayMs: Int = 20          // 包间延时
    var otaWaitAck: Bool = false      // 是否等设备回包
    var otaAckTimeoutMs: Int = 600    // 等包超时

    static let storeKey = "ESLTool.params.v1"

    static func load() -> DeviceParams {
        guard let data = UserDefaults.standard.data(forKey: storeKey),
              let p = try? JSONDecoder().decode(DeviceParams.self, from: data)
        else { return DeviceParams() }
        return p
    }

    static func save(_ p: DeviceParams) {
        if let data = try? JSONEncoder().encode(p) {
            UserDefaults.standard.set(data, forKey: storeKey)
        }
    }

    func jsonString() -> String? {
        let enc = JSONEncoder()
        enc.outputFormatting = .sortedKeys
        guard let data = try? enc.encode(self) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var colorModeText: String {
        switch colorMode {
        case 0: return "黑白"
        case 1: return "黑白红"
        case 2: return "黑白黄"
        default: return "未知"
        }
    }

    var refreshModeText: String { refreshMode == 0 ? "全刷" : "局刷" }
}


func md5Hex(_ data: Data) -> String {
    Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
}


// MARK: - 设备模型

struct FoundDevice: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
}

// MARK: - BLE 管理

final class BLEManager: NSObject, ObservableObject {

    @Published var stateText = "蓝牙未就绪"
    @Published var isScanning = false
    @Published var devices: [FoundDevice] = []
    @Published var connectedName: String?

    @Published var logs: [String] = []
    @Published var notifyText = ""

    @Published var transferRunning = false
    @Published var progress: Double = 0
    @Published var transferNote = ""

    /// 当前参数（由参数页写入，连接时用于按 UUID 过滤服务）
    @Published var params = DeviceParams.load()
    @Published var ready = false

    private var central: CBCentralManager!
    private var store: [UUID: CBPeripheral] = [:]
    private var target: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var scanStopWork: DispatchWorkItem?

    // 分包发送状态机
    private var txData = Data()
    private var txOffset = 0
    private var txChunk = 20
    private var txDelay: TimeInterval = 0.02
    private var txWithResponse = true
    private var txWaitAck = false
    private var txAckTimeout: TimeInterval = 0.6
    private var awaitingAck = false
    private var ackTimer: DispatchWorkItem?

    override init() {
        super.init()
        central = CBCentralManager(delegate: self, queue: .main)
    }

    // MARK: 对外能力

    func log(_ s: String) {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        let line = "[\(f.string(from: Date()))] \(s)"
        logs.append(line)
        if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        transferNoteIfNeeded(line)
    }

    private func transferNoteIfNeeded(_ line: String) {
        // 仅调试期观察用，正式不写入界面
    }

    func startScan() {
        guard central.state == .poweredOn else {
            log("蓝牙不可用：\(stateText)")
            return
        }
        devices.removeAll()
        store.removeAll()
        central.scanForPeripherals(withServices: nil,
                                   options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
        isScanning = true
        log("开始扫描（10 秒）")

        scanStopWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.stopScan() }
        scanStopWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 10, execute: w)
    }

    func stopScan() {
        central.stopScan()
        isScanning = false
        log("停止扫描，发现 \(devices.count) 台")
    }

    func connect(_ d: FoundDevice) {
        guard let p = store[d.id] else { return }
        central.stopScan()
        isScanning = false
        target = p
        p.delegate = self
        central.connect(p, options: nil)
        log("连接 \(d.name) ...")
    }

    func disconnect() {
        guard let p = target else { return }
        central.cancelPeripheralConnection(p)
        log("断开连接")
    }

    var isConnected: Bool { ready }

    /// 按十六进制字符串发送一条指令
    func sendHex(_ hex: String) {
        guard let data = Data(hexString: hex) else {
            log("十六进制格式不正确")
            return
        }
        writeRaw(data)
    }

    /// 下发参数（JSON 文本，固件侧自行解析）
    func pushParams(_ p: DeviceParams) {
        params = p
        DeviceParams.save(p)
        guard let json = p.jsonString() else {
            log("参数序列化失败")
            return
        }
        guard let data = json.data(using: .utf8) else { return }
        log("下发参数 \(data.count) 字节")
        sendChunked(data,
                    chunk: p.otaChunk,
                    delay: TimeInterval(p.otaDelayMs) / 1000.0,
                    withResponse: true,
                    waitAck: false,
                    ackTimeout: 0.6,
                    note: "下发参数")
    }

    /// 固件升级：整包分块写入
    func startOTA(_ data: Data) {
        let p = params
        sendChunked(data,
                    chunk: p.otaChunk,
                    delay: TimeInterval(p.otaDelayMs) / 1000.0,
                    withResponse: true,
                    waitAck: p.otaWaitAck,
                    ackTimeout: TimeInterval(p.otaAckTimeoutMs) / 1000.0,
                    note: "OTA 升级")
    }

    // MARK: 分包发送

    private func sendChunked(_ data: Data,
                             chunk: Int,
                             delay: TimeInterval,
                             withResponse: Bool,
                             waitAck: Bool,
                             ackTimeout: TimeInterval,
                             note: String) {
        guard isConnected else {
            log("\(note)：设备未连接")
            return
        }
        txData = data
        txOffset = 0
        txChunk = max(1, chunk)
        txDelay = max(0, delay)
        txWithResponse = withResponse
        txWaitAck = waitAck
        txAckTimeout = max(0.1, ackTimeout)
        awaitingAck = false
        progress = 0
        transferRunning = true
        transferNote = "\(note) 0%"
        log("\(note)：共 \(data.count) 字节，分块 \(txChunk)")
        nextChunk()
    }

    private func writeRaw(_ data: Data) {
        guard let p = target, let c = writeChar else {
            log("未连接或写入特征未就绪")
            return
        }
        let type: CBCharacteristicWriteType =
            c.properties.contains(.write) ? .withResponse : .withoutResponse
        p.writeValue(data, for: c, type: type)
        log("发送 \(data.count) 字节 \(type == .withResponse ? "(有应答)" : "(无应答)")")
    }

    private func nextChunk() {
        guard transferRunning else { return }
        guard let p = target, let c = writeChar else {
            finishTransfer("连接已断开", ok: false)
            return
        }
        if txOffset >= txData.count {
            finishTransfer("传输完成 \(txData.count) 字节", ok: true)
            return
        }
        let maxLen = p.maximumWriteValueLength(for: txWithResponse ? .withResponse : .withoutResponse)
        let len = min(min(txChunk, max(1, maxLen)), txData.count - txOffset)
        let sub = txData.subdata(in: txOffset..<(txOffset + len))
        let type: CBCharacteristicWriteType =
            (txWithResponse || !c.properties.contains(.writeWithoutResponse)) ? .withResponse : .withoutResponse
        p.writeValue(sub, for: c, type: type)
        txOffset += len
        progress = Double(txOffset) / Double(max(1, txData.count))
        transferNote = String(format: "传输中 %d%%", Int(progress * 100))

        if type == .withoutResponse && !txWaitAck {
            DispatchQueue.main.asyncAfter(deadline: .now() + txDelay) { [weak self] in
                self?.nextChunk()
            }
        } else if txWaitAck {
            awaitingAck = true
            ackTimer?.cancel()
            let w = DispatchWorkItem { [weak self] in self?.ackTimedOut() }
            ackTimer = w
            DispatchQueue.main.asyncAfter(deadline: .now() + txAckTimeout, execute: w)
        }
    }

    private func ackTimedOut() {
        guard awaitingAck else { return }
        awaitingAck = false
        log("等待应答超时，继续发送")
        DispatchQueue.main.asyncAfter(deadline: .now() + txDelay) { [weak self] in
            self?.nextChunk()
        }
    }

    private func ackReceived() {
        guard awaitingAck else { return }
        awaitingAck = false
        ackTimer?.cancel()
        DispatchQueue.main.asyncAfter(deadline: .now() + txDelay) { [weak self] in
            self?.nextChunk()
        }
    }

    private func finishTransfer(_ msg: String, ok: Bool) {
        transferRunning = false
        awaitingAck = false
        ackTimer?.cancel()
        transferNote = (ok ? "✅ " : "❌ ") + msg
        if ok { progress = 1.0 }
        log(msg)
    }
}

// MARK: - CBCentralManagerDelegate

extension BLEManager: CBCentralManagerDelegate {

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        switch central.state {
        case .poweredOn:   stateText = "蓝牙可用"
        case .poweredOff:  stateText = "蓝牙已关闭"
        case .unauthorized: stateText = "未授权蓝牙"
        case .unsupported: stateText = "设备不支持 BLE"
        case .resetting:   stateText = "蓝牙重启中"
        default:           stateText = "未知状态"
        }
        log("蓝牙状态：\(stateText)")
    }

    func centralManager(_ central: CBCentralManager,
                        didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any],
                        rssi RSSI: NSNumber) {
        let name = peripheral.name
            ?? (advertisementData[CBAdvertisementDataLocalNameKey] as? String)
            ?? "未命名"
        let rssi = RSSI.intValue
        if let idx = devices.firstIndex(where: { $0.id == peripheral.identifier }) {
            devices[idx].rssi = rssi
            if devices[idx].name == "未命名" { devices[idx].name = name }
        } else {
            devices.append(FoundDevice(id: peripheral.identifier, name: name, rssi: rssi))
            store[peripheral.identifier] = peripheral
        }
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectedName = peripheral.name ?? "已连接"
        log("已连接 \(connectedName ?? "")，发现服务中")
        peripheral.delegate = self
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager,
                        didFailToConnect peripheral: CBPeripheral,
                        error: Error?) {
        connectedName = nil
        log("连接失败：\(error?.localizedDescription ?? "未知")")
    }

    func centralManager(_ central: CBCentralManager,
                        didDisconnectPeripheral peripheral: CBPeripheral,
                        error: Error?) {
        connectedName = nil
        ready = false
        writeChar = nil
        notifyChar = nil
        target = nil
        if transferRunning { finishTransfer("连接断开，传输中止", ok: false) }
        log("连接断开 \(error?.localizedDescription ?? "")")
    }
}

// MARK: - CBPeripheralDelegate

extension BLEManager: CBPeripheralDelegate {

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        if let e = error { log("发现服务失败：\(e.localizedDescription)"); return }
        guard let services = peripheral.services else { return }
        for s in services {
            log("服务 \(s.uuid.uuidString)")
            peripheral.discoverCharacteristics(nil, for: s)
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didDiscoverCharacteristicsFor service: CBService,
                    error: Error?) {
        if let e = error { log("发现特征失败：\(e.localizedDescription)"); return }
        guard let chars = service.characteristics else { return }
        for c in chars {
            log("  特征 \(c.uuid.uuidString) props=\(c.properties.rawValue)")
            if c.properties.contains(.notify) || c.properties.contains(.indicate) {
                if notifyChar == nil {
                    notifyChar = c
                    peripheral.setNotifyValue(true, for: c)
                }
            }
            if c.properties.contains(.write) || c.properties.contains(.writeWithoutResponse) {
                if writeChar == nil || c.properties.contains(.write) {
                    writeChar = c
                }
            }
        }
        if let wc = writeChar {
            ready = true
            log("写入特征就绪：\(wc.uuid.uuidString)")
            log("单次最大写入 \(peripheral.maximumWriteValueLength(for: .withResponse)) 字节")
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        if let e = error {
            finishTransfer("写入失败：\(e.localizedDescription)", ok: false)
            return
        }
        guard transferRunning else { return }
        if awaitingAck { return }   // 等设备回包
        DispatchQueue.main.asyncAfter(deadline: .now() + txDelay) { [weak self] in
            self?.nextChunk()
        }
    }

    func peripheral(_ peripheral: CBPeripheral,
                    didUpdateValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let d = characteristic.value else { return }
        notifyText = d.hexString
        log("← \(d.hexString)")
        if awaitingAck { ackReceived() }
    }
}

// MARK: - 工具

extension Data {
    init?(hexString: String) {
        let clean = hexString
            .replacingOccurrences(of: "0x", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ",", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard !clean.isEmpty, clean.count % 2 == 0 else { return nil }
        var bytes: [UInt8] = []
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            guard let b = UInt8(clean[idx..<next], radix: 16) else { return nil }
            bytes.append(b)
            idx = next
        }
        self.init()
        self.append(contentsOf: bytes)
    }

    var hexString: String {
        map { String(format: "%02X", $0) }.joined(separator: " ")
    }
}


struct ScanView: View {
    @ObservedObject var ble: BLEManager

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack {
                        Circle()
                            .fill(ble.connectedName == nil ? Color.gray : Color.green)
                            .frame(width: 8, height: 8)
                        Text(ble.connectedName.map { "已连接 \($0)" } ?? ble.stateText)
                            .font(.footnote)
                            .foregroundColor(.secondary)
                        Spacer()
                        if ble.connectedName != nil {
                            Button("断开") { ble.disconnect() }
                                .buttonStyle(.borderless)
                        }
                    }
                }

                Section("附近设备") {
                    if ble.devices.isEmpty {
                        Text(ble.isScanning ? "扫描中…" : "点右上角开始扫描")
                            .foregroundColor(.secondary)
                    }
                    ForEach(ble.devices) { d in
                        Button {
                            ble.connect(d)
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(d.name).foregroundColor(.primary)
                                    Text(d.id.uuidString.prefix(8))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Spacer()
                                Text("\(d.rssi) dBm")
                                    .font(.caption)
                                    .foregroundColor(d.rssi > -60 ? .green : .orange)
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                    }
                }

                Section {
                    Text("先扫描 → 点设备连接 → 到参数页下发 → 升级页选 bin。若固件未使用标准 FFE0 服务，可在参数页改 UUID。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("价签工具")
            .toolbar {
                Button(ble.isScanning ? "停止" : "扫描") {
                    ble.isScanning ? ble.stopScan() : ble.startScan()
                }
            }
        }
    }
}


struct ParamView: View {
    @ObservedObject var ble: BLEManager
    @State private var p: DeviceParams = DeviceParams.load()
    @State private var toast = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("通信 UUID（按固件实际改）") {
                    LabeledField(title: "服务", text: $p.serviceUUID)
                    LabeledField(title: "写入", text: $p.writeCharUUID)
                    LabeledField(title: "通知", text: $p.notifyCharUUID)
                }

                Section("射频") {
                    Stepper(value: $p.advIntervalMs, in: 20...2000, step: 10) {
                        Row(title: "广播间隔", value: "\(p.advIntervalMs) ms")
                    }
                    Stepper(value: $p.txPower, in: -20...8, step: 1) {
                        Row(title: "发射功率", value: "\(p.txPower) dBm")
                    }
                    Stepper(value: $p.connIntervalMs, in: 15...200, step: 5) {
                        Row(title: "连接间隔", value: "\(p.connIntervalMs) ms")
                    }
                    Stepper(value: $p.mtu, in: 23...247, step: 4) {
                        Row(title: "期望 MTU", value: "\(p.mtu)")
                    }
                }

                Section("屏幕") {
                    Stepper(value: $p.screenWidth, in: 60...500, step: 2) {
                        Row(title: "宽度", value: "\(p.screenWidth) px")
                    }
                    Stepper(value: $p.screenHeight, in: 30...500, step: 2) {
                        Row(title: "高度", value: "\(p.screenHeight) px")
                    }
                    Picker("色型", selection: $p.colorMode) {
                        Text("黑白").tag(0)
                        Text("黑白红").tag(1)
                        Text("黑白黄").tag(2)
                    }
                    Picker("刷新模式", selection: $p.refreshMode) {
                        Text("全刷").tag(0)
                        Text("局刷").tag(1)
                    }
                    Picker("旋转", selection: $p.rotate) {
                        Text("0°").tag(0)
                        Text("90°").tag(90)
                        Text("180°").tag(180)
                        Text("270°").tag(270)
                    }
                }

                Section("电源 / 唤醒") {
                    Stepper(value: $p.lowBatteryMv, in: 1800...3000, step: 50) {
                        Row(title: "低电阈值", value: "\(p.lowBatteryMv) mV")
                    }
                    Stepper(value: $p.wakeIntervalSec, in: 5...3600, step: 5) {
                        Row(title: "唤醒周期", value: "\(p.wakeIntervalSec) s")
                    }
                }

                Section("OTA 分包") {
                    Stepper(value: $p.otaChunk, in: 8...240, step: 4) {
                        Row(title: "每包字节", value: "\(p.otaChunk) B")
                    }
                    Stepper(value: $p.otaDelayMs, in: 0...200, step: 5) {
                        Row(title: "包间延时", value: "\(p.otaDelayMs) ms")
                    }
                    Toggle("等待设备回包", isOn: $p.otaWaitAck)
                    Stepper(value: $p.otaAckTimeoutMs, in: 100...3000, step: 50) {
                        Row(title: "回包超时", value: "\(p.otaAckTimeoutMs) ms")
                    }
                }

                Section {
                    Button {
                        ble.pushParams(p)
                        toast = "已下发参数"
                    } label: {
                        Label("下发参数", systemImage: "paperplane")
                    }
                    .disabled(!ble.isConnected)

                    Button {
                        UIPasteboard.general.string = p.jsonString() ?? ""
                        toast = "参数 JSON 已复制"
                    } label: {
                        Label("复制参数 JSON", systemImage: "doc.on.doc")
                    }

                    Button {
                        if let s = UIPasteboard.general.string,
                           let d = s.data(using: .utf8),
                           let v = try? JSONDecoder().decode(DeviceParams.self, from: d) {
                            p = v
                            toast = "已从剪贴板导入"
                        } else {
                            toast = "剪贴板内容不是有效参数"
                        }
                    } label: {
                        Label("从剪贴板导入", systemImage: "doc.on.clipboard")
                    }
                }

                Section {
                    Text(toast.isEmpty ? "参数会保存在本机；下发时以 JSON 文本分块写入写入特征，固件侧按同名字段解析。" : toast)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("参数")
            .onChange(of: p) { newValue in
                DeviceParams.save(newValue)
                ble.params = newValue
            }
        }
    }
}

private struct Row: View {
    let title: String
    let value: String
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary).monospacedDigit()
        }
    }
}

private struct LabeledField: View {
    let title: String
    @Binding var text: String
    var body: some View {
        HStack {
            Text(title).frame(width: 48, alignment: .leading)
            TextField("UUID", text: $text)
                .font(.system(.footnote, design: .monospaced))
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .keyboardType(.asciiCapable)
        }
    }
}


struct OTAView: View {
    @ObservedObject var ble: BLEManager
    @State private var showPicker = false
    @State private var fileName = ""
    @State private var fileSize = 0
    @State private var payload = Data()
    @State private var errorText = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("固件文件") {
                    Button {
                        showPicker = true
                    } label: {
                        HStack {
                            Image(systemName: "doc.zipper")
                            Text(fileName.isEmpty ? "选择 .bin 固件" : fileName)
                                .lineLimit(1)
                            Spacer()
                            if fileSize > 0 {
                                Text("\(fileSize) B").foregroundColor(.secondary)
                            }
                        }
                    }

                    if !payload.isEmpty {
                        HStack {
                            Text("MD5")
                            Spacer()
                            Text(md5Hex(payload)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }

                Section("传输参数（在参数页可调）") {
                    Row2(title: "每包字节", value: "\(ble.params.otaChunk) B")
                    Row2(title: "包间延时", value: "\(ble.params.otaDelayMs) ms")
                    Row2(title: "等待回包", value: ble.params.otaWaitAck ? "是" : "否")
                }

                Section("进度") {
                    ProgressView(value: ble.progress)
                    Text(ble.transferNote.isEmpty ? "未开始" : ble.transferNote)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section {
                    Button {
                        ble.startOTA(payload)
                    } label: {
                        Label("开始升级", systemImage: "arrow.up.circle.fill")
                    }
                    .disabled(payload.isEmpty || !ble.isConnected || ble.transferRunning)

                    if !ble.isConnected {
                        Text("未连接设备").font(.caption).foregroundColor(.orange)
                    }
                    if !errorText.isEmpty {
                        Text(errorText).font(.caption).foregroundColor(.red)
                    }
                }

                Section {
                    Text("App 只做「按块写入」：bin 原样分块写到写入特征，不包头、不做 CRC 校验，避免猜错固件协议。若固件要求包头/CRC，请用调试页先发指令，或告诉我帧格式我加进去。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .navigationTitle("OTA 升级")
            .fileImporter(isPresented: $showPicker,
                          allowedContentTypes: [.data, .item],
                          allowsMultipleSelection: false) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    loadFile(url)
                case .failure(let err):
                    errorText = err.localizedDescription
                }
            }
        }
    }

    private func loadFile(_ url: URL) {
        errorText = ""
        let secure = url.startAccessingSecurityScopedResource()
        defer { if secure { url.stopAccessingSecurityScopedResource() } }
        do {
            let d = try Data(contentsOf: url)
            payload = d
            fileSize = d.count
            fileName = url.lastPathComponent
        } catch {
            errorText = "读取失败：\(error.localizedDescription)"
        }
    }
}

private struct Row2: View {
    let title: String
    let value: String
    var body: some View {
        HStack {
            Text(title)
            Spacer()
            Text(value).foregroundColor(.secondary)
        }
    }
}


struct TerminalView: View {
    @ObservedObject var ble: BLEManager
    @State private var hex = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    TextField("如 01 A0 00", text: $hex)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.footnote, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .keyboardType(.asciiCapable)
                    Button("发送") {
                        ble.sendHex(hex)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!ble.isConnected)
                }
                .padding()

                HStack {
                    Text("最近回包：\(ble.notifyText)")
                        .font(.system(.caption, design: .monospaced))
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button {
                        ble.logs.removeAll()
                    } label: {
                        Image(systemName: "trash")
                    }
                }
                .padding(.horizontal)

                Divider()

                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(ble.logs.enumerated()), id: \.offset) { idx, line in
                                Text(line)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundColor(line.contains("←") ? .cyan : .primary)
                                    .id(idx)
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: ble.logs.count) { _ in
                        if let last = ble.logs.indices.last {
                            withAnimation { proxy.scrollTo(last, anchor: .bottom) }
                        }
                    }
                }
            }
            .navigationTitle("调试 / 日志")
        }
    }
}


struct RootView: View {
    @StateObject private var ble = BLEManager()

    var body: some View {
        TabView {
            ScanView(ble: ble)
                .tabItem { Label("扫描", systemImage: "antenna.radiowaves.left.and.right") }

            ParamView(ble: ble)
                .tabItem { Label("参数", systemImage: "slider.horizontal.3") }

            OTAView(ble: ble)
                .tabItem { Label("升级", systemImage: "arrow.up.circle") }

            TerminalView(ble: ble)
                .tabItem { Label("调试", systemImage: "terminal") }
        }
        .accentColor(.cyan)
    }
}

struct RootView_Previews: PreviewProvider {
    static var previews: some View {
        RootView()
    }
}


@main
struct ESLToolApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
