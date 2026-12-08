import SwiftUI
import HealthKit

// MARK: - 写入器

final class HealthWriter: ObservableObject {
    private let store = HKHealthStore()
    private let stepType = HKQuantityType.quantityType(forIdentifier: .stepCount)!

    @Published var status: String = "未授权，先点『申请健康权限』"
    @Published var busy: Bool = false

    var authorized: Bool {
        store.authorizationStatus(for: stepType) == .sharingAuthorized
    }

    func requestAuth() {
        guard HKHealthStore.isHealthDataAvailable() else {
            status = "本机不支持健康数据"
            return
        }
        store.requestAuthorization(toShare: [stepType], read: [stepType]) { [weak self] ok, err in
            DispatchQueue.main.async {
                guard let self = self else { return }
                if let err = err {
                    self.status = "授权失败：\(err.localizedDescription)"
                } else if ok || self.authorized {
                    self.status = "已授权，可以写入"
                } else {
                    self.status = "被拒绝。请到 设置 → 健康 → 数据访问权限 → StepWriter 打开『步数』写入"
                }
            }
        }
    }

    /// 先删掉本 App 今天写入的样本，再写一条，避免同一天重复累加。
    /// 样本时间跨度取「今天 00:00 → 现在」，不能是零长度：零长度样本在按时间段聚合的统计里
    /// 可能被丢弃，微信运动读到的就是空/旧值。跨度覆盖全天还能让高优先级源覆盖 iPhone 自记的步数。
    func write(steps: Int, date: Date = Date(), replaceToday: Bool = true) {
        let qty = HKQuantity(unit: .count(), doubleValue: Double(steps))
        let cal = Calendar.current
        let dayStart = cal.startOfDay(for: date)
        // end 至少要比起始晚 1 秒，且不能晚于未来
        let rawEnd = max(date, dayStart.addingTimeInterval(60))
        let dayEnd = min(rawEnd, dayStart.addingTimeInterval(86399))
        let sample = HKQuantitySample(type: stepType, quantity: qty, start: dayStart, end: dayEnd)

        busy = true
        status = "写入中…"

        let save = {
            self.store.save(sample) { [weak self] ok, err in
                DispatchQueue.main.async {
                    guard let self = self else { return }
                    self.busy = false
                    if let err = err {
                        self.status = "写入失败：\(err.localizedDescription)"
                    } else {
                        let f = DateFormatter()
                        f.dateFormat = "HH:mm:ss"
                        self.status = "已写入 \(steps) 步（\(f.string(from: date))）\n去健康 App 看『步数』是否变化"
                    }
                }
            }
        }

        guard replaceToday else { save(); return }

        // 删除今天本 App 写入的旧样本（strictStartDate：startTime 落在 [00:00, 次日00:00) 内）
        let dayEndBound = cal.date(byAdding: .day, value: 1, to: dayStart)!
        let pred = HKQuery.predicateForSamples(withStart: dayStart, end: dayEndBound, options: .strictStartDate)

        // HKHealthStore.deleteObjects 的 completion 是 (Bool, Int, Error?)，必须写满三个参数
        store.deleteObjects(of: stepType, predicate: pred) { _, _, _ in
            save()
        }
    }
}

// MARK: - 界面

struct ContentView: View {
    @StateObject private var writer = HealthWriter()
    @State private var text: String = "20005"
    @State private var replaceToday: Bool = true

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("步数")) {
                    TextField("例如 20005", text: $text)
                        .keyboardType(.numberPad)
                    Toggle("先清空今天本 App 写入的数据", isOn: $replaceToday)
                }

                Section {
                    Button {
                        writer.requestAuth()
                    } label: {
                        Label("申请健康权限", systemImage: "heart.text.square")
                    }

                    Button {
                        guard let n = Int(text), n > 0, n < 200000 else {
                            writer.status = "步数范围 1 - 199999"
                            return
                        }
                        writer.write(steps: n, replaceToday: replaceToday)
                    } label: {
                        Label(writer.busy ? "写入中…" : "写入步数", systemImage: "figure.walk")
                    }
                    .disabled(writer.busy)
                }

                Section(header: Text("状态")) {
                    Text(writer.status)
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }

                Section(header: Text("写完还要做一步"), footer: Text("健康里多个数据源并存时，会用『数据来源』的顺序决定谁生效。把 StepWriter 拖到最上面，微信运动才会读到这个数。")) {
                    Text("健康 → 浏览 → 步数 → 数据来源与访问权限 → 编辑 → 把 StepWriter 拖到顶部")
                        .font(.footnote)
                }
            }
            .navigationTitle("步数写入")
        }
        .navigationViewStyle(.stack)
        .onAppear {
            if writer.authorized { writer.status = "已授权，可以写入" }
        }
    }
}

@main
struct StepWriterApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}
