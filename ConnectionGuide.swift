import AppKit
import SwiftUI

final class ConnectionGuideModel: ObservableObject {
    @Published var devices: [String] = []
    @Published var busy = false
    @Published var status = ""
    @Published var step = 0
    @Published var wired = false
    @Published var selection = ""
    var connect: (String, Bool) -> Void = { _, _ in }
}

struct ConnectionGuide: View {
    @ObservedObject var model: ConnectionGuideModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let close: () -> Void

    private let titles = ["准备 iPad", "选择要连接的 iPad", "在 iPad 上查看桌面"]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("首次连接").font(.system(size: 14, weight: .semibold)).foregroundStyle(.secondary)
            illustration
            HStack(alignment: .firstTextBaseline) {
                Text(titles[model.step]).font(.system(size: 25, weight: .bold))
                Spacer()
                Text("\(model.step + 1) / 3").font(.footnote.monospacedDigit()).foregroundStyle(.secondary)
            }
            Group {
                switch model.step {
                case 0: preparation
                case 1: deviceSelection
                default: completion
                }
            }
            .frame(height: 115, alignment: .topLeading)
            HStack {
                if model.step > 0 {
                    Button("上一步") { move(to: model.step - 1) }
                }
                Spacer()
                Button("关闭", action: close)
                if model.step == 0 {
                    Button("下一步") { move(to: 1) }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else if model.step == 1 {
                    Button("连接 iPad") {
                        model.connect(model.selection, model.wired)
                        move(to: 2)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.busy || !model.devices.contains(model.selection))
                } else {
                    Button("完成", action: close)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(26)
        .frame(width: 500, height: 465)
    }

    private var preparation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("解锁 iPad，确认两台设备登录同一个已启用双重认证的 Apple 账户。")
            Picker("连接方式", selection: $model.wired) {
                Text("无线").tag(false)
                Text("USB").tag(true)
            }.pickerStyle(.segmented)
            Text(model.wired ? "用数据线连接 iPad。如果出现提示，请在 iPad 上轻点「信任」。"
                       : "在两台设备上开启 Wi-Fi、蓝牙和接力，然后把 iPad 放在 Mac 附近。")
                .foregroundStyle(.secondary)
        }
    }

    private var deviceSelection: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.devices.isEmpty {
                Text("正在等待可用的 iPad")
                Text("保持 iPad 解锁并靠近 Mac，或检查 USB 数据线和信任提示。发现设备后会自动显示在这里。")
                    .foregroundStyle(.secondary)
            } else {
                Picker("iPad", selection: $model.selection) {
                    if !model.devices.contains(model.selection) {
                        Text("请选择").tag("")
                    }
                    ForEach(model.devices, id: \.self) { Text($0).tag($0) }
                }
                Text("选择设备后，应用会请求系统随行，并在连接后将 iPad 设为主显示器。")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var completion: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                if model.busy { ProgressView().controlSize(.small) }
                Text(model.status).fontWeight(.semibold)
            }
            Text("连接成功后，Mac 桌面会出现在 iPad 上。以后可从菜单栏查看状态、重新连接，或开启「登录时打开」。")
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }

    private var illustration: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let phase = reduceMotion ? 0.5 : context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 2) / 2
            HStack(spacing: 22) {
                Image(systemName: "macmini.fill")
                    .font(.system(size: 43, weight: .medium))
                    .foregroundStyle(.white)
                ZStack {
                    Capsule().fill(.white.opacity(0.2)).frame(width: 64, height: 3)
                    Circle()
                        .fill(Color.cyan)
                        .frame(width: 8, height: 8)
                        .offset(x: (phase - 0.5) * 56)
                }
                ZStack(alignment: .bottomTrailing) {
                    Image(systemName: "ipad.landscape")
                        .font(.system(size: 69, weight: .regular))
                        .foregroundStyle(.white)
                        .scaleEffect(model.step == 1 ? 1 + 0.035 * sin(phase * 2 * .pi) : 1)
                    if model.step == 0 || model.step == 2 {
                        Image(systemName: model.step == 2 ? "arrow.right" : (model.wired ? "cable.connector" : "lock.open.fill"))
                            .font(.system(size: 16, weight: .semibold))
                            .padding(7)
                            .foregroundStyle(.white)
                            .background(Color.indigo, in: Circle())
                            .offset(x: 6, y: 4)
                    }
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 150)
            .background(
                LinearGradient(colors: [Color(red: 0.05, green: 0.16, blue: 0.37),
                                        Color(red: 0.22, green: 0.16, blue: 0.58)],
                               startPoint: .topLeading, endPoint: .bottomTrailing),
                in: RoundedRectangle(cornerRadius: 20)
            )
        }
        .accessibilityHidden(true)
    }

    private func move(to index: Int) {
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { model.step = index }
    }
}
