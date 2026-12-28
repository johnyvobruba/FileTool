import Foundation
import AppKit

/// Koš uživatele (~/.Trash). Obsah jde číst jen s Plným přístupem k disku.
enum UserTrash {
    nonisolated static var url: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash", isDirectory: true) }

    /// Je složka (nebo soubor) v Koši?
    nonisolated static func isInside(_ u: URL) -> Bool {
        let p = u.standardizedFileURL.path, t = url.standardizedFileURL.path
        return p == t || p.hasPrefix(t + "/")
    }

    /// Položky v Koši (bez .DS_Store); nil = nejde číst (chybí Plný přístup k disku).
    nonisolated static func items() -> [URL]? {
        guard let list = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil, options: []) else { return nil }
        return list.filter { $0.lastPathComponent != ".DS_Store" }
    }

    /// Vysypání: s přístupem smaže položky přímo, jinak požádá Finder (macOS se zeptá na povolení ovládat Finder).
    nonisolated static func empty(cancel: Box<Bool>, progress: Box<(done: Int64, current: String)>) -> [String] {
        if let list = items() {
            var errs: [String] = [], gone: [URL] = []
            defer { CleanFS.postRemoved(gone) }
            for u in list {
                if cancel.value { break }
                do { try FileManager.default.removeItem(at: u); gone.append(u) }
                catch let err { errs.append("\(u.lastPathComponent): \(err.localizedDescription)") }
                progress.value = (progress.value.done + 1, u.lastPathComponent)
            }
            return errs
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        p.arguments = ["-e", "tell application \"Finder\" to empty trash"]
        let pipe = Pipe(); p.standardError = pipe; p.standardOutput = Pipe()
        do { try p.run() } catch let err { return [err.localizedDescription] }
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            return ["Finder Koš nevysypal: " + msg.trimmingCharacters(in: .whitespacesAndNewlines)]
        }
        return []
    }
}

extension Commander {
    /// Otevře Koš v aktivním (nebo druhém) panelu; bez Plného přístupu k disku nabídne nastavení nebo Finder.
    func openTrash(inOther: Bool = false) {
        guard UserTrash.items() != nil else {
            let a = NSAlert()
            a.messageText = "Koš vyžaduje Plný přístup k disku"
            a.informativeText = "macOS dovolí aplikacím číst Koš jen s Plným přístupem k disku. Bez něj ho můžeš otevřít ve Finderu nebo vysypat přes Finder."
            a.addButton(withTitle: "Nastavit přístup…"); a.addButton(withTitle: "Otevřít ve Finderu"); a.addButton(withTitle: "Zrušit")
            switch a.runModal() {
            case .alertFirstButtonReturn: Permissions.guide()
            case .alertSecondButtonReturn: NSWorkspace.shared.open(UserTrash.url)
            default: break
            }
            return
        }
        (inOther ? other.tab : tab).go(UserTrash.url)
        if !inOther { focus(activeSide) }
    }

    /// Vysypat Koš (po potvrzení; trvalé smazání).
    func emptyTrash() {
        let count = UserTrash.items()?.count
        if count == 0 { alert("Koš je prázdný", ""); return }
        let a = NSAlert()
        a.alertStyle = .critical
        a.messageText = "Vysypat Koš?"
        a.informativeText = (count.map { "\($0) \($0 == 1 ? "položka se" : $0 < 5 ? "položky se" : "položek se") trvale smaže." } ?? "Obsah Koše se trvale smaže.")
            + " Nelze vrátit."
        a.addButton(withTitle: "Vysypat"); a.addButton(withTitle: "Zrušit")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        let op = FileOperation(kind: .delete, title: "Vysypání Koše")
        op.total = Int64(count ?? 0)
        start(op)
        let cancel = op.cancel, progress = op.progress
        Task.detached(priority: .userInitiated) {
            let errs = UserTrash.empty(cancel: cancel, progress: progress)
            await MainActor.run { [errs] in self.finish(op, errs) }
        }
    }

    /// Soubory puštěné na Koš v bočním panelu → do Koše.
    func moveToTrash(_ urls: [URL]) {
        let list = urls.filter { !UserTrash.isInside($0) && $0.path != "/" }
        guard !list.isEmpty else { return }
        if FTSettings.shared.confirmDelete {
            guard confirm("Přesunout do Koše \(list.count == 1 ? "„\(list[0].lastPathComponent)“" : "\(list.count) položek")?") else { return }
        }
        let op = FileOperation(kind: .delete, title: "Do Koše: \(list.count) položek")
        op.total = Int64(list.count)
        start(op)
        let cancel = op.cancel, progress = op.progress
        Task.detached(priority: .userInitiated) {
            let errs = FileOps.delete(list, trash: true, cancel: cancel, progress: progress)
            await MainActor.run { [errs] in self.finish(op, errs) }
        }
    }
}
