import Foundation
import AppKit
import Darwin

/// Vláknově bezpečná hodnota (sdílená mezi kopírovacím vláknem a UI).
final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var v: T
    init(_ v: T) { self.v = v }
    var value: T {
        get { lock.lock(); defer { lock.unlock() }; return v }
        set { lock.lock(); v = newValue; lock.unlock() }
    }
}

/// Běžící operace (kopírování, přesun, mazání) – průběh pro lištu dole.
@MainActor
final class FileOperation: ObservableObject, Identifiable {
    enum Kind { case copy, move, delete }
    let id = UUID()
    let kind: Kind
    let title: String
    @Published var done: Int64 = 0
    @Published var total: Int64 = 0
    @Published var current = ""
    @Published var finished = false
    @Published var errors: [String] = []
    @Published var speed: Double = 0
    let cancel = Box(false)
    let progress = Box<(done: Int64, current: String)>((0, ""))
    let started = Date()

    init(kind: Kind, title: String) { self.kind = kind; self.title = title }

    var fraction: Double? { total > 0 ? min(1, Double(done) / Double(total)) : nil }

    var detail: String {
        var p = [String]()
        if total > 0 { p.append("\(Fmt.bytes(done)) z \(Fmt.bytes(total))") }
        if speed > 0 { p.append("\(Fmt.bytes(Int64(speed)))/s") }
        if total > done, speed > 0 {
            let s = Int(Double(total - done) / speed)
            p.append("zbývá " + String(format: "%d:%02d", s / 60, s % 60))
        }
        if !current.isEmpty { p.append(current) }
        return p.joined(separator: " · ")
    }

    /// Převzít průběh z pracovního vlákna (volá časovač každých 0,25 s).
    func pull() {
        let p = progress.value
        let dt = Date().timeIntervalSince(started)
        if dt > 0.5 { speed = Double(p.done) / dt }
        done = p.done
        current = p.current
    }
}

// MARK: - copyfile(3) s průběhem

/// Konstanty z <copyfile.h> (makra složená z více hodnot se do Swiftu neimportují spolehlivě).
enum CF {
    static let metadata: UInt32 = 0x7            // ACL | STAT | XATTR
    static let all: UInt32 = 0xF                 // ACL | STAT | XATTR | DATA
    static let stat: UInt32 = 0x2
    static let data: UInt32 = 0x8
    static let clone: UInt32 = 1 << 24           // APFS klon, když to jde (okamžité kopírování); cíl nesmí existovat
    static let nofollowSrc: UInt32 = 1 << 18
    static let copyData: Int32 = 4
    static let stageError: Int32 = 3
    static let stageProgress: Int32 = 4
    static let cont: Int32 = 0
    static let quit: Int32 = 2
    static let stateStatusCB: UInt32 = 6
    static let stateStatusCtx: UInt32 = 7
    static let stateCopied: UInt32 = 8
}

/// Kontext pro callback copyfile: průběh jednoho souboru a první chyba.
final class CopyCtx: @unchecked Sendable {
    let cancel: Box<Bool>
    let report: (Int64) -> Void
    var error: Int32 = 0
    init(cancel: Box<Bool>, report: @escaping (Int64) -> Void) { self.cancel = cancel; self.report = report }
}

private let copyCallback: @convention(c) (Int32, Int32, OpaquePointer?, UnsafePointer<CChar>?, UnsafePointer<CChar>?, UnsafeMutableRawPointer?) -> Int32 = {
    what, stage, state, _, _, ctx in
    let e = errno                                 // hned na začátku, než ho přepíše jiné volání
    guard let ctx else { return CF.cont }
    let c = Unmanaged<CopyCtx>.fromOpaque(ctx).takeUnretainedValue()
    if c.cancel.value { return CF.quit }
    if stage == CF.stageError {
        // Chyba dat nebo plný disk = konec (dřív se vracelo „pokračovat“ a chyba se ztratila).
        // Nepřenositelné atributy (např. na FAT / SMB) kopírování nezastaví.
        if what == CF.copyData || e == ENOSPC || e == EDQUOT {
            if c.error == 0 { c.error = e == 0 ? EIO : e }
            return CF.quit
        }
        return CF.cont
    }
    if what == CF.copyData, stage == CF.stageProgress, let state {
        var copied: off_t = 0
        copyfile_state_get(state, CF.stateCopied, &copied)
        c.report(Int64(copied))
    }
    return CF.cont
}

enum FileOps {
    /// overwrite = uživatel přepsání potvrdil; skip = existující přeskočit; fail = nic nepřepisovat (nečekaná kolize = chyba).
    enum Conflict { case overwrite, skip, fail }

    /// Celková velikost položek (rekurzivně) – pro průběh.
    static func totalSize(_ urls: [URL]) -> Int64 {
        var total: Int64 = 0
        let fm = FileManager.default
        for u in urls {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: u.path, isDirectory: &isDir) else { continue }
            if isDir.boolValue, let e = fm.enumerator(at: u, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
                for case let f as URL in e {
                    if let v = try? f.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true {
                        total += Int64(v.fileSize ?? 0)
                    }
                }
            } else {
                total += Int64((try? u.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0)
            }
        }
        return total
    }

    // MARK: Pomocné (lstat, přejmenování)

    static func info(_ path: String, follow: Bool = false) -> stat? {
        var st = stat()
        // fstatat místo stat(): „stat“ je ve Swiftu zároveň typ a překladač by volání bral jako jeho vytvoření
        return fstatat(AT_FDCWD, path, &st, follow ? 0 : AT_SYMLINK_NOFOLLOW) == 0 ? st : nil
    }

    /// Stejná položka na disku – podle zařízení a inode, ne podle textu cesty (jiná velikost písmen, odkaz v cestě).
    static func sameItem(_ a: stat, _ b: stat) -> Bool { a.st_dev == b.st_dev && a.st_ino == b.st_ino }

    /// Leží složka `dir` uvnitř položky `item` (nebo je to ona)?
    static func isInside(_ dir: String, _ item: stat) -> Bool {
        var p = URL(fileURLWithPath: dir).resolvingSymlinksInPath().path
        while true {
            if let s = info(p, follow: true), sameItem(s, item) { return true }
            if p == "/" || p.isEmpty { return false }
            p = (p as NSString).deletingLastPathComponent
        }
    }

    /// Přejmenuje `from` na `to`. replace = existující soubor atomicky nahradí, jinak se nic nepřepíše. Vrací errno (0 = OK).
    static func place(_ from: String, _ to: String, replace: Bool) -> Int32 {
        if replace { return Darwin.rename(from, to) == 0 ? 0 : errno }
        if renamex_np(from, to, 0x4) == 0 { return 0 }                       // RENAME_EXCL
        let e = errno
        guard e == ENOTSUP || e == EOPNOTSUPP || e == EINVAL else { return e }
        if info(to) != nil { return EEXIST }                                 // disk RENAME_EXCL neumí (FAT, některé SMB)
        return Darwin.rename(from, to) == 0 ? 0 : errno
    }

    static func message(_ e: Int32) -> String {
        e == ENOSPC || e == EDQUOT ? "na cílovém disku není místo" : String(cString: strerror(e))
    }

    // MARK: Kopírování / přesun

    /// Zkopíruje / přesune položky do složky. Běží mimo hlavní vlákno, vrací chyby.
    /// Zásady: existující soubor se nahradí až hotovou kopií; zdroj se při přesunu smaže jen tehdy, když se vše zkopírovalo
    /// bez chyby; složky se slučují; dvě stejnojmenné položky z různých složek se nikdy nepřepíšou navzájem.
    static func transfer(_ sources: [URL], to dir: URL, move: Bool, conflict: Conflict,
                         cancel: Box<Bool>, progress: Box<(done: Int64, current: String)>, startAt: Int64 = 0) -> [String] {
        guard let ds = info(dir.path, follow: true), (ds.st_mode & S_IFMT) == S_IFDIR else { return ["Cílová složka neexistuje: \(dir.path)"] }
        let w = TransferWorker(move: move, cancel: cancel, progress: progress, done: startAt)
        var written = Set<String>()                  // názvy, které do cíle zapsal tento přenos
        for src in sources {
            if cancel.value { break }
            if w.fatal { break }
            let name = src.lastPathComponent
            let dst = dir.appendingPathComponent(name)
            let before = w.done, size = totalSize([src])
            defer { w.done = before + size; progress.value = (w.done, "") }
            guard !name.isEmpty, name != "/", let s = info(src.path) else { w.errors.append("\(name): zdroj neexistuje"); continue }
            if isInside(dir.path, s) { w.errors.append("\(name): nelze kopírovat složku do sebe sama"); continue }
            if let d = info(dst.path) {
                if sameItem(s, d) { w.errors.append("\(name): cíl je stejný jako zdroj"); continue }
                if written.contains(name.lowercased()) {
                    w.errors.append("\(name): v cíli už je stejnojmenná položka z tohoto přenosu – nepřepsáno, zdroj zůstal (\(src.deletingLastPathComponent().path))")
                    continue
                }
                switch conflict {
                case .skip: continue
                case .fail: w.errors.append("\(name): v cíli už existuje – nepřepsáno"); continue
                case .overwrite: break
                }
            }
            written.insert(name.lowercased())
            w.run(src.path, dst.path)
        }
        if cancel.value { w.errors.append("Zrušeno uživatelem.") }
        return w.errors
    }

    /// Smazání: do Koše, nebo trvale.
    static func delete(_ urls: [URL], trash: Bool, cancel: Box<Bool>, progress: Box<(done: Int64, current: String)>) -> [String] {
        var errors: [String] = [], gone: [URL] = []
        for (i, u) in urls.enumerated() {
            if cancel.value { errors.append("Zrušeno uživatelem."); break }
            progress.value = (Int64(i), u.lastPathComponent)
            do {
                if trash { try FileManager.default.trashItem(at: u, resultingItemURL: nil) }
                else { try FileManager.default.removeItem(at: u) }
                gone.append(u)
            } catch { errors.append("\(u.lastPathComponent): \(error.localizedDescription)") }
        }
        progress.value = (Int64(urls.count), "")
        CleanFS.postRemoved(gone)
        return errors
    }
}

/// Vlastní průchod stromem: chyby po jednotlivých souborech, slučování složek, žádné tiché přeskočení.
private final class TransferWorker {
    let move: Bool
    let cancel: Box<Bool>
    let progress: Box<(done: Int64, current: String)>
    var done: Int64
    var errors: [String] = []
    var fatal = false                                // plný disk – nemá smysl pokračovat dalšími soubory
    private var crossDevice = false                  // přesun mezi disky = kopie + smazání zdroje
    private var copied: [(path: String, isDir: Bool, st: stat)] = []

    init(move: Bool, cancel: Box<Bool>, progress: Box<(done: Int64, current: String)>, done: Int64) {
        self.move = move; self.cancel = cancel; self.progress = progress; self.done = done
    }

    func run(_ src: String, _ dst: String) {
        crossDevice = false; copied = []
        let before = errors.count
        item(src, dst)
        guard move, !copied.isEmpty else { return }
        guard errors.count == before, !cancel.value else {
            if errors.count > before { errors.append("\((src as NSString).lastPathComponent): kvůli chybám zůstal zdroj na místě") }
            return
        }
        removeSources()
    }

    private func fail(_ path: String, _ e: Int32) {
        if e == ENOSPC || e == EDQUOT { fatal = true }
        errors.append("\(path): \(FileOps.message(e))")
    }

    private func item(_ src: String, _ dst: String) {
        if cancel.value || fatal { return }
        guard let s = FileOps.info(src) else { fail(src, errno); return }
        let type = s.st_mode & S_IFMT
        let d = FileOps.info(dst)
        let dstIsDir = d.map { ($0.st_mode & S_IFMT) == S_IFDIR } ?? false
        if let d, FileOps.sameItem(s, d) { errors.append("\(src): cíl je stejný soubor"); return }

        if type == S_IFDIR {
            if d != nil, !dstIsDir { errors.append("\(dst): v cíli je soubor nebo odkaz stejného názvu jako složka – nepřepsáno"); return }
            if move, !crossDevice, d == nil {
                let e = FileOps.place(src, dst, replace: false)
                if e == 0 { return }
                guard e == EXDEV else { fail(src, e); return }
                crossDevice = true
            }
            directory(src, dst, s, exists: dstIsDir)
            return
        }
        if dstIsDir { errors.append("\(dst): v cíli je složka stejného názvu – nepřepsáno"); return }
        guard type == S_IFREG || type == S_IFLNK else { errors.append("\(src): speciální soubor nejde kopírovat"); return }
        if move, !crossDevice {
            let e = FileOps.place(src, dst, replace: d != nil)
            if e == 0 { return }
            guard e == EXDEV else { fail(src, e); return }
            crossDevice = true
        }
        file(src, dst, s, exists: d != nil)
    }

    private func directory(_ src: String, _ dst: String, _ s: stat, exists: Bool) {
        let before = errors.count
        if !exists, Darwin.mkdir(dst, (s.st_mode & 0o777) | 0o700) != 0 { fail(dst, errno); return }
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: src) }
        catch { errors.append("\(src): složku nelze přečíst – \(error.localizedDescription)"); return }
        for n in names {
            item(src + "/" + n, dst + "/" + n)
            if cancel.value || fatal { return }
        }
        // práva, časy a atributy nové složky až nakonec (sloučené složce zůstanou její)
        if !exists { _ = copyfile(src, dst, nil, CF.metadata | CF.nofollowSrc) }
        guard move, errors.count == before else { return }
        if crossDevice { copied.append((src, true, s)) }
        else if rmdir(src) != 0 { fail(src, errno) }                          // vše přesunuto → prázdnou zdrojovou složku odebrat
    }

    private func file(_ src: String, _ dst: String, _ s: stat, exists: Bool) {
        let name = (src as NSString).lastPathComponent
        let tmp = (dst as NSString).deletingLastPathComponent + "/.ft-copy-" + String(UUID().uuidString.prefix(12))
        progress.value = (done, name)
        var e = raw(src, tmp, CF.all | CF.clone | CF.nofollowSrc, name)
        if !cancel.value, [ENOTSUP, EOPNOTSUPP, EPERM, EINVAL].contains(e) {
            // cílový disk neumí práva / ACL / atributy → aspoň data a (když to jde) časy
            discard(tmp)
            e = raw(src, tmp, CF.data | CF.nofollowSrc, name)
            if e == 0 { _ = copyfile(src, tmp, nil, CF.stat | CF.nofollowSrc) }
        }
        if cancel.value { discard(tmp); return }
        guard e == 0 else { discard(tmp); fail(src, e); return }
        guard let t = FileOps.info(tmp) else { fail(src, errno); return }
        if (s.st_mode & S_IFMT) == S_IFREG, t.st_size != FileOps.info(src)?.st_size {
            discard(tmp); errors.append("\(src): soubor se během kopírování změnil – nezkopírováno"); return
        }
        // zamčený soubor (uchg) by nešel přejmenovat → zámek dočasně sundat a po umístění vrátit
        let locked = t.st_flags & 0x6
        if locked != 0 { _ = lchflags(tmp, t.st_flags & ~UInt32(0x6)) }
        let p = FileOps.place(tmp, dst, replace: exists)
        guard p == 0 else { discard(tmp); fail(dst, p); return }
        if locked != 0 { _ = lchflags(dst, t.st_flags) }
        done += Int64(s.st_size)
        progress.value = (done, name)
        if move { copied.append((src, false, s)) }
    }

    /// Jedno volání copyfile. Vrací errno (0 = OK).
    private func raw(_ src: String, _ dst: String, _ flags: UInt32, _ name: String) -> Int32 {
        let base = done, progress = self.progress
        let ctx = CopyCtx(cancel: cancel) { n in progress.value = (base + n, name) }
        let state = copyfile_state_alloc()
        defer { copyfile_state_free(state) }
        copyfile_state_set(state, CF.stateStatusCB, unsafeBitCast(copyCallback, to: UnsafeRawPointer.self))
        let unmanaged = Unmanaged.passRetained(ctx)
        defer { unmanaged.release() }
        copyfile_state_set(state, CF.stateStatusCtx, unmanaged.toOpaque())
        errno = 0
        if copyfile(src, dst, state, flags) == 0 { return ctx.error }
        let e = errno
        if cancel.value { return ECANCELED }
        return ctx.error != 0 ? ctx.error : (e != 0 ? e : EIO)
    }

    /// Smaže vlastní nedokončenou kopii.
    private func discard(_ tmp: String) {
        guard let t = FileOps.info(tmp) else { return }
        if t.st_flags & 0x6 != 0 { _ = lchflags(tmp, 0) }
        unlink(tmp)
    }

    /// Přesun mezi disky: smaže jen to, co se opravdu zkopírovalo a od té doby se nezměnilo.
    private func removeSources() {
        for c in copied {
            if c.isDir {
                if rmdir(c.path) != 0 { errors.append("\(c.path): zkopírováno, ale zdrojová složka nejde smazat – \(FileOps.message(errno))") }
                continue
            }
            guard let now = FileOps.info(c.path) else { continue }
            guard FileOps.sameItem(now, c.st), now.st_size == c.st.st_size, now.st_mtimespec.tv_sec == c.st.st_mtimespec.tv_sec,
                  now.st_mtimespec.tv_nsec == c.st.st_mtimespec.tv_nsec else {
                errors.append("\(c.path): zdroj se po zkopírování změnil – nesmazán"); continue
            }
            if unlink(c.path) != 0 { errors.append("\(c.path): zkopírováno, ale zdroj nejde smazat – \(FileOps.message(errno))") }
        }
    }
}
