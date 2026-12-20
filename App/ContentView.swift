import SwiftUI
import ReplayKit
import UIKit

final class AppModel: ObservableObject {
    @Published var devices: [TVDevice] = []
    @Published var searching = false
    @Published var selected: TVDevice? = SharedSettings.selectedDevice
    @Published var browserOnly = SharedSettings.hasChoice && SharedSettings.selectedDevice == nil
    @Published var status = SharedSettings.lastStatus
    @Published var address = ""

    func refresh() {
        status = SharedSettings.lastStatus
        if let ip = NetUtil.localIPv4()?.address {
            address = "http://\(ip):8080"
        } else {
            address = ""
        }
    }

    func search(extraHost: String? = nil) {
        guard !searching else { return }
        searching = true
        refresh()
        Discovery.search(extraHosts: extraHost.map { [$0] } ?? []) { [weak self] found in
            guard let self else { return }
            self.searching = false
            var list = self.devices
            for d in found where !list.contains(where: { $0.controlURL == d.controlURL }) { list.append(d) }
            self.devices = list
            // A single TV and no choice yet: pick it for the user.
            if !SharedSettings.hasChoice, list.count == 1 { self.choose(list[0]) }
        }
    }

    func choose(_ device: TVDevice?) {
        selected = device
        browserOnly = device == nil
        SharedSettings.choose(device)
    }

    var rows: [TVDevice] {
        var list = devices
        if let s = selected, !list.contains(where: { $0.controlURL == s.controlURL }) { list.insert(s, at: 0) }
        return list
    }
}

struct ContentView: View {
    @StateObject private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var askIP = false
    @State private var typedIP = ""

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        BroadcastPicker.open()
                    } label: {
                        HStack(spacing: 14) {
                            Image(systemName: "rectangle.on.rectangle")
                                .font(.system(size: 26, weight: .semibold))
                            VStack(alignment: .leading, spacing: 2) {
                                Text("התחל שיקוף").font(.headline)
                                Text(targetLine).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }
                    .background(BroadcastPicker().frame(width: 1, height: 1).opacity(0.02))
                    if !model.status.isEmpty {
                        Text(model.status).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text("נפתח חלון של אפל: בוחרים בו \"שיקוף מסך\" ולוחצים \"התחל שידור\". כדי לעצור, לוחצים על הנקודה האדומה למעלה במסך.")
                }

                Section {
                    ForEach(model.rows) { device in
                        row(title: device.name, subtitle: device.host,
                            icon: "tv", checked: model.selected?.controlURL == device.controlURL) {
                            model.choose(device)
                        }
                    }
                    row(title: "רק דרך הדפדפן של הטלוויזיה", subtitle: "בלי לשלוח לטלוויזיה אוטומטית",
                        icon: "globe", checked: model.browserOnly) {
                        model.choose(nil)
                    }
                    Button {
                        model.search()
                    } label: {
                        HStack {
                            Label("חפש טלוויזיות שוב", systemImage: "arrow.clockwise")
                            Spacer()
                            if model.searching { ProgressView() }
                        }
                    }
                    .disabled(model.searching)
                    Button {
                        typedIP = ""
                        askIP = true
                    } label: {
                        Label("הוסף טלוויזיה לפי כתובת IP", systemImage: "plus")
                    }
                } header: {
                    Text("לאן לשדר")
                } footer: {
                    if model.rows.isEmpty && !model.searching {
                        Text("לא נמצאה טלוויזיה. בודקים שהטלוויזיה דלוקה ומחוברת לאותו Wi-Fi, ושבהגדרות האייפון, תחת פרטיות ← רשת מקומית, האפליקציה מורשית.")
                    }
                }

                Section {
                    if model.address.isEmpty {
                        Text("האייפון לא מחובר ל-Wi-Fi.")
                    } else {
                        Text("מתחילים שיקוף, ואז פותחים בדפדפן של הטלוויזיה את הכתובת:")
                        Text(model.address)
                            .font(.system(.title3, design: .monospaced).weight(.semibold))
                            .environment(\.layoutDirection, .leftToRight)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("דרך הדפדפן של הטלוויזיה")
                } footer: {
                    Text("עובד כמעט בכל טלוויזיה חכמה שיש לה דפדפן, וגם במחשב. ההשהיה קטנה יותר מאשר בשליחה ישירה לטלוויזיה.")
                }

                Section("טוב לדעת") {
                    Text("הסאונד עובר לטלוויזיה. כדי שלא יהיה כפול, מנמיכים את האייפון. בדפדפן של הטלוויזיה לוחצים על כפתור הסאונד.")
                    Text("בשליחה ישירה לטלוויזיה התמונה מגיעה באיחור של כמה שניות.")
                    Text("אפליקציות כמו נטפליקס מסתירות את התמונה בזמן שיקוף. זו הגבלה שלהן.")
                }
                .font(.subheadline)
            }
            .navigationTitle("שיקוף מסך")
        }
        .onAppear {
            model.refresh()
            model.search()
        }
        .onChange(of: scenePhase) { phase in
            if phase == .active { model.refresh() }
        }
        .alert("כתובת IP של הטלוויזיה", isPresented: $askIP) {
            TextField("192.168.1.20", text: $typedIP)
                .keyboardType(.decimalPad)
            Button("חפש") {
                let ip = typedIP.trimmingCharacters(in: .whitespaces)
                if NetUtil.parse(ip) != nil { model.search(extraHost: ip) }
            }
            Button("ביטול", role: .cancel) {}
        } message: {
            Text("את הכתובת מוצאים בהגדרות הרשת של הטלוויזיה.")
        }
    }

    private var targetLine: String {
        if let s = model.selected { return "אל \(s.name)" }
        if model.browserOnly { return "לדפדפן של הטלוויזיה" }
        return "אל הטלוויזיה שתימצא ברשת"
    }

    private func row(title: String, subtitle: String, icon: String, checked: Bool,
                     action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 24)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).foregroundStyle(.primary)
                    if !subtitle.isEmpty {
                        Text(subtitle).font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if checked {
                    Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.tint)
                }
            }
        }
    }
}

/// Apple's own broadcast button, kept invisible; our big button presses it.
struct BroadcastPicker: UIViewRepresentable {
    private static weak var view: RPSystemBroadcastPickerView?

    func makeUIView(context: Context) -> RPSystemBroadcastPickerView {
        let picker = RPSystemBroadcastPickerView(frame: CGRect(x: 0, y: 0, width: 44, height: 44))
        picker.preferredExtension = (Bundle.main.bundleIdentifier ?? "com.leivi.screenmirror") + ".Broadcast"
        picker.showsMicrophoneButton = false
        Self.view = picker
        return picker
    }

    func updateUIView(_ uiView: RPSystemBroadcastPickerView, context: Context) {}

    static func open() {
        guard let picker = view else { return }
        func press(_ v: UIView) -> Bool {
            if let button = v as? UIButton {
                button.sendActions(for: .touchUpInside)
                return true
            }
            for sub in v.subviews where press(sub) { return true }
            return false
        }
        _ = press(picker)
    }
}
