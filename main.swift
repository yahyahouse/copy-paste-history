import Cocoa
import SwiftUI
import Carbon.HIToolbox
import ServiceManagement
import CryptoKit
import ImageIO

// MARK: - Konfigurasi
let defaultMaxItems = 10                        // default total item (pin + biasa), bisa diubah dari menu
let historySizeOptions = [10, 20, 50, 100, 200] // pilihan di menu "History Size"
let minHistorySize = 2                          // minimal: 1 pin + 1 slot clip baru
let maxHistorySize = 1000                       // batas atas untuk ukuran custom
let defaultPinLimit = 7                         // default maksimal item yang di-pin, bisa diubah dari menu
let pinLimitOptions = [3, 5, 7, 10, 20]         // pilihan di menu "Pin Limit"
let maxPinLimit = 100                           // batas atas untuk pin custom
let maxTextBytes = 2 * 1024 * 1024              // teks lebih besar dari ini tidak disimpan
let hotKeyCode = UInt32(kVK_ANSI_V)             // tombol V
let hotKeyModifiers = UInt32(cmdKey | shiftKey) // Cmd + Shift
let panelSize = NSSize(width: 360, height: 440)

// MARK: - Bahasa: ikut bahasa macOS (Indonesia atau Inggris)
let isIndonesian = (Locale.preferredLanguages.first ?? "en").hasPrefix("id")
func L(_ en: String, _ id: String) -> String { isIndonesian ? id : en }

// MARK: - Model
struct Clip: Codable, Identifiable, Equatable {
    var id = UUID()
    var text: String
    var pinned = false
    var date = Date()
    var image: String? = nil      // nama file PNG di folder images (nil = teks)

    var isImage: Bool { image != nil }
}

let maxImageBytes = 60 * 1024 * 1024

@MainActor
final class Store: ObservableObject {
    @Published private(set) var items: [Clip] = []
    @Published private(set) var limit: Int
    @Published private(set) var pinLimit: Int     // selalu < limit, supaya clip baru selalu dapat tempat
    @Published var selected = 0
    @Published var keyboardMoves = 0
    private let url: URL
    let imagesDir: URL
    // Semua tulis/hapus file jalan berurutan di background supaya UI tidak tersendat
    private let io = DispatchQueue(label: "com.yahyawijaya.cliphistory.io", qos: .utility)
    private let thumbs = NSCache<NSString, NSImage>()
    private var sizes: [String: String] = [:]
    private var knownImages = Set<String>()   // gambar yang sedang dipakai items

    init() {
        let saved = UserDefaults.standard.integer(forKey: "maxItems")
        let lim = saved > 0 ? min(max(saved, minHistorySize), maxHistorySize) : defaultMaxItems
        let savedPins = UserDefaults.standard.integer(forKey: "maxPins")
        limit = lim
        pinLimit = min(savedPins > 0 ? savedPins : defaultPinLimit, maxPinLimit, lim - 1)
        thumbs.countLimit = 40

        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("ClipHistory", isDirectory: true)
        imagesDir = dir.appendingPathComponent("images", isDirectory: true)
        try? FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("history.json")

        if let data = try? Data(contentsOf: url) {
            if let clips = try? JSONDecoder().decode([Clip].self, from: data) {
                items = clips
            } else if let old = try? JSONDecoder().decode([String].self, from: data) {
                items = old.map { Clip(text: $0) } // format versi 1.0.x
            }
        }
        items.removeAll { $0.isImage && !FileManager.default.fileExists(atPath: imageURL($0.image!).path) }
        unpinExcess()
        trim()
        knownImages = Set(items.compactMap(\.image))

        // Bersihkan file gambar yatim sekali saat start
        let used = knownImages, imagesDir = imagesDir
        io.async {
            let files = (try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path)) ?? []
            for f in files where !used.contains(f) {
                try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(f))
            }
        }
    }

    // MARK: Jumlah riwayat & batas pin
    func apply(limit n: Int, pins p: Int) {
        limit = n
        pinLimit = min(p, n - 1)
        UserDefaults.standard.set(limit, forKey: "maxItems")
        UserDefaults.standard.set(pinLimit, forKey: "maxPins")
        unpinExcess()
        trim()
        selected = max(0, min(selected, items.count - 1))
        save()
    }

    // Ganti jumlah riwayat saja; batas pin ikut turun kalau tidak muat lagi
    func setLimit(_ n: Int) { apply(limit: n, pins: min(pinLimit, n - 1)) }

    // Dampak kalau limit jadi n dan batas pin jadi p: berapa pin dilepas, berapa clip terhapus
    func preview(limit n: Int, pins p: Int) -> (unpin: Int, lost: Int) {
        let keepPins = min(pinCount, p)
        let unpinned = items.count - keepPins
        return (pinCount - keepPins, max(0, unpinned - max(0, n - keepPins)))
    }

    // Pin di atas batas dilepas, mulai dari yang paling bawah (paling lama dipakai)
    private func unpinExcess() {
        var kept = 0
        for i in items.indices where items[i].pinned {
            kept += 1
            if kept > pinLimit { items[i].pinned = false }
        }
        pinnedFirst()
    }

    // Item yang di-pin selalu di atas; urutan di dalam tiap kelompok tetap
    private func pinnedFirst() {
        items = items.filter(\.pinned) + items.filter { !$0.pinned }
    }

    // Taruh clip di paling atas kelompoknya (pin atau biasa)
    private func place(_ clip: Clip) {
        items.insert(clip, at: clip.pinned ? 0 : pinCount)
    }

    // MARK: Tambah
    func add(_ s: String) {
        guard s.utf8.count <= maxTextBytes else { return }
        insert(Clip(text: s)) { !$0.isImage && $0.text == s }
    }

    // raw = PNG kalau isPNG, selain itu format apa pun yang dibaca ImageIO (TIFF, JPEG, HEIC, ...)
    func addImage(_ raw: Data, isPNG: Bool) {
        let dir = imagesDir
        io.async { [weak self] in
            guard let png = isPNG ? raw : Self.toPNG(raw), png.count <= maxImageBytes else { return }
            let name = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined() + ".png"
            let file = dir.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: file.path) {
                guard (try? png.write(to: file, options: .atomic)) != nil else { return }
            }
            let preview = CGImageSourceCreateWithData(png as CFData, nil).map(Self.preview)
            Task { @MainActor in
                self?.finishImage(name, png: png, preview: preview)
            }
        }
    }

    private func finishImage(_ name: String, png: Data, preview: (CGImage?, String)?) {
        if let (cg, info) = preview {
            sizes[name] = info
            if let cg { thumbs.setObject(NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height)), forKey: name as NSString) }
        }
        // File bisa saja sempat dihapus antrean io sebelum item ini masuk lagi, tulis ulang kalau hilang
        if !knownImages.contains(name) {
            let file = imageURL(name)
            io.async {
                if !FileManager.default.fileExists(atPath: file.path) { try? png.write(to: file, options: .atomic) }
            }
        }
        insert(Clip(text: "", image: name)) { $0.image == name }
    }

    nonisolated static func toPNG(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, "public.png" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, nil)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    // Thumbnail kecil (cukup untuk tinggi 90pt @2x) + teks ukuran "W×H"
    nonisolated static func preview(_ src: CGImageSource) -> (CGImage?, String) {
        var w = 0, h = 0
        if let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] {
            w = p[kCGImagePropertyPixelWidth] as? Int ?? 0
            h = p[kCGImagePropertyPixelHeight] as? Int ?? 0
        }
        let maxPx = (w >= h && h > 0) ? min(580, Int((180 * Double(w) / Double(h)).rounded(.up))) : 180
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPx, 64),
        ]
        return (CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary), w > 0 ? "\(w)×\(h)" : "")
    }

    func bump(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        var clip = items.remove(at: i)
        clip.date = Date()
        place(clip)
        save()
    }

    private func insert(_ new: Clip, matching same: (Clip) -> Bool) {
        var clip = new
        if let i = items.firstIndex(where: same) {
            clip = items.remove(at: i)
            clip.date = Date()
        }
        place(clip)
        trim()
        save()
    }

    // MARK: Gambar
    func imageURL(_ name: String) -> URL { imagesDir.appendingPathComponent(name) }

    func imageData(_ clip: Clip) -> Data? {
        guard let name = clip.image else { return nil }
        return try? Data(contentsOf: imageURL(name))
    }

    func thumbnail(_ name: String) -> NSImage? {
        if let t = thumbs.object(forKey: name as NSString) { return t }
        guard let src = CGImageSourceCreateWithURL(imageURL(name) as CFURL, nil) else { return nil }
        let (cg, info) = Self.preview(src)
        sizes[name] = info
        guard let cg else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbs.setObject(img, forKey: name as NSString)
        return img
    }

    func imageSize(_ name: String) -> String {
        if let s = sizes[name] { return s }
        _ = thumbnail(name)
        return sizes[name] ?? ""
    }

    // MARK: Edit
    // Ubah teks clip, posisi tetap. Kalau jadi sama dengan clip lain, keduanya digabung.
    @discardableResult
    func update(_ id: UUID, text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              text.utf8.count <= maxTextBytes,
              let i = items.firstIndex(where: { $0.id == id }), !items[i].isImage else { return false }
        guard items[i].text != text else { return true }
        items[i].text = text
        let pinnedDup = items.contains { $0.id != id && !$0.isImage && $0.text == text && $0.pinned }
        if pinnedDup { items[i].pinned = true }
        items.removeAll { $0.id != id && !$0.isImage && $0.text == text }
        if pinnedDup { pinnedFirst() }
        selected = max(0, min(selected, items.count - 1))
        save()
        return true
    }

    // MARK: Pin & hapus
    var pinCount: Int { items.reduce(0) { $0 + ($1.pinned ? 1 : 0) } }
    var canPinMore: Bool { pinCount < pinLimit }

    func togglePin(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        if !items[i].pinned && !canPinMore {
            NSSound.beep()
            return
        }
        var clip = items.remove(at: i)
        clip.pinned.toggle()
        place(clip)
        save()
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        selected = max(0, min(selected, items.count - 1))
        save()
    }

    func clearUnpinned() {
        items.removeAll { !$0.pinned }
        selected = 0
        save()
    }

    func move(_ delta: Int) {
        guard !items.isEmpty else { return }
        selected = max(0, min(items.count - 1, selected + delta))
        keyboardMoves += 1
    }

    // Sisa slot setelah pin dipakai item biasa, yang paling lama dibuang
    private func trim() {
        let slots = max(0, limit - pinCount)
        guard items.count - pinCount > slots else { return }
        var unpinned = 0
        items = items.filter { c in
            if c.pinned { return true }
            unpinned += 1
            return unpinned <= slots
        }
    }

    // Tunggu semua tulis file selesai (dipanggil sebelum app keluar)
    func flush() { io.sync {} }

    // Simpan JSON + hapus file gambar yang tidak dipakai lagi, di background
    private func save() {
        let snapshot = items, url = url, dir = imagesDir
        let used = Set(items.compactMap(\.image))
        let removed = knownImages.subtracting(used)
        knownImages = used
        for name in removed {
            thumbs.removeObject(forKey: name as NSString)
            sizes[name] = nil
        }
        io.async {
            if let data = try? JSONEncoder().encode(snapshot) {
                try? data.write(to: url, options: .atomic)
            }
            for name in removed {
                try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
            }
        }
    }
}

// MARK: - Tampilan
struct ClipboardView: View {
    @ObservedObject var store: Store
    let onPick: (Clip) -> Void
    let onCopy: (Clip) -> Void
    let onEdit: (Clip) -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Clipboard").font(.system(size: 13, weight: .semibold))
                Text("\(store.items.count)/\(store.limit)  ·  \(store.pinCount)/\(store.pinLimit) " + L("pinned", "pin"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .help(L("Change these limits from the menu bar icon → History Size / Pin Limit",
                            "Ubah batas dari ikon menu bar → Jumlah Riwayat / Batas Pin"))
                Spacer()
                Button(L("Clear all", "Hapus semua")) { store.clearUnpinned() }
                    .buttonStyle(.plain)
                    .font(.system(size: 12))
                    .foregroundColor(.accentColor)
                    .disabled(store.items.allSatisfy(\.pinned))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            if store.items.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text(L("No history yet", "Belum ada riwayat"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                let canPinMore = store.canPinMore
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(Array(store.items.enumerated()), id: \.element.id) { i, clip in
                                ClipRow(
                                    clip: clip,
                                    selected: i == store.selected,
                                    canPin: clip.pinned || canPinMore,
                                    pinLimit: store.pinLimit,
                                    thumbnail: clip.image.flatMap { store.thumbnail($0) },
                                    imageInfo: clip.image.map { store.imageSize($0) } ?? "",
                                    onPin: { store.togglePin(clip.id) },
                                    onPaste: { onPick(clip) },
                                    onCopy: { onCopy(clip) },
                                    onEdit: { onEdit(clip) },
                                    onDelete: { store.remove(clip.id) }
                                )
                                .id(clip.id)
                                .onTapGesture { onPick(clip) }
                                .onHover { if $0 { store.selected = i } }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: store.keyboardMoves) { _ in
                        guard store.items.indices.contains(store.selected) else { return }
                        withAnimation(.easeOut(duration: 0.1)) {
                            proxy.scrollTo(store.items[store.selected].id)
                        }
                    }
                }
            }

            Divider()

            Text(L("↑↓ select  ·  Enter paste  ·  E edit  ·  Del delete  ·  Esc close", "↑↓ pilih  ·  Enter paste  ·  E edit  ·  Del hapus  ·  Esc tutup"))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(.vertical, 6)
        }
        .frame(width: panelSize.width, height: panelSize.height)
    }
}

struct ClipRow: View {
    let clip: Clip
    let selected: Bool
    let canPin: Bool
    let pinLimit: Int
    let thumbnail: NSImage?
    let imageInfo: String
    let onPin: () -> Void
    let onPaste: () -> Void
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    @State private var hover = false

    var body: some View {
        let showActions = hover || selected
        HStack(alignment: .top, spacing: 6) {
            Group {
                if clip.isImage {
                    VStack(alignment: .leading, spacing: 4) {
                        if let thumbnail {
                            Image(nsImage: thumbnail)
                                .resizable()
                                .scaledToFit()
                                .frame(maxHeight: 90, alignment: .leading)
                                .clipShape(RoundedRectangle(cornerRadius: 4))
                        }
                        Text(L("Image", "Gambar") + (imageInfo.isEmpty ? "" : "  ·  \(imageInfo)"))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                } else {
                    // Potong dulu baru trim, supaya teks besar tidak diproses penuh tiap render
                    Text(String(clip.text.prefix(600)).trimmingCharacters(in: .whitespacesAndNewlines))
                        .font(.system(size: 12))
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 0) {
                IconButton(name: clip.pinned ? "pin.fill" : "pin",
                           help: clip.pinned ? L("Unpin", "Lepas pin") : (canPin ? L("Pin", "Pin") : L("Max \(pinLimit) pins", "Maksimal \(pinLimit) pin")),
                           action: onPin)
                    .opacity(clip.pinned ? 1 : (showActions ? (canPin ? 1 : 0.3) : 0))
                    .disabled(!canPin)
                if !clip.isImage {
                    IconButton(name: "pencil", help: L("Edit", "Edit"), action: onEdit)
                        .opacity(showActions ? 1 : 0)
                        .disabled(!showActions)
                }
                IconButton(name: "trash", help: L("Delete", "Hapus"), action: onDelete)
                    .opacity(showActions ? 1 : 0)
                    .disabled(!showActions)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.accentColor.opacity(0.18) : Color.primary.opacity(0.05))
        )
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        .contextMenu {
            Button(L("Paste", "Paste"), action: onPaste)
            Button(L("Copy Only", "Copy Saja"), action: onCopy)
            if !clip.isImage {
                Button(L("Edit…", "Edit…"), action: onEdit)
            }
            Divider()
            Button(clip.pinned ? L("Unpin", "Lepas Pin") : L("Pin", "Pin"), action: onPin)
                .disabled(!canPin)
            Button(L("Delete", "Hapus"), action: onDelete)
        }
    }
}

struct IconButton: View {
    let name: String
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11))
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .help(help)
    }
}

// MARK: - Jendela bantu (editor & ukuran riwayat)
// Saat ditutup, fokus dikembalikan ke app yang tadi aktif supaya paste berikutnya masuk ke sana
@MainActor
class AuxWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    private let previousApp: NSRunningApplication?
    var onClose: (() -> Void)?

    init(title: String, size: NSSize, resizable: Bool) {
        let front = NSWorkspace.shared.frontmostApplication
        previousApp = front == NSRunningApplication.current ? nil : front
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: resizable ? [.titled, .closable, .resizable] : [.titled, .closable],
                          backing: .buffered, defer: false)
        window.title = title
        window.isReleasedWhenClosed = false
        window.level = .floating
        super.init()
        window.delegate = self
    }

    func setContent<V: View>(_ view: V, size: NSSize) {
        window.contentViewController = NSHostingController(rootView: view)
        window.setContentSize(size)
    }

    func show() {
        if !window.isVisible { window.center() }
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        previousApp?.activate(options: [])
        // Jalankan setelah event ini selesai, supaya objek ini tidak dilepas di tengah delegate call
        let done = onClose
        onClose = nil
        DispatchQueue.main.async { done?() }
    }
}

final class EditModel: ObservableObject {
    @Published var text: String
    let original: String
    init(_ text: String) { self.text = text; original = text }
    var dirty: Bool { text != original }
}

struct EditView: View {
    @ObservedObject var model: EditModel
    let onSave: (_ paste: Bool) -> Void
    let onCancel: () -> Void
    @FocusState private var focused: Bool

    var body: some View {
        let empty = model.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let tooBig = model.text.utf8.count > maxTextBytes
        VStack(alignment: .leading, spacing: 10) {
            TextEditor(text: $model.text)
                .font(.system(size: 13))
                .focused($focused)
                .padding(4)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.3)))

            HStack(spacing: 8) {
                Group {
                    if tooBig {
                        Text(L("Text too large (max 2 MB)", "Teks terlalu besar (maks 2 MB)")).foregroundStyle(.red)
                    } else if empty {
                        Text(L("Text can't be empty", "Teks tidak boleh kosong")).foregroundStyle(.orange)
                    } else {
                        Text(L("\(model.text.count) characters", "\(model.text.count) karakter")
                             + (model.dirty ? L("  ·  edited", "  ·  diubah") : ""))
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11))
                Spacer()
                Button(L("Cancel", "Batal"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(L("Save", "Simpan")) { onSave(false) }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(empty || tooBig)
                Button(L("Save & Paste", "Simpan & Paste")) { onSave(true) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(empty || tooBig)
            }

            Text(L("⌘S save  ·  ⌘↩ save & paste  ·  Esc cancel", "⌘S simpan  ·  ⌘↩ simpan & paste  ·  Esc batal"))
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(minWidth: 460, minHeight: 260)
        .onAppear { DispatchQueue.main.async { focused = true } }
    }
}

@MainActor
final class EditorWindow: AuxWindow {
    let model: EditModel
    private var saved = false
    var pasteAfterClose = false

    init(text: String, commit: @escaping (String) -> Bool) {
        model = EditModel(text)
        super.init(title: L("Edit Clip", "Edit Clip"), size: NSSize(width: 520, height: 340), resizable: true)
        setContent(EditView(model: model,
            onSave: { [weak self] paste in
                guard let self else { return }
                guard commit(self.model.text) else { NSSound.beep(); return }
                self.saved = true
                self.pasteAfterClose = paste
                self.window.close()
            },
            onCancel: { [weak self] in self?.window.performClose(nil) }),
            size: NSSize(width: 520, height: 340))
    }

    // Tanya dulu kalau ada perubahan yang belum disimpan
    @objc func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !saved, model.dirty else { return true }
        let a = NSAlert()
        a.messageText = L("Discard changes?", "Buang perubahan?")
        a.informativeText = L("Your edits to this clip haven't been saved.", "Perubahan pada clip ini belum disimpan.")
        a.addButton(withTitle: L("Discard", "Buang"))
        a.addButton(withTitle: L("Keep Editing", "Lanjut Edit"))
        return a.runModal() == .alertFirstButtonReturn
    }
}

struct NumberRow: View {
    let title: String
    @Binding var value: String
    let range: ClosedRange<Int>
    let presets: [Int]
    let unit: String

    var body: some View {
        let current = Int(value.trimmingCharacters(in: .whitespaces))
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 13, weight: .semibold))
            HStack(spacing: 6) {
                TextField("", text: $value)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 80)
                Stepper("", value: Binding(get: { current ?? range.lowerBound },
                                           set: { value = "\(min(max($0, range.lowerBound), range.upperBound))" }),
                        in: range)
                    .labelsHidden()
                Text("\(unit) (\(range.lowerBound)–\(range.upperBound))")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 6) {
                ForEach(presets, id: \.self) { p in
                    Button("\(p)") { value = "\(p)" }
                        .buttonStyle(.bordered)
                        .tint(current == p ? .accentColor : nil)
                }
            }
        }
    }
}

struct LimitsView: View {
    @ObservedObject var store: Store
    @State var size: String
    @State var pins: String
    let onSave: (Int, Int) -> Void
    let onCancel: () -> Void

    private func parse(_ s: String, _ r: ClosedRange<Int>) -> Int? {
        Int(s.trimmingCharacters(in: .whitespaces)).flatMap { r.contains($0) ? $0 : nil }
    }

    var body: some View {
        let n = parse(size, minHistorySize...maxHistorySize)
        let p = parse(pins, 1...maxPinLimit)
        let valid = n != nil && p != nil && p! < n!
        let effect = valid ? store.preview(limit: n!, pins: p!) : (unpin: 0, lost: 0)

        VStack(alignment: .leading, spacing: 14) {
            NumberRow(title: L("Clips to keep", "Jumlah clip yang disimpan"), value: $size,
                      range: minHistorySize...maxHistorySize, presets: historySizeOptions, unit: L("clips", "clip"))
            NumberRow(title: L("Maximum pinned clips", "Maksimal clip yang di-pin"), value: $pins,
                      range: 1...maxPinLimit, presets: pinLimitOptions, unit: L("pins", "pin"))

            VStack(alignment: .leading, spacing: 4) {
                if n == nil {
                    Label(L("Clips to keep: enter a number from \(minHistorySize) to \(maxHistorySize)",
                            "Jumlah clip: masukkan angka \(minHistorySize) sampai \(maxHistorySize)"),
                          systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                if p == nil {
                    Label(L("Pins: enter a number from 1 to \(maxPinLimit)", "Pin: masukkan angka 1 sampai \(maxPinLimit)"),
                          systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                if let n, let p, p >= n {
                    Label(L("Pins must be fewer than clips to keep, so new copies still have room.",
                            "Jumlah pin harus lebih kecil dari jumlah clip, supaya clip baru tetap dapat tempat."),
                          systemImage: "exclamationmark.circle").foregroundStyle(.red)
                }
                if valid {
                    if effect.unpin > 0 {
                        Label(L("The \(effect.unpin) lowest pinned clips will be unpinned.",
                                "\(effect.unpin) pin paling bawah akan dilepas."),
                              systemImage: "pin.slash").foregroundStyle(.orange)
                    }
                    if effect.lost > 0 {
                        Label(L("The \(effect.lost) oldest unpinned clips will be deleted.",
                                "\(effect.lost) clip terlama yang tidak di-pin akan dihapus."),
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                    if effect.unpin == 0 && effect.lost == 0 {
                        Text(L("Now: \(store.items.count) clips, \(store.pinCount) pinned. Pinned clips are always kept.",
                               "Sekarang: \(store.items.count) clip, \(store.pinCount) di-pin. Clip yang di-pin selalu disimpan."))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .font(.system(size: 11))
            .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button(L("Cancel", "Batal"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(effect.lost > 0 ? L("Save & Delete \(effect.lost)", "Simpan & Hapus \(effect.lost)") : L("Save", "Simpan")) {
                    if valid { onSave(n!, p!) }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!valid)
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}

// MARK: - Auto-update dari GitHub Releases
struct GHRelease: Decodable {
    struct Asset: Decodable { let name: String; let browser_download_url: String }
    let tag_name: String
    let assets: [Asset]
}

@MainActor
final class Updater {
    static let repo = "yahyahouse/copy-paste-history"
    private(set) var status = ""
    private var busy = false

    var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    func check(manual: Bool) {
        guard !busy else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Self.repo)/releases/latest")!)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                let (data, _) = try await URLSession.shared.data(for: req)
                let rel = try JSONDecoder().decode(GHRelease.self, from: data)
                let latest = rel.tag_name.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))

                guard Self.isNewer(latest, than: currentVersion),
                      let asset = rel.assets.first(where: { $0.name.hasSuffix(".dmg") }),
                      let url = URL(string: asset.browser_download_url) else {
                    status = L("Up to date", "Sudah versi terbaru")
                    if manual { Self.alert(L("Clip History is up to date (v\(currentVersion)).", "Clip History sudah versi terbaru (v\(currentVersion)).")) }
                    return
                }

                let appPath = Bundle.main.bundlePath
                if appPath.contains("/AppTranslocation/") || appPath.hasPrefix("/Volumes/") {
                    status = L("Move the app to Applications to update", "Pindahkan app ke Applications untuk update")
                    if manual { Self.alert(L("Move Clip History to the Applications folder so it can update itself.", "Pindahkan Clip History ke folder Applications dulu supaya bisa update otomatis.")) }
                    return
                }

                status = L("Downloading v\(latest)…", "Mengunduh v\(latest)…")
                let (tmp, _) = try await URLSession.shared.download(from: url)
                let target = URL(fileURLWithPath: appPath)
                try await Task.detached { try Self.install(dmgAt: tmp, replacing: target) }.value
                Self.relaunch(target)
            } catch {
                status = L("Update failed", "Gagal update")
                if manual { Self.alert(L("Couldn't check for updates: ", "Gagal cek update: ") + error.localizedDescription) }
            }
        }
    }

    nonisolated static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }
        let y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0
            let q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    nonisolated static func install(dmgAt tmp: URL, replacing target: URL) throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("ClipHistoryUpdate-\(UUID().uuidString)")
        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: work) }

        let dmg = work.appendingPathComponent("update.dmg")
        try fm.moveItem(at: tmp, to: dmg)

        let mount = work.appendingPathComponent("mnt")
        try run("/usr/bin/hdiutil", ["attach", dmg.path, "-nobrowse", "-quiet", "-mountpoint", mount.path])
        defer { try? run("/usr/bin/hdiutil", ["detach", mount.path, "-quiet", "-force"]) }

        let staged = work.appendingPathComponent("ClipHistory.app")
        try run("/usr/bin/ditto", [mount.appendingPathComponent("ClipHistory.app").path, staged.path])
        _ = try fm.replaceItemAt(target, withItemAt: staged)
    }

    nonisolated static func run(_ path: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        try p.run()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            throw NSError(domain: "ClipHistory", code: Int(p.terminationStatus),
                          userInfo: [NSLocalizedDescriptionKey: "\(path) " + L("failed", "gagal") + " (\(p.terminationStatus))"])
        }
    }

    static func relaunch(_ app: URL) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; open \"$0\"", app.path]
        try? p.run()
        NSApp.terminate(nil)
    }

    static func alert(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Clip History"
        a.informativeText = text
        a.runModal()
    }
}

// MARK: - Panel
final class ClipPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// Buat TIFF dari PNG hanya saat diminta app tujuan paste
final class LazyTIFF: NSObject, NSPasteboardItemDataProvider {
    let png: Data
    init(png: Data) { self.png = png }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let tiff = NSBitmapImageRep(data: png)?.tiffRepresentation else { return }
        item.setData(tiff, forType: .tiff)
    }

    func pasteboardFinishedWithDataProvider(_ pasteboard: NSPasteboard) {}
}

// MARK: - App
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let store = Store()
    let updater = Updater()
    var statusItem: NSStatusItem!
    var panel: ClipPanel!
    var lastChange = NSPasteboard.general.changeCount
    var hotKeyRef: EventHotKeyRef?
    var keyMonitor: Any?
    var clickMonitor: Any?
    var tiffProvider: LazyTIFF?
    var editor: EditorWindow?
    var sizeWindow: AuxWindow?

    func applicationWillTerminate(_ notification: Notification) { store.flush() }

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "doc.on.clipboard",
                                           accessibilityDescription: "Clip History")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        buildMainMenu()
        buildPanel()

        let timer = Timer.scheduledTimer(timeInterval: 0.5, target: self,
                                         selector: #selector(poll), userInfo: nil, repeats: true)
        timer.tolerance = 0.2

        registerHotKey()

        // Cek update 10 detik setelah buka, lalu tiap 6 jam
        perform(#selector(autoUpdate), with: nil, afterDelay: 10)
        Timer.scheduledTimer(timeInterval: 6 * 3600, target: self,
                             selector: #selector(autoUpdate), userInfo: nil, repeats: true)
    }

    @objc func autoUpdate() {
        guard !panel.isVisible else { return }
        updater.check(manual: false)
    }

    @objc func manualUpdate() { updater.check(manual: true) }

    // MARK: Clipboard watcher
    @objc func poll() {
        let pb = NSPasteboard.general
        guard pb.changeCount != lastChange else { return }
        lastChange = pb.changeCount

        // Abaikan data sensitif dari password manager
        let types = pb.types?.map(\.rawValue) ?? []
        if types.contains("org.nspasteboard.ConcealedType") ||
           types.contains("org.nspasteboard.TransientType") { return }

        // Teks didahulukan (copy file di Finder juga berisi ikon, jangan disimpan sebagai gambar)
        if let s = pb.string(forType: .string),
           !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            store.add(s)
            return
        }

        // Gambar: screenshot ke clipboard, copy image dari browser, dll.
        // Data diambil di sini, konversi ke PNG + simpan jalan di background
        if let png = pb.data(forType: .png) {
            store.addImage(png, isPNG: true)
        } else if let tiff = pb.data(forType: .tiff) {
            // Screenshot macOS sering berupa TIFF tanpa kompresi, bisa puluhan MB di layar besar
            if tiff.count <= 300 * 1024 * 1024 { store.addImage(tiff, isPNG: false) }
        } else if pb.canReadObject(forClasses: [NSImage.self], options: nil),
                  let tiff = NSImage(pasteboard: pb)?.tiffRepresentation {
            // Format lain (JPEG, HEIC, PDF, dll.) lewat NSImage
            store.addImage(tiff, isPNG: false)
        }
    }

    // MARK: Panel
    func buildPanel() {
        panel = ClipPanel(contentRect: NSRect(origin: .zero, size: panelSize),
                          styleMask: [.borderless, .nonactivatingPanel],
                          backing: .buffered, defer: true)
        panel.level = .popUpMenu
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self

        let effect = NSVisualEffectView(frame: NSRect(origin: .zero, size: panelSize))
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true

        let host = NSHostingView(rootView: ClipboardView(store: store,
            onPick: { [weak self] clip in self?.pick(clip) },
            onCopy: { [weak self] clip in self?.copyOnly(clip) },
            onEdit: { [weak self] clip in self?.edit(clip) }))
        host.frame = effect.bounds
        host.autoresizingMask = [.width, .height]
        effect.addSubview(host)
        panel.contentView = effect
    }

    @objc func showPanel() {
        if panel.isVisible { hidePanel(); return }
        store.selected = 0

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? .zero
        let x = min(max(mouse.x, vf.minX + 8), vf.maxX - panelSize.width - 8)
        let y = min(max(mouse.y - panelSize.height, vf.minY + 8), vf.maxY - panelSize.height - 8)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
        panel.makeKeyAndOrderFront(nil)

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self, self.panel.isVisible else { return e }
                return self.handleKey(e) ? nil : e
            }
        }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.hidePanel() }
        }
    }

    func hidePanel() {
        panel.orderOut(nil)
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
    }

    func windowDidResignKey(_ notification: Notification) { hidePanel() }

    func handleKey(_ e: NSEvent) -> Bool {
        switch Int(e.keyCode) {
        case kVK_Escape:
            hidePanel()
        case kVK_DownArrow:
            store.move(1)
        case kVK_UpArrow:
            store.move(-1)
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if store.items.indices.contains(store.selected) { pick(store.items[store.selected]) }
        case kVK_Delete, kVK_ForwardDelete:
            if store.items.indices.contains(store.selected) { store.remove(store.items[store.selected].id) }
        case kVK_ANSI_E where e.modifierFlags.intersection([.command, .control, .option]).isEmpty:
            guard store.items.indices.contains(store.selected) else { return true }
            let clip = store.items[store.selected]
            if clip.isImage { NSSound.beep() } else { edit(clip) }
        default:
            if let ch = e.charactersIgnoringModifiers, let n = Int(ch), (1...9).contains(n),
               store.items.indices.contains(n - 1) {
                pick(store.items[n - 1])
            } else {
                return false
            }
        }
        return true
    }

    @discardableResult
    func writeToPasteboard(_ clip: Clip) -> Bool {
        let pb = NSPasteboard.general
        if clip.isImage {
            guard let png = store.imageData(clip) else { NSSound.beep(); return false }
            pb.clearContents()
            // PNG langsung, TIFF baru dibuat kalau app tujuan memintanya
            let item = NSPasteboardItem()
            item.setData(png, forType: .png)
            let provider = LazyTIFF(png: png)
            item.setDataProvider(provider, forTypes: [.tiff])
            tiffProvider = provider
            pb.writeObjects([item])
        } else {
            pb.clearContents()
            pb.setString(clip.text, forType: .string)
        }
        lastChange = pb.changeCount
        store.bump(clip.id)
        return true
    }

    func pick(_ clip: Clip, pasteDelay: TimeInterval = 0.1) {
        guard writeToPasteboard(clip) else { return }
        hidePanel()

        if AXIsProcessTrusted() {
            perform(#selector(pasteToFrontApp), with: nil, afterDelay: pasteDelay)
        } else {
            requestAccessibility()
        }
    }

    // Salin ke clipboard tanpa paste otomatis
    func copyOnly(_ clip: Clip) {
        if writeToPasteboard(clip) { hidePanel() }
    }

    // MARK: Edit clip
    func edit(_ clip: Clip) {
        guard !clip.isImage else { return }
        hidePanel()
        // Editor lain masih terbuka: tutup dulu (tanya kalau belum disimpan)
        if let old = editor, old.window.isVisible {
            old.window.performClose(nil)
            if old.window.isVisible { old.show(); return }
        }

        let id = clip.id
        let e = EditorWindow(text: clip.text) { [weak self] text in
            self?.store.update(id, text: text) ?? false
        }
        e.onClose = { [weak self, weak e] in
            guard let self, let e else { return }
            if self.editor === e { self.editor = nil }
            if e.pasteAfterClose, let c = self.store.items.first(where: { $0.id == id }) {
                // Tunggu app sebelumnya aktif lagi baru paste
                self.pick(c, pasteDelay: 0.3)
            }
        }
        editor = e
        e.show()
    }

    // App accessory tidak punya menu, padahal Cmd+C/V/X/A/Z di editor butuh menu Edit
    func buildMainMenu() {
        let main = NSMenu()
        let editItem = NSMenuItem()
        let m = NSMenu(title: "Edit")
        m.addItem(withTitle: L("Undo", "Urungkan"), action: Selector(("undo:")), keyEquivalent: "z")
        let redo = m.addItem(withTitle: L("Redo", "Ulangi"), action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        m.addItem(.separator())
        m.addItem(withTitle: L("Cut", "Potong"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        m.addItem(withTitle: L("Copy", "Salin"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        m.addItem(withTitle: L("Paste", "Tempel"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        m.addItem(withTitle: L("Select All", "Pilih Semua"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        m.addItem(withTitle: L("Close", "Tutup"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        editItem.submenu = m
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: Paste otomatis (Cmd+V ke aplikasi aktif)
    @objc func pasteToFrontApp() {
        let src = CGEventSource(stateID: .combinedSessionState)
        let v = CGKeyCode(kVK_ANSI_V)
        let down = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: v, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }

    @objc func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    // MARK: Menu bar
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let open = NSMenuItem(title: L("Open Clipboard", "Buka Clipboard"), action: #selector(showPanel), keyEquivalent: "v")
        open.keyEquivalentModifierMask = [.command, .shift]
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())

        if !AXIsProcessTrusted() {
            let ax = NSMenuItem(title: L("Enable Auto-Paste…", "Aktifkan Auto-Paste…"), action: #selector(requestAccessibility), keyEquivalent: "")
            ax.target = self
            menu.addItem(ax)
        }

        let login = NSMenuItem(title: L("Open at Login", "Buka saat Login"), action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let size = NSMenuItem(title: L("History Size", "Jumlah Riwayat") + " (\(store.limit))", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for n in historySizeOptions {
            let it = NSMenuItem(title: L("\(n) items", "\(n) item"), action: #selector(setHistorySize(_:)), keyEquivalent: "")
            it.target = self
            it.tag = n
            it.state = n == store.limit ? .on : .off
            sizeMenu.addItem(it)
        }
        sizeMenu.addItem(.separator())
        let isCustom = !historySizeOptions.contains(store.limit)
        let custom = NSMenuItem(title: L("Custom", "Kustom") + (isCustom ? " (\(store.limit))" : "") + "…",
                                action: #selector(customHistorySize), keyEquivalent: "")
        custom.target = self
        custom.state = isCustom ? .on : .off
        sizeMenu.addItem(custom)
        size.submenu = sizeMenu
        menu.addItem(size)

        let pin = NSMenuItem(title: L("Pin Limit", "Batas Pin") + " (\(store.pinLimit))", action: nil, keyEquivalent: "")
        let pinMenu = NSMenu()
        pinMenu.autoenablesItems = false
        for p in pinLimitOptions {
            let it = NSMenuItem(title: L("\(p) pins", "\(p) pin"), action: #selector(setPinLimit(_:)), keyEquivalent: "")
            it.target = self
            it.tag = p
            it.state = p == store.pinLimit ? .on : .off
            it.isEnabled = p < store.limit   // harus lebih kecil dari jumlah riwayat
            if !it.isEnabled { it.toolTip = L("Must be fewer than the history size", "Harus lebih kecil dari jumlah riwayat") }
            pinMenu.addItem(it)
        }
        pinMenu.addItem(.separator())
        let pinCustom = !pinLimitOptions.contains(store.pinLimit)
        let pc = NSMenuItem(title: L("Custom", "Kustom") + (pinCustom ? " (\(store.pinLimit))" : "") + "…",
                            action: #selector(customHistorySize), keyEquivalent: "")
        pc.target = self
        pc.state = pinCustom ? .on : .off
        pinMenu.addItem(pc)
        pin.submenu = pinMenu
        menu.addItem(pin)

        let clear = NSMenuItem(title: L("Clear All (except pinned)", "Hapus Semua (kecuali pin)"), action: #selector(clearAll), keyEquivalent: "")
        clear.target = self
        menu.addItem(clear)

        menu.addItem(.separator())

        let version = NSMenuItem(title: L("Version", "Versi") + " \(updater.currentVersion)", action: nil, keyEquivalent: "")
        version.isEnabled = false
        menu.addItem(version)

        if !updater.status.isEmpty {
            let st = NSMenuItem(title: updater.status, action: nil, keyEquivalent: "")
            st.isEnabled = false
            menu.addItem(st)
        }

        let upd = NSMenuItem(title: L("Check for Updates", "Cek Update"), action: #selector(manualUpdate), keyEquivalent: "")
        upd.target = self
        menu.addItem(upd)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: L("Quit", "Keluar"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
    }

    @objc func clearAll() { store.clearUnpinned() }

    @objc func setHistorySize(_ sender: NSMenuItem) { applyHistorySize(sender.tag) }

    @objc func setPinLimit(_ sender: NSMenuItem) {
        let p = sender.tag
        guard p != store.pinLimit, p < store.limit else { return }
        guard confirmLimits(limit: store.limit, pins: p) else { return }
        store.apply(limit: store.limit, pins: p)
    }

    // Jendela kustom: jumlah riwayat + batas pin sekaligus
    @objc func customHistorySize() {
        if let w = sizeWindow { w.show(); return }
        let w = AuxWindow(title: L("History Limits", "Batas Riwayat"), size: NSSize(width: 380, height: 330), resizable: false)
        w.setContent(LimitsView(store: store, size: "\(store.limit)", pins: "\(store.pinLimit)",
            onSave: { [weak self, weak w] n, p in
                self?.store.apply(limit: n, pins: p)
                w?.window.close()
            },
            onCancel: { [weak w] in w?.window.close() }),
            size: NSSize(width: 380, height: 330))
        w.onClose = { [weak self] in self?.sizeWindow = nil }
        sizeWindow = w
        w.show()
    }

    func applyHistorySize(_ n: Int) {
        guard n != store.limit else { return }
        guard confirmLimits(limit: n, pins: min(store.pinLimit, n - 1)) else { return }
        store.setLimit(n)
    }

    // Konfirmasi kalau ada pin dilepas atau clip terhapus
    func confirmLimits(limit n: Int, pins p: Int) -> Bool {
        let (unpin, lost) = store.preview(limit: n, pins: p)
        var lines: [String] = []
        if p < store.pinLimit && n != store.limit {   // jumlah riwayat turun sampai batas pin ikut turun
            lines.append(L("Pin limit becomes \(p).", "Batas pin jadi \(p)."))
        }
        if unpin > 0 { lines.append(L("The \(unpin) lowest pinned clips will be unpinned.", "\(unpin) pin paling bawah akan dilepas.")) }
        if lost > 0 { lines.append(L("The \(lost) oldest unpinned clips will be deleted.", "\(lost) clip terlama yang tidak di-pin akan dihapus.")) }
        guard unpin > 0 || lost > 0 else { return true }

        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = L("Keep \(n) clips, max \(p) pinned?", "Simpan \(n) clip, maksimal \(p) pin?")
        a.informativeText = lines.joined(separator: "\n")
        a.addButton(withTitle: lost > 0 ? L("Delete", "Hapus") : L("Continue", "Lanjut"))
        a.addButton(withTitle: L("Cancel", "Batal"))
        return a.runModal() == .alertFirstButtonReturn
    }

    @objc func toggleLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSSound.beep()
        }
    }

    // MARK: Hotkey global
    func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            // Carbon hotkey handler selalu jalan di main thread
            MainActor.assumeIsolated {
                Unmanaged<AppDelegate>.fromOpaque(userData).takeUnretainedValue().showPanel()
            }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)

        let id = EventHotKeyID(signature: OSType(0x434C4950), id: 1) // "CLIP"
        RegisterEventHotKey(hotKeyCode, hotKeyModifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
    }
}

// MARK: - Entry point
MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
