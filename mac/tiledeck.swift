// Mac side of the Bluetooth Tile Deck.
// Keeps an RFCOMM link open to the Car Thing. Owns the profiles: sends the
// current profile's tiles (labels, icons, colours only) to the Car Thing, and
// when a tap arrives (a tile id) runs that tile's action from the local file.
// The Car Thing never sends an action, so it can't make the Mac run anything
// that isn't in profiles.json.
//
// Auto mode: follows the frontmost app, choosing the profile that lists it.
//
// usage: tiledeck <car-thing-address> <profiles.json> [channel]
import AppKit
import Foundation
import IOBluetooth
import CryptoKit

setvbuf(stdout, nil, _IONBF, 0)
let args = CommandLine.arguments
guard args.count > 2, let device = IOBluetoothDevice(addressString: args[1]) else {
    print("usage: tiledeck <address> <profiles.json> [channel]"); exit(2)
}
let profilesPath = args[2]
let carThing: IOBluetoothDevice = device
let channelID = BluetoothRFCOMMChannelID(args.count > 3 ? UInt8(args[3])! : 22)

func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
    print("\(f.string(from: Date())) \(s)")
}

// --- profiles ---------------------------------------------------------------------
struct Action: Decodable { let type: String; let target: String?; let combo: String?; let command: String?; let text: String? }
struct Tile: Decodable { let id: String; let label: String; let icon: String; let color: String; let action: Action }
struct Profile: Decodable { let name: String; let apps: [String]; let tiles: [Tile] }
struct ProfileFile: Decodable { let `default`: String?; let profiles: [Profile] }

final class Profiles {
    var file = ProfileFile(default: nil, profiles: [])
    var modified: Date?

    /// Reloads when the file changed. Returns true if it did.
    @discardableResult func reload() -> Bool {
        let mtime = (try? FileManager.default.attributesOfItem(atPath: profilesPath))?[.modificationDate] as? Date
        guard mtime != modified else { return false }
        modified = mtime
        guard let data = FileManager.default.contents(atPath: profilesPath) else {
            log("can't read \(profilesPath)"); return false
        }
        do {
            let f = try JSONDecoder().decode(ProfileFile.self, from: data)
            guard !f.profiles.isEmpty else { log("profiles.json has no profiles"); return false }
            file = f
            log("loaded \(f.profiles.count) profiles: \(f.profiles.map { $0.name }.joined(separator: ", "))")
            return true
        } catch {
            log("profiles.json is invalid, keeping the previous one: \(error)"); return false
        }
    }
    var defaultProfile: Profile { file.profiles.first { $0.name == file.default } ?? file.profiles[0] }
    func named(_ n: String) -> Profile? { file.profiles.first { $0.name == n } }
    func forApp(_ app: String?) -> Profile {
        guard let a = app?.lowercased() else { return defaultProfile }
        return file.profiles.first { $0.apps.contains { $0.lowercased() == a } } ?? defaultProfile
    }
    /// Every text-snippet tile across all profiles, for the Snippets panel.
    var snippets: [Tile] {
        var seen = Set<String>()
        return file.profiles.flatMap { $0.tiles }.filter { $0.action.type == "text" && seen.insert($0.id).inserted }
    }
    func tile(_ id: String) -> Tile? {
        for p in file.profiles { if let t = p.tiles.first(where: { $0.id == id }) { return t } }
        return nil
    }
}
let profiles = Profiles()
guard profiles.reload() else { exit(2) }

// --- actions ------------------------------------------------------------------------
let accessibilityHint = "Allow Tile Deck in System Settings > Privacy & Security > Accessibility"
func fail(_ s: String) -> NSError { NSError(domain: "tiledeck", code: 1, userInfo: [NSLocalizedDescriptionKey: s]) }

func run(_ path: String, _ arguments: [String]) throws {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = arguments
    let err = Pipe(); p.standardError = err; p.standardOutput = Pipe()
    try p.run(); p.waitUntilExit()
    if p.terminationStatus != 0 {
        let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if msg.contains("(1002)") || msg.contains("not allowed to send keystrokes") ||
           msg.contains("(-1719)") || msg.contains("assistive access") { throw fail(accessibilityHint) }
        throw fail(msg.isEmpty ? "failed" : msg)
    }
}

let modifiers = ["cmd": "command down", "command": "command down", "ctrl": "control down", "control": "control down",
                 "alt": "option down", "opt": "option down", "option": "option down", "shift": "shift down"]
let keyCodes = ["return": 36, "enter": 36, "tab": 48, "space": 49, "delete": 51, "backspace": 51, "escape": 53,
                "esc": 53, "left": 123, "right": 124, "down": 125, "up": 126, "home": 115, "end": 119,
                "pageup": 116, "pagedown": 121, "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97,
                "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111]

func comboScript(_ combo: String) throws -> String {
    var mods = [String](); var key: String?
    for part in combo.lowercased().split(separator: "+").map({ $0.trimmingCharacters(in: .whitespaces) }) where !part.isEmpty {
        if let m = modifiers[part] { mods.append(m) } else { key = part }
    }
    guard let k = key else { throw fail("No key in \(combo)") }
    let using = mods.isEmpty ? "" : " using {\(mods.joined(separator: ", "))}"
    if let code = keyCodes[k] { return "tell application \"System Events\" to key code \(code)\(using)" }
    if k.count == 1, k.range(of: "^[a-z0-9`\\-=\\[\\];',./]$", options: .regularExpression) != nil {
        return "tell application \"System Events\" to keystroke \"\(k)\"\(using)"
    }
    throw fail("Unsupported key \(k)")
}

/// Types text into the focused app. Newlines become Return presses.
func textScript(_ text: String) -> String {
    let lines = text.components(separatedBy: "\n").map { line -> String in
        let esc = line.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return esc.isEmpty ? "" : "keystroke \"\(esc)\""
    }
    let body = lines.enumerated().map { i, s in
        (i > 0 ? "key code 36\n" : "") + s
    }.filter { !$0.isEmpty }.joined(separator: "\n")
    return "tell application \"System Events\"\n\(body)\nend tell"
}

let media = [
    "mute": "set volume output muted (not (output muted of (get volume settings)))",
    "volup": "set volume output volume ((output volume of (get volume settings)) + 6)",
    "voldown": "set volume output volume ((output volume of (get volume settings)) - 6)",
]

func execute(_ a: Action) throws {
    switch a.type {
    case "app":
        try run("/usr/bin/open", ["-a", a.target ?? ""])
    case "url":
        guard let s = a.target, let u = URL(string: s), ["http", "https"].contains(u.scheme ?? "") else {
            throw fail("Only http(s) links")
        }
        try run("/usr/bin/open", [u.absoluteString])
    case "keys":
        try run("/usr/bin/osascript", ["-e", try comboScript(a.combo ?? "")])
    case "text":
        guard let t = a.text, !t.isEmpty, t.count <= 2000 else { throw fail("Empty or too long text") }
        try run("/usr/bin/osascript", ["-e", textScript(t)])
    case "media":
        guard let s = media[a.command ?? ""] else { throw fail("Unsupported media command") }
        try run("/usr/bin/osascript", ["-e", s])
    default:
        throw fail("Unsupported action \(a.type)")
    }
}

// --- profile selection ---------------------------------------------------------------
var autoMode = true
var manualProfile: String?
var frontmost: String? = NSWorkspace.shared.frontmostApplication?.localizedName

func currentProfile() -> Profile {
    if !autoMode, let n = manualProfile, let p = profiles.named(n) { return p }
    return profiles.forApp(frontmost)
}

// --- Bluetooth link --------------------------------------------------------------------
final class Link: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var channel: IOBluetoothRFCOMMChannel?
    var buffer = Data()
    var sentProfile = ""  // what the Car Thing last got, to avoid resending
    var lastRx = Date()   // last data from the Car Thing; it answers every ping
    let work = DispatchQueue(label: "actions")

    func send(_ obj: [String: Any]) {
        guard let ch = channel, var d = try? JSONSerialization.data(withJSONObject: obj) else { return }
        d.append(10)
        // RFCOMM writes are limited by the link MTU, so send in chunks.
        let mtu = max(64, Int(ch.getMTU()))
        var offset = 0
        while offset < d.count {
            let n = min(mtu, d.count - offset)
            var chunk = d.subdata(in: offset..<(offset + n))
            let r = chunk.withUnsafeMutableBytes { ch.writeSync($0.baseAddress, length: UInt16(n)) }
            if r != kIOReturnSuccess { drop(String(format: "write failed (0x%08x)", r)); return }
            offset += n
        }
    }

    /// Closes a link that macOS still reports open but that no longer carries data.
    func drop(_ why: String) {
        guard let ch = channel else { return }
        channel = nil
        ch.close()
        log("\(why), reconnecting")
    }

    /// Sends the current profile if it changed (or always, with force).
    func pushProfile(force: Bool = false) {
        let p = currentProfile()
        let names = profiles.file.profiles.map { $0.name }
        let key = "\(p.name)|\(autoMode)|\(profiles.modified?.timeIntervalSince1970 ?? 0)"
        guard force || key != sentProfile, channel != nil else { return }
        sentProfile = key
        let view = { (t: Tile) in ["id": t.id, "label": t.label, "icon": t.icon, "color": t.color] }
        send(["t": "profile", "name": p.name, "auto": autoMode, "profiles": names,
              "tiles": p.tiles.map(view), "snippets": profiles.snippets.map(view)])
        log("profile -> \(p.name)\(autoMode ? " (auto, \(frontmost ?? "?"))" : "")")
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data ptr: UnsafeMutableRawPointer!, length: Int) {
        lastRx = Date()
        buffer.append(Data(bytes: ptr, count: length))
        while let nl = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<nl]
            buffer.removeSubrange(buffer.startIndex...nl)
            guard let msg = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            switch msg["t"] as? String {
            case "tap":
                guard let seq = msg["seq"] as? Int, let id = msg["id"] as? String else { continue }
                guard let tile = profiles.tile(id) else {
                    send(["t": "result", "seq": seq, "ok": false, "error": "unknown tile"]); continue
                }
                work.async {
                    var reply: [String: Any] = ["t": "result", "seq": seq, "ok": true]
                    do { try execute(tile.action); log("[tap] \(tile.label) ok") } catch {
                        reply["ok"] = false; reply["error"] = error.localizedDescription
                        log("[tap] \(tile.label) failed: \(error.localizedDescription)")
                    }
                    DispatchQueue.main.async { self.send(reply) }
                }
            case "select":
                // "auto", or a profile name
                guard let sel = msg["profile"] as? String else { continue }
                if sel == "auto" { autoMode = true; manualProfile = nil }
                else if profiles.named(sel) != nil { autoMode = false; manualProfile = sel }
                pushProfile(force: true)
            case "clip":
                guard let seq = msg["seq"] as? Int, let id = msg["id"] as? Int else { continue }
                guard let text = clipboard.text(id) else {
                    send(["t": "result", "seq": seq, "ok": false, "error": "clip is gone"]); continue
                }
                clipboard.paste(text)  // on main: touches NSPasteboard
                work.async {
                    var reply: [String: Any] = ["t": "result", "seq": seq, "ok": true]
                    do { try run("/usr/bin/osascript", ["-e", try comboScript("cmd+v")]); log("[clip] pasted \(text.count) chars") } catch {
                        reply["ok"] = false; reply["error"] = error.localizedDescription
                        log("[clip] paste failed: \(error.localizedDescription)")
                    }
                    DispatchQueue.main.async { self.send(reply) }
                }
            case "clipdel":
                guard let seq = msg["seq"] as? Int, let id = msg["id"] as? Int else { continue }
                let ok = clipboard.remove(id)
                send(["t": "result", "seq": seq, "ok": ok, "error": ok ? NSNull() : "clip is gone"])
                send(clipboard.message())
                if ok { log("[clip] deleted one") }
            case "hello":
                pushProfile(force: true)
            default:
                continue
            }
        }
    }
    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        if channel === ch { channel = nil; log("disconnected") }
    }
}

let link = Link()

// --- Clipboard history: the last 9 text copies, kept in memory only --------------------
// Password managers mark secrets with these pasteboard types; such copies are skipped.
let skipTypes: Set<String> = ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType",
                              "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"]
final class Clipboard {
    struct Clip { let id: Int; let text: String }
    var clips: [Clip] = []
    var nextID = 1
    var seen = NSPasteboard.general.changeCount
    let maxClips = 9, maxChars = 20000

    /// Checks the pasteboard; returns true if the history changed.
    func poll() -> Bool {
        let pb = NSPasteboard.general
        guard pb.changeCount != seen else { return false }
        seen = pb.changeCount
        let types = Set((pb.types ?? []).map { $0.rawValue })
        guard types.isDisjoint(with: skipTypes), let s = pb.string(forType: .string),
              !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, s.count <= maxChars else { return false }
        clips.removeAll { $0.text == s }
        clips.insert(Clip(id: nextID, text: s), at: 0); nextID += 1
        if clips.count > maxClips { clips.removeLast(clips.count - maxClips) }
        return true
    }
    func text(_ id: Int) -> String? { clips.first { $0.id == id }?.text }
    /// Removes a clip from the history only; the Mac's clipboard itself is left alone.
    func remove(_ id: Int) -> Bool {
        let n = clips.count
        clips.removeAll { $0.id == id }
        return clips.count < n
    }
    func paste(_ s: String) {
        let pb = NSPasteboard.general
        pb.clearContents(); pb.setString(s, forType: .string)
    }
    /// Previews only: the full text never leaves the Mac until it is pasted.
    func message() -> [String: Any] {
        ["t": "clips", "items": clips.map { c -> [String: Any] in
            let flat = c.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return ["id": c.id, "text": String(flat.prefix(240)), "len": c.text.count,
                    "lines": c.text.split(separator: "\n", omittingEmptySubsequences: false).count]
        }]
    }
}
let clipboard = Clipboard()

// --- GitHub contributions (the Car Thing has no internet, so the Mac fetches) ----------
var contrib: [String: Any]?
var contribFetched = Date.distantPast
var contribBusy = false
let ghPaths = ["/usr/local/bin/gh", "/opt/homebrew/bin/gh"]
let contribQuery = "query{viewer{login contributionsCollection{contributionCalendar{totalContributions " +
    "weeks{contributionDays{date contributionCount contributionLevel}}}}}}"

func fetchContrib() {
    guard !contribBusy, let gh = ghPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return }
    contribBusy = true; contribFetched = Date()
    DispatchQueue.global().async {
        defer { DispatchQueue.main.async { contribBusy = false } }
        let p = Process(); p.executableURL = URL(fileURLWithPath: gh)
        p.arguments = ["api", "graphql", "-f", "query=\(contribQuery)"]
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        do { try p.run() } catch { log("github: can't run gh: \(error.localizedDescription)"); return }
        let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        guard p.terminationStatus == 0,
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let viewer = (j["data"] as? [String: Any])?["viewer"] as? [String: Any],
              let cal = (viewer["contributionsCollection"] as? [String: Any])?["contributionCalendar"] as? [String: Any],
              let weeks = cal["weeks"] as? [[String: Any]] else { log("github: fetch failed (gh exit \(p.terminationStatus))"); return }
        let levelOf = ["NONE": 0, "FIRST_QUARTILE": 1, "SECOND_QUARTILE": 2, "THIRD_QUARTILE": 3, "FOURTH_QUARTILE": 4]
        let days = weeks.flatMap { ($0["contributionDays"] as? [[String: Any]]) ?? [] }
        let msg: [String: Any] = [
            "t": "contrib", "user": viewer["login"] as? String ?? "", "total": cal["totalContributions"] as? Int ?? 0,
            "start": days.first?["date"] as? String ?? "",
            "counts": days.map { $0["contributionCount"] as? Int ?? 0 },
            "levels": days.map { String(levelOf[$0["contributionLevel"] as? String ?? ""] ?? 0) }.joined(),
        ]
        DispatchQueue.main.async {
            contrib = msg; link.send(msg)
            log("github: \(msg["total"] ?? 0) contributions, \(days.count) days")
        }
    }
}

NSWorkspace.shared.notificationCenter.addObserver(
    forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
) { note in
    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    frontmost = app?.localizedName
    if autoMode { link.pushProfile() }
}

// --- media: ~/Pictures/TileDeck Media, converted for the Car Thing and synced over RFCOMM 23 ---
// The Car Thing's Chromium can't play video, so videos become a flipbook: JPEG frames
// at 15 fps packed into one file, with the frame lengths in the manifest.
let env = ProcessInfo.processInfo.environment  // overrides are for testing
let mediaDir = env["TILEDECK_MEDIA_DIR"] ?? (NSHomeDirectory() as NSString).appendingPathComponent("Pictures/TileDeck Media")
let cacheDir = env["TILEDECK_CACHE_DIR"] ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/TileDeck/media")
let mediaChannelID: BluetoothRFCOMMChannelID = 23
let maxItems = 25, maxBytes = 200 * 1024 * 1024, maxVideoSeconds = 30
let ffmpeg = ["/usr/local/bin/ffmpeg", "/opt/homebrew/bin/ffmpeg"].first { FileManager.default.isExecutableFile(atPath: $0) }
let ffprobe = ["/usr/local/bin/ffprobe", "/opt/homebrew/bin/ffprobe"].first { FileManager.default.isExecutableFile(atPath: $0) }
let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic", "heif", "webp", "bmp", "tif", "tiff"]
let videoExts: Set<String> = ["mov", "mp4", "m4v", "webm", "mkv", "avi"]

struct MediaItem: Codable {
    var id: String; var name: String; var kind: String  // image | gif | anim
    var w: Int; var h: Int; var size: Int; var thumb: String; var thumbSize: Int
    var fps: Int?; var frames: [Int]?
}

func hex(_ d: some Sequence<UInt8>) -> String { d.map { String(format: "%02x", $0) }.joined() }
func fileID(_ path: String) -> String? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    return String(hex(Insecure.SHA1.hash(data: d)).prefix(20))
}
@discardableResult func tool(_ path: String, _ a: [String]) -> (ok: Bool, out: String) {
    let p = Process(); p.executableURL = URL(fileURLWithPath: path); p.arguments = a
    let out = Pipe(); p.standardOutput = out; p.standardError = Pipe(); p.standardInput = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return (false, "") }
    let data = out.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
    return (p.terminationStatus == 0, String(decoding: data, as: UTF8.self))
}
/// Width and height of the first video stream (images and GIFs count).
func dims(_ path: String) -> (Int, Int)? {
    guard let fp = ffprobe else { return nil }
    let r = tool(fp, ["-v", "error", "-select_streams", "v:0", "-show_entries", "stream=width,height", "-of", "csv=p=0", path])
    let n = r.out.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ",").compactMap { Int($0) }
    return r.ok && n.count == 2 ? (n[0], n[1]) : nil
}
/// Fits w×h inside 800×480 (never upscales), even sizes.
func fit(_ w: Int, _ h: Int) -> (Int, Int) {
    let s = min(800.0 / Double(w), 480.0 / Double(h), 1.0)
    return (max(2, Int(Double(w) * s) / 2 * 2), max(2, Int(Double(h) * s) / 2 * 2))
}

func convertMedia(_ src: String, into dir: String) throws -> MediaItem {
    let fm = FileManager.default
    try? fm.removeItem(atPath: dir); try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    guard let ff = ffmpeg else { throw fail("ffmpeg not installed") }
    let ext = (src as NSString).pathExtension.lowercased(), name = (src as NSString).lastPathComponent
    var input = src
    if imageExts.contains(ext), dims(src) == nil {  // e.g. HEIC that ffmpeg can't read: let sips convert it
        input = dir + "/src.jpg"
        guard tool("/usr/bin/sips", ["-s", "format", "jpeg", src, "--out", input]).ok else { throw fail("can't read image") }
    }
    guard let (sw, sh) = dims(input) else { throw fail("can't read media") }
    let (w, h) = fit(sw, sh), scale = "scale=\(w):\(h):flags=lanczos"
    var kind = "image", main = dir + "/main.jpg", thumbSrc = main, fps: Int?, frames: [Int]?
    if ext == "gif" {
        kind = "gif"; main = dir + "/main.gif"; thumbSrc = main
        if (w, h) == (sw, sh) { try fm.copyItem(atPath: src, toPath: main) }
        else if !tool(ff, ["-v", "error", "-y", "-i", src, "-vf", "\(scale),split[a][b];[a]palettegen[p];[b][p]paletteuse", main]).ok {
            throw fail("gif resize failed")
        }
    } else if videoExts.contains(ext) {
        kind = "anim"; fps = 15
        let fdir = dir + "/f"; try fm.createDirectory(atPath: fdir, withIntermediateDirectories: true)
        guard tool(ff, ["-v", "error", "-y", "-t", "\(maxVideoSeconds)", "-i", src, "-an", "-vf", "fps=15,\(scale)",
                        "-q:v", "5", fdir + "/%05d.jpg"]).ok else { throw fail("video conversion failed") }
        let names = (try fm.contentsOfDirectory(atPath: fdir)).filter { $0.hasSuffix(".jpg") }.sorted()
        guard !names.isEmpty else { throw fail("video has no frames") }
        var packed = Data(); var lens = [Int]()
        for n in names { let d = try Data(contentsOf: URL(fileURLWithPath: fdir + "/" + n)); packed.append(d); lens.append(d.count) }
        main = dir + "/main.bin"; try packed.write(to: URL(fileURLWithPath: main))
        thumbSrc = fdir + "/" + names[0]; frames = lens
    } else {
        guard tool(ff, ["-v", "error", "-y", "-i", input, "-frames:v", "1", "-vf", scale, "-q:v", "3", main]).ok else {
            throw fail("image conversion failed")
        }
    }
    let thumb = dir + "/thumb.jpg"
    guard tool(ff, ["-v", "error", "-y", "-i", thumbSrc, "-frames:v", "1", "-vf",
                    "scale=240:144:force_original_aspect_ratio=increase,crop=240:144", "-q:v", "5", thumb]).ok,
          let id = fileID(main), let tid = fileID(thumb) else { throw fail("thumbnail failed") }
    if kind == "anim" { try? fm.removeItem(atPath: dir + "/f") }
    let size = (try? fm.attributesOfItem(atPath: main)[.size] as? Int) ?? 0
    let tsize = (try? fm.attributesOfItem(atPath: thumb)[.size] as? Int) ?? 0
    return MediaItem(id: id, name: name, kind: kind, w: w, h: h, size: size, thumb: tid, thumbSize: tsize, fps: fps, frames: frames)
}

final class Media: NSObject, IOBluetoothRFCOMMChannelDelegate {
    var items = [MediaItem](), files = [String: String]()  // id -> path on the Mac
    var skipped = 0, converting = false, needsSync = false, scanned = false  // no sync before the first scan
    var signature = "", pendingSig = "", lastScan = Date.distantPast
    var channel: IOBluetoothRFCOMMChannel?, nextOpen = Date(), retryAt = Date.distantPast
    var buffer = Data()
    enum State { case idle, listing, sending, acking, manifest }
    var state = State.idle { didSet { stateSince = Date() } }
    var stateSince = Date()
    var plan = [MediaItem](), queue = [(String, Int)]()
    var handle: FileHandle?, remaining = 0
    var planBytes = 0, doneBytes = 0
    var status = "", sentStatus = "", statusAt = Date.distantPast

    func setStatus(_ s: String) { status = s }

    /// Every 3 s: rescan the folder; convert once the listing has been stable for two scans.
    func scan() {
        guard Date().timeIntervalSince(lastScan) > 3, !converting else { return }
        lastScan = Date()
        let fm = FileManager.default
        try? fm.createDirectory(atPath: mediaDir, withIntermediateDirectories: true)
        let names = ((try? fm.contentsOfDirectory(atPath: mediaDir)) ?? []).filter {
            let e = ($0 as NSString).pathExtension.lowercased()
            return !$0.hasPrefix(".") && (imageExts.contains(e) || videoExts.contains(e) || e == "gif")
        }.sorted()
        let sig = names.map { n -> String in
            let a = try? fm.attributesOfItem(atPath: mediaDir + "/" + n)
            return "\(n)|\(a?[.size] as? Int ?? 0)|\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        }.joined(separator: "\n")
        if sig == signature { return }
        if sig != pendingSig { pendingSig = sig; return }  // still being copied, wait a scan
        signature = sig; converting = true; setStatus("Converting…")
        DispatchQueue.global(qos: .utility).async {
            var out = [MediaItem](), paths = [String: String](), total = 0, skipped = 0
            for line in sig.split(separator: "\n") {
                let name = String(line.split(separator: "|")[0]), src = mediaDir + "/" + name
                let key = String(hex(Insecure.SHA1.hash(data: Data(line.utf8))).prefix(16)), dir = cacheDir + "/" + key
                var item: MediaItem? = (FileManager.default.contents(atPath: dir + "/item.json")).flatMap { try? JSONDecoder().decode(MediaItem.self, from: $0) }
                if item == nil {
                    do {
                        let it = try convertMedia(src, into: dir)
                        try JSONEncoder().encode(it).write(to: URL(fileURLWithPath: dir + "/item.json")); item = it
                        log("media: converted \(name) -> \(it.kind) \(it.w)x\(it.h), \(it.size / 1024) KB")
                    } catch { log("media: skipped \(name): \(error.localizedDescription)"); skipped += 1; continue }
                }
                guard let it = item else { continue }
                let cost = it.size + it.thumbSize
                if out.count >= maxItems || total + cost > maxBytes { skipped += 1; log("media: \(name) is over the limit"); continue }
                total += cost; out.append(it)
                let main = ["image": "main.jpg", "gif": "main.gif", "anim": "main.bin"][it.kind] ?? "main.jpg"
                paths[it.id] = dir + "/" + main; paths[it.thumb] = dir + "/thumb.jpg"
            }
            DispatchQueue.main.async {
                self.items = out; self.files = paths; self.skipped = skipped
                self.converting = false; self.needsSync = true; self.scanned = true
                log("media: \(out.count) items, \(total / 1024) KB\(skipped > 0 ? ", \(skipped) skipped" : "")")
            }
        }
    }

    func line(_ obj: [String: Any]) -> Bool {
        guard let ch = channel, var d = try? JSONSerialization.data(withJSONObject: obj) else { return false }
        d.append(10)
        return write(ch, d)
    }
    func write(_ ch: IOBluetoothRFCOMMChannel, _ d: Data) -> Bool {
        let mtu = max(64, Int(ch.getMTU())); var off = 0
        while off < d.count {
            let n = min(mtu, d.count - off)
            var chunk = d.subdata(in: off..<(off + n))
            let r = chunk.withUnsafeMutableBytes { ch.writeSync($0.baseAddress, length: UInt16(n)) }
            if r != kIOReturnSuccess { log(String(format: "media: write failed 0x%08x", r)); drop(); return false }
            off += n
        }
        return true
    }
    func drop() {
        channel?.close(); channel = nil; reset()
    }
    func reset() {
        try? handle?.close(); handle = nil; state = .idle; needsSync = scanned; buffer = Data()
    }

    /// Called from the main loop. Returns true while a file is being sent (loop faster).
    @discardableResult func tick(connected: Bool) -> Bool {
        scan()
        if channel == nil || channel?.isOpen() != true {
            if channel != nil { channel = nil; reset() }
            guard connected, Date() > nextOpen else { return false }
            nextOpen = Date().addingTimeInterval(10)
            var ch: IOBluetoothRFCOMMChannel?
            if carThing.openRFCOMMChannelSync(&ch, withChannelID: mediaChannelID, delegate: self) == kIOReturnSuccess, let c = ch {
                channel = c; reset(); log("media: link open")
            } else { return false }
        }
        // A link the Car Thing dropped without the Mac noticing (e.g. its Bluetooth reset on boot)
        // looks open but never answers: give up after 30 s and reconnect both links.
        if [.listing, .acking, .manifest].contains(state), Date().timeIntervalSince(stateSince) > 30 {
            log("media: no answer for 30 s, reconnecting")
            drop(); link.channel?.close(); link.channel = nil
            return false
        }
        if state == .idle, needsSync, !converting, Date() > retryAt {
            needsSync = false; plan = items; state = .listing
            _ = line(["op": "list"])
        }
        if state == .sending { pump(); pushStatus(); return true }
        pushStatus()
        return false
    }

    /// Sends file bytes for about a quarter second, then lets the run loop handle taps.
    func pump() {
        guard let ch = channel, let h = handle else { return }
        let mtu = max(64, Int(ch.getMTU())), until = Date().addingTimeInterval(0.25)
        while remaining > 0 && Date() < until {
            let d = h.readData(ofLength: min(mtu * 16, remaining))
            if d.isEmpty { log("media: file shrank"); drop(); return }
            guard write(ch, d) else { return }
            remaining -= d.count; doneBytes += d.count
        }
        let pct = planBytes > 0 ? doneBytes * 100 / planBytes : 100
        setStatus("Syncing \(Int(Double(doneBytes) / 1048576 * 10) / 10) of \(Int(Double(planBytes) / 1048576 * 10) / 10) MB · \(pct)%")
        if remaining == 0 { try? h.close(); handle = nil; state = .acking }
    }

    func next() {
        guard !queue.isEmpty else {
            state = .manifest
            let enc = (try? JSONSerialization.jsonObject(with: JSONEncoder().encode(plan))) ?? []
            _ = line(["op": "manifest", "items": enc]); return
        }
        let (id, off) = queue.removeFirst()
        guard let path = files[id], let h = FileHandle(forReadingAtPath: path) else { log("media: missing \(id)"); reset(); return }
        let size = Int(h.seekToEndOfFile()); h.seek(toFileOffset: UInt64(min(off, size)))
        handle = h; remaining = size - min(off, size); state = .sending
        _ = line(["op": "put", "id": id, "size": size, "offset": min(off, size)])
    }

    func pushStatus() {
        let text = converting ? "Converting…" : status
        guard text != sentStatus, Date().timeIntervalSince(statusAt) > 1 || state != .sending else { return }
        sentStatus = text; statusAt = Date()
        link.send(["t": "mstatus", "text": text])
    }

    func rfcommChannelData(_ ch: IOBluetoothRFCOMMChannel!, data ptr: UnsafeMutableRawPointer!, length: Int) {
        buffer.append(Data(bytes: ptr, count: length))
        while let nl = buffer.firstIndex(of: 10) {
            let raw = buffer[buffer.startIndex..<nl]; buffer.removeSubrange(buffer.startIndex...nl)
            guard let msg = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { continue }
            switch state {
            case .listing:
                let have = msg["files"] as? [String: Int] ?? [:], partial = msg["partial"] as? [String: Int] ?? [:]
                queue = []; planBytes = 0; doneBytes = 0
                for it in plan { for (id, size) in [(it.id, it.size), (it.thumb, it.thumbSize)] where have[id] == nil {
                    let off = partial[id] ?? 0
                    if !queue.contains(where: { $0.0 == id }) { queue.append((id, off)); planBytes += max(0, size - off) }
                } }
                if !queue.isEmpty { log("media: sending \(queue.count) files, \(planBytes / 1024) KB") }
                next()
            case .acking:
                if msg["ok"] as? Bool == true { next() } else {
                    log("media: Car Thing refused a file: \(msg["error"] ?? "?")"); reset(); retryAt = Date().addingTimeInterval(15)
                }
            case .manifest:
                state = .idle
                if msg["ok"] as? Bool == true {
                    let mb = Double(plan.reduce(0) { $0 + $1.size + $1.thumbSize }) / 1048576
                    setStatus("\(plan.count) item\(plan.count == 1 ? "" : "s") · \(String(format: "%.1f", mb)) MB" +
                              (skipped > 0 ? " · \(skipped) skipped" : ""))
                    log("media: synced \(plan.count) items")
                } else { log("media: manifest refused: \(msg["error"] ?? "?")"); needsSync = true; retryAt = Date().addingTimeInterval(15) }
            default: continue
            }
        }
    }
    func rfcommChannelClosed(_ ch: IOBluetoothRFCOMMChannel!) {
        if channel === ch { channel = nil; reset(); log("media: link closed") }
    }
}
let mediaSync = Media()

func sendClock() {
    link.send(["t": "clock", "epoch": Int(Date().timeIntervalSince1970 * 1000), "tz": TimeZone.current.secondsFromGMT() / 60])
}
var lastClock = Date()

var lastPing = Date()
log("Tile Deck: connecting to \(args[1]) channel \(channelID)")
var lastError: IOReturn = 0
var lastReload = Date()
while true {
    if link.channel == nil || link.channel?.isOpen() != true {
        link.channel = nil
        var ch: IOBluetoothRFCOMMChannel?
        let status = device.openRFCOMMChannelSync(&ch, withChannelID: channelID, delegate: link)
        if status == kIOReturnSuccess, let c = ch {
            link.channel = c; link.buffer = Data(); lastError = 0; link.lastRx = Date(); lastPing = Date()
            log("connected")
            link.send(clipboard.message())
            link.pushProfile(force: true)
            if let c = contrib { link.send(c) }
            sendClock(); mediaSync.sentStatus = ""
        } else if status != lastError {
            lastError = status
            log(String(format: "Car Thing not reachable (0x%08x), retrying every 5 s", status))
        }
    }
    if Date().timeIntervalSince(lastReload) > 2 {
        lastReload = Date()
        if profiles.reload() { link.pushProfile(force: true) }
        if Date().timeIntervalSince(contribFetched) > 1800 { fetchContrib() }
    }
    if Date().timeIntervalSince(lastClock) > 600 { lastClock = Date(); sendClock() }
    if clipboard.poll() { link.send(clipboard.message()) }
    // Heartbeat: macOS can keep reporting a dead link as open (seen after a night's sleep).
    if link.channel != nil {
        if Date().timeIntervalSince(link.lastRx) > 45 { link.drop("no answer for 45 s") }
        else if Date().timeIntervalSince(lastPing) > 15 { lastPing = Date(); link.send(["t": "ping"]) }
    }
    let busy = mediaSync.tick(connected: link.channel != nil)
    RunLoop.current.run(until: Date().addingTimeInterval(busy ? 0.01 : link.channel == nil ? 5 : 0.5))
}
