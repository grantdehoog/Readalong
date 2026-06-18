import Foundation
import Network
import Observation

struct HTTPResponse {
    let status: Int
    let contentType: String
    let body: Data
    init(_ s: Int, _ c: String, _ b: Data) { status = s; contentType = c; body = b }

    /// JSON convenience — never throws (falls back to an empty object).
    static func json(_ status: Int, _ object: [String: Any]) -> HTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{}".utf8)
        return HTTPResponse(status, "application/json; charset=utf-8", data)
    }

    static func text(_ status: Int, _ s: String) -> HTTPResponse {
        HTTPResponse(status, "text/plain; charset=utf-8", Data(s.utf8))
    }

    /// Standard reason phrase for the status line.
    static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 411: return "Length Required"
        case 413: return "Payload Too Large"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        default:  return "OK"
        }
    }
}

/// Parsed request line + the headers we care about. Pure value type so the
/// parsing logic is unit-testable without a live socket.
struct HTTPRequestHead {
    var method = ""
    var path = ""
    var contentLength = 0
    var chunked = false
    var expectContinue = false // client sent "Expect: 100-continue" (curl does for uploads)
    var headerEnd = 0          // byte offset in the buffer just past "\r\n\r\n"

    /// Returns the head once the full header block is present, else nil.
    static func parse(_ buffer: Data) -> HTTPRequestHead? {
        guard let r = buffer.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        var head = HTTPRequestHead()
        head.headerEnd = r.upperBound
        let lines = String(decoding: buffer.subdata(in: 0..<r.lowerBound), as: UTF8.self)
            .components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ", omittingEmptySubsequences: true).map(String.init) ?? []
        if parts.count >= 2 { head.method = parts[0].uppercased(); head.path = parts[1] }
        for line in lines.dropFirst() {
            let l = line.lowercased()
            if l.hasPrefix("content-length:") {
                head.contentLength = max(0, Int(line.dropFirst("content-length:".count)
                    .trimmingCharacters(in: .whitespaces)) ?? 0)
            } else if l.hasPrefix("transfer-encoding:"), l.contains("chunked") {
                head.chunked = true
            } else if l.hasPrefix("expect:"), l.contains("100-continue") {
                head.expectContinue = true
            }
        }
        return head
    }

    /// Last path component, percent-decoded, with any directory parts stripped.
    /// Prevents path traversal AND flattens folder-relative upload paths (e.g. a
    /// "MyBook/ch0.wav" from a folder selection) to a bare basename — which is how
    /// the manifest references its files, so they always match.
    func safeFileName() -> String {
        let raw = (path.removingPercentEncoding ?? path).replacingOccurrences(of: "/file/", with: "")
        return (raw as NSString).lastPathComponent
    }
}

/// A tiny on-device HTTP server so you can upload a Readalong package from a
/// computer/phone on the same Wi-Fi — no external hosting needed. Modelled on
/// VLC for Apple TV's "Wi-Fi Upload": open the shown address, drop your files in.
@Observable
final class UploadServer {
    var urlString: String?
    var status = "Starting…"
    var receivedFiles: [String] = []
    var importedBook: Book?

    /// The port the listener is actually bound to (nil until ready). Exposed for tests.
    private(set) var boundPort: UInt16?

    /// Reject a single uploaded file larger than this (guards against runaway
    /// Content-Length values; real packages are well under it).
    static let maxFileBytes = 4 * 1024 * 1024 * 1024            // 4 GiB
    /// Cap on the cover image specifically (cover art should be small artwork, not
    /// a giant photo). Enforced at import time in `installFromStaging`, and shown
    /// to the user on the upload page. Keep this in sync with the page copy.
    static let maxCoverBytes = 5 * 1024 * 1024                  // 5 MB
    /// Refuse to buffer an unreasonably large header block before "\r\n\r\n".
    static let maxHeaderBytes = 64 * 1024                       // 64 KiB

    private var listener: NWListener?
    private var port: UInt16 = 0
    private var attempts = 0
    let staging: URL
    private let queue = DispatchQueue(label: "readalong.upload")

    init() {
        staging = FileManager.default.temporaryDirectory
            .appendingPathComponent("ra-staging-\(UUID().uuidString)")
    }

    /// Start the server. `preferredPort` is honoured when given (used by tests);
    /// otherwise a friendly random port is tried first, falling back to an
    /// OS-assigned ephemeral port if that's busy — so it can't get wedged.
    func start(preferredPort: UInt16? = nil) {
        try? FileManager.default.removeItem(at: staging)
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        receivedFiles = []; importedBook = nil
        attempts = 0
        port = preferredPort ?? UInt16.random(in: 8080...8099)
        startListener()
    }

    private func startListener() {
        listener?.cancel()
        // port 0 → let the OS pick a guaranteed-free ephemeral port.
        let nwport = NWEndpoint.Port(rawValue: port) ?? .any
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: nwport)
            l.newConnectionHandler = { [weak self] conn in
                guard let self else { conn.cancel(); return }
                HTTPConnection(conn: conn, server: self, queue: self.queue).start()
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self else { return }
                switch state {
                case .ready:
                    let actual = self.listener?.port?.rawValue ?? self.port
                    if let ip = UploadServer.deviceIP() {
                        self.setMain {
                            $0.boundPort = actual
                            $0.urlString = "http://\(ip):\(actual)"
                            $0.status = "Ready — open this address on a computer or phone on the same Wi-Fi."
                        }
                    } else {
                        self.setMain {
                            $0.boundPort = actual
                            $0.urlString = nil
                            $0.status = "Connect your Apple TV to Wi-Fi, then reopen this screen."
                        }
                    }
                case .failed:
                    self.attempts += 1
                    if self.attempts < 4 {
                        self.port = UInt16.random(in: 8080...8099)          // busy port → try another
                        self.queue.async { self.startListener() }
                    } else if self.port != 0 {
                        self.port = 0                                       // last resort → ephemeral, always free
                        self.queue.async { self.startListener() }
                    } else {
                        self.setMain { $0.status = "Couldn’t start the upload server. Try reopening this screen." }
                    }
                default: break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            setMain { $0.status = "Couldn’t start server: \(error.localizedDescription)" }
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        boundPort = nil
        try? FileManager.default.removeItem(at: staging)
    }

    /// Runs on the server queue. PUT /file/ is handled by the connection's
    /// streaming path; this serves the page and the import/CORS endpoints.
    func handle(method: String, path: String, body: Data) -> HTTPResponse {
        switch method {
        case "OPTIONS":
            return HTTPResponse(204, "text/plain", Data())
        case "GET", "HEAD":
            if path == "/" || path.hasPrefix("/?") {
                let r = HTTPResponse(200, "text/html; charset=utf-8", Data(UploadServer.page.utf8))
                return method == "HEAD" ? HTTPResponse(200, r.contentType, Data()) : r
            }
            return .text(404, "not found")
        case "POST" where path == "/import":
            do {
                let book = try ImportedBooks.installFromStaging(staging)
                setMain {
                    $0.importedBook = book
                    $0.receivedFiles = []
                    $0.status = "Imported “\(book.title)”. You can close this page."
                }
                return .json(200, ["ok": true, "title": book.title, "chapters": book.chapters.count])
            } catch let e as ImportedBooks.ImportError {
                let message = e.errorDescription ?? "Import failed."
                setMain { $0.status = "Import failed: \(message)" }
                var obj: [String: Any] = ["ok": false, "error": message]
                if case let .missingFiles(names) = e { obj["missing"] = names }
                return .json(400, obj)
            } catch {
                setMain { $0.status = "Import failed: \(error.localizedDescription)" }
                return .json(400, ["ok": false, "error": error.localizedDescription])
            }
        case "POST", "PUT":
            return .text(404, "not found")        // POST to a non-import path, or PUT to a non-/file path
        default:
            return .text(405, "method not allowed")
        }
    }

    private func setMain(_ f: @escaping (UploadServer) -> Void) {
        DispatchQueue.main.async { f(self) }
    }

    static func deviceIP() -> String? {
        var ptr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ptr) == 0, let first = ptr else { return nil }
        defer { freeifaddrs(ptr) }
        var fallback: String?
        for i in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let f = i.pointee
            guard let addr = f.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            guard f.ifa_flags & UInt32(IFF_UP) != 0, f.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST)
            let ip = String(cString: host)
            if ip.hasPrefix("169.254") || ip == "127.0.0.1" { continue }
            if String(cString: f.ifa_name).hasPrefix("en") { return ip }   // prefer Wi-Fi/Ethernet
            if fallback == nil { fallback = ip }
        }
        return fallback
    }

    func fileReceived(_ name: String) {
        setMain { if !$0.receivedFiles.contains(name) { $0.receivedFiles.append(name) } }
    }

    static let page = """
    <!doctype html><html lang="en"><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>Readalong — Add a Book</title>
    <style>
    :root{--bg:#0b0c10;--card:#16181f;--line:#2a2d36;--fg:#f5f5f7;--muted:#a7a7ad;--accent:#65d1ff;--ok:#b6f09c;--bad:#ff8a8a}
    *{box-sizing:border-box}
    body{font-family:-apple-system,BlinkMacSystemFont,system-ui,sans-serif;background:var(--bg);color:var(--fg);max-width:680px;margin:0 auto;padding:40px 20px env(safe-area-inset-bottom,20px)}
    h1{font-weight:800;font-size:28px;margin:0 0 6px}
    .muted{color:var(--muted)}
    .card{background:var(--card);border:1px solid var(--line);border-radius:18px;padding:22px;margin:18px 0}
    code{background:#222;border-radius:6px;padding:2px 6px;font-size:.9em}
    #drop{border:2px dashed #39404e;border-radius:16px;padding:34px 18px;text-align:center;transition:.15s;cursor:pointer}
    #drop.hot{border-color:var(--accent);background:rgba(101,209,255,.08)}
    #drop h2{margin:0 0 4px;font-size:20px;font-weight:700}
    #list{list-style:none;padding:0;margin:14px 0 0}
    #list li{padding:10px 0;border-top:1px solid var(--line)}
    .row{display:flex;justify-content:space-between;gap:12px;font-size:15px}
    .name{overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
    .bar{height:6px;border-radius:999px;background:#23262f;margin-top:7px;overflow:hidden}
    .fill{height:100%;width:0;background:var(--accent);transition:width .15s}
    .fill.done{background:var(--ok)}.fill.err{background:var(--bad)}
    button{background:var(--accent);color:#04131b;border:0;border-radius:999px;padding:14px 28px;font-weight:700;font-size:17px;cursor:pointer}
    button:disabled{opacity:.45;cursor:default}
    button.ghost{background:transparent;color:var(--accent);border:1px solid var(--accent)}
    #msg{margin-top:14px;font-size:16px;font-weight:600;min-height:22px}
    #msg.ok{color:var(--ok)}#msg.bad{color:var(--bad)}
    .warn{color:#ffd479;font-size:14px;margin-top:8px}
    .specs{color:var(--muted);font-size:13px;margin:10px 0 0;line-height:1.5}
    .specs b{color:var(--fg)}
    .cli{margin:16px 0 0;font-size:15px}
    .cli a{color:var(--accent);text-decoration:none;font-weight:600}
    .cli a:hover{text-decoration:underline}
    </style></head><body>
    <h1>Add a Book to Readalong</h1>
    <p class="muted">Drop in your <code>readalong.json</code> and the audio (<code>.wav</code>), sync (<code>.json</code>)
    and optional cover it references. Readalong keeps just the files the manifest lists.
    Generate these with the <code>readalong</code> CLI.</p>
    <div class="card">
      <div id="drop">
        <h2>Drop files here</h2>
        <p class="muted" style="margin:0">or tap to choose · add more before uploading</p>
        <input id="f" type="file" multiple style="display:none">
      </div>
      <p class="specs">
        <b>Cover art (optional):</b> portrait <b>1000 × 1420 px</b> (5:7), PNG or JPG, max <b>5 MB</b>.
        Reference it from <code>readalong.json</code> with the <code>cover</code> field.
      </p>
      <ul id="list"></ul>
      <div id="warn" class="warn"></div>
      <p style="margin:18px 0 0;display:flex;gap:12px;flex-wrap:wrap">
        <button id="go" disabled>Upload &amp; Import</button>
        <button id="again" class="ghost" style="display:none">Add another book</button>
      </p>
      <div id="msg"></div>
    </div>
    <!-- TODO: placeholder href — point this at the Readalong CLI guide (the
         .claude/skills/readalong-audiobook skill / docs) once it is hosted. -->
    <p class="cli"><a href="https://readalong.app/docs/cli" target="_blank" rel="noopener">Make a book with the Readalong CLI →</a></p>
    <script>
    var fin=document.getElementById('f'),zone=document.getElementById('drop'),
        list=document.getElementById('list'),go=document.getElementById('go'),
        again=document.getElementById('again'),msg=document.getElementById('msg'),
        warn=document.getElementById('warn'),files=[],manifest=null;

    function base(p){return (p||'').split('/').pop();}
    function isManifest(f){return base(f.name).toLowerCase()==='readalong.json';}

    zone.onclick=function(){fin.click()};
    fin.onchange=function(){add(fin.files);fin.value=''};
    ['dragenter','dragover'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.add('hot')})});
    ['dragleave','drop'].forEach(function(e){zone.addEventListener(e,function(ev){ev.preventDefault();zone.classList.remove('hot')})});
    zone.addEventListener('drop',function(ev){if(ev.dataTransfer)add(ev.dataTransfer.files)});

    function add(fl){
      for(var i=0;i<fl.length;i++){var f=fl[i],k=base(f.name)+':'+f.size;
        if(!files.some(function(x){return (base(x.name)+':'+x.size)===k}))files.push(f);}
      resolve();
    }
    // The manifest is the source of truth: when readalong.json is present, keep only the files
    // it references (dropping any extra folder contents) and flag anything missing before upload.
    function resolve(){
      var man=files.filter(isManifest)[0];
      if(!man){manifest=null;render();return;}
      var r=new FileReader();
      r.onload=function(){
        try{
          var p=JSON.parse(r.result),need=['readalong.json'];
          if(p.cover)need.push(base(p.cover));
          if(p.audio)need.push(base(p.audio));   // v2: one combined audio (timing is inline)
          (p.chapters||[]).forEach(function(c){if(c.audio)need.push(base(c.audio));if(c.sync)need.push(base(c.sync));});
          var want={};need.forEach(function(n){want[n.toLowerCase()]=1});
          var have={};
          // Keep manifest-referenced files, plus any image (so a cover not listed in the
          // manifest still uploads — the app auto-uses a lone image as the artwork).
          files=files.filter(function(f){var b=base(f.name).toLowerCase();if(want[b]){have[b]=1;return true}return /\\.(png|jpe?g|heic|heif|webp)$/.test(b);});
          manifest={title:p.title||'',missing:need.filter(function(n){return !have[n.toLowerCase()]})};
        }catch(e){manifest={error:true}}
        render();
      };
      r.onerror=function(){manifest={error:true};render()};
      r.readAsText(man);
    }
    function fmt(n){return n<1048576?(n/1024).toFixed(0)+' KB':(n/1048576).toFixed(1)+' MB';}
    function render(){
      list.innerHTML='';
      files.forEach(function(f,i){
        var li=document.createElement('li');
        li.innerHTML='<div class="row"><span class="name">'+base(f.name)+'</span><span class="muted">'+fmt(f.size)+'</span></div><div class="bar"><div class="fill" id="fill'+i+'"></div></div>';
        list.appendChild(li);
      });
      var hasManifest=files.some(isManifest),w='';
      if(files.length&&!hasManifest)w='Add the readalong.json manifest — it lists the files this book needs.';
      else if(manifest&&manifest.error)w='Could not read readalong.json — check it is valid JSON.';
      else if(manifest&&manifest.missing&&manifest.missing.length)w='Missing from your selection: '+manifest.missing.join(', ');
      warn.textContent=w;
      go.disabled=files.length===0||!!(manifest&&manifest.missing&&manifest.missing.length);
    }
    function put(f,i){return new Promise(function(res,rej){
      var x=new XMLHttpRequest(),fill=document.getElementById('fill'+i),name=base(f.name);
      x.open('PUT','/file/'+encodeURIComponent(name));
      x.upload.onprogress=function(e){if(e.lengthComputable)fill.style.width=(e.loaded/e.total*100)+'%'};
      x.onload=function(){if(x.status>=200&&x.status<300){fill.style.width='100%';fill.classList.add('done');res();}
        else{fill.classList.add('err');rej(new Error(x.responseText||('upload failed: '+name)));}};
      x.onerror=function(){fill.classList.add('err');rej(new Error('Network error uploading '+name));};
      x.send(f);
    });}
    go.onclick=function(){
      go.disabled=true;msg.className='';msg.textContent='';
      var chain=Promise.resolve();
      files.forEach(function(f,i){chain=chain.then(function(){msg.textContent='Uploading '+base(f.name)+'…';return put(f,i);});});
      chain.then(function(){msg.textContent='Importing…';return fetch('/import',{method:'POST'});})
        .then(function(r){return r.json().catch(function(){return{ok:false,error:'Unexpected server response.'};})})
        .then(function(d){
          if(d.ok){msg.className='ok';msg.textContent='Imported “'+d.title+'” ('+d.chapters+' chapter'+(d.chapters===1?'':'s')+'). It is now in your library.';
            files=[];manifest=null;render();again.style.display='';go.style.display='none';}
          else{msg.className='bad';
            msg.textContent=(d.error||'Import failed.')+(d.missing&&d.missing.length?(' Missing: '+d.missing.join(', ')):'');
            go.disabled=false;}
        })
        .catch(function(e){msg.className='bad';msg.textContent=e.message||'Upload failed.';go.disabled=false;});
    };
    again.onclick=function(){msg.className='';msg.textContent='';again.style.display='none';go.style.display='';go.disabled=true;};
    </script></body></html>
    """
}

private final class HTTPConnection {
    let conn: NWConnection
    let server: UploadServer
    let queue: DispatchQueue
    private var buffer = Data()
    private var head: HTTPRequestHead?
    private var responded = false

    // streaming PUT → file (so large WAVs never sit fully in memory)
    private var fileHandle: FileHandle?
    private var fileName: String?
    private var bytesWritten = 0
    private var writeFailed = false
    private var sentContinue = false

    /// Keep this connection alive for its whole lifetime. Nothing else retains it,
    /// so without this the instance would deallocate the moment `start()` returns
    /// and every `[weak self]` callback would no-op. Cleared in `finish()`.
    private var retainSelf: HTTPConnection?

    init(conn: NWConnection, server: UploadServer, queue: DispatchQueue) {
        self.conn = conn; self.server = server; self.queue = queue
    }

    func start() { retainSelf = self; conn.start(queue: queue); receive() }

    private func receive() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, complete, error in
            guard let self else { return }
            if let data, !data.isEmpty { self.onData(data) }
            if self.responded { return }
            if complete || error != nil { self.closeFile(); self.conn.cancel(); self.finish(); return }
            self.receive()
        }
    }

    private func onData(_ data: Data) {
        if fileHandle != nil {                 // streaming body straight to disk
            writeChunk(data)
            return
        }
        buffer.append(data)
        if head == nil, buffer.count > UploadServer.maxHeaderBytes,
           buffer.range(of: Data("\r\n\r\n".utf8)) == nil {
            return reply(.text(431, "request header too large"))
        }
        process()
    }

    private func process() {
        guard !responded else { return }
        if head == nil { head = HTTPRequestHead.parse(buffer) }
        guard let h = head else { return }          // headers not complete yet

        // Honour Expect: 100-continue so clients like curl send the body promptly.
        if h.expectContinue, !sentContinue {
            sentContinue = true
            conn.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
        }

        if h.chunked {
            return reply(.text(411, "chunked uploads are not supported — send with a Content-Length"))
        }
        if h.method == "PUT", h.path.hasPrefix("/file/") {
            guard h.contentLength > 0 else {
                return reply(.text(411, "missing Content-Length"))
            }
            guard h.contentLength <= UploadServer.maxFileBytes else {
                return reply(.text(413, "file is too large"))
            }
            return startStreaming(h)
        }
        readBuffered(h)
    }

    private func readBuffered(_ h: HTTPRequestHead) {
        guard !responded, buffer.count - h.headerEnd >= h.contentLength else { return }
        let body = buffer.subdata(in: h.headerEnd..<(h.headerEnd + h.contentLength))
        reply(server.handle(method: h.method, path: h.path, body: body))
    }

    private func startStreaming(_ h: HTTPRequestHead) {
        let safe = h.safeFileName()
        guard !safe.isEmpty else { return reply(.text(400, "bad file name")) }
        fileName = safe
        let dest = server.staging.appendingPathComponent(safe)
        try? FileManager.default.removeItem(at: dest)            // overwrite a prior upload of the same name
        FileManager.default.createFile(atPath: dest.path, contents: nil)
        fileHandle = try? FileHandle(forWritingTo: dest)
        guard fileHandle != nil else { return reply(.text(500, "could not open file for writing")) }
        let pre = buffer.subdata(in: h.headerEnd..<buffer.count)   // body bytes already read with the headers
        buffer = Data()                                            // free the buffer
        if !pre.isEmpty { writeChunk(pre) }
        else if bytesWritten >= h.contentLength { completeStreaming() }
    }

    /// Append a chunk to the open file; on a write error surface 500 (don't lie "ok").
    private func writeChunk(_ data: Data) {
        guard !writeFailed, let fh = fileHandle else { return }
        do {
            try fh.write(contentsOf: data)
            bytesWritten += data.count
            if bytesWritten >= (head?.contentLength ?? 0) { completeStreaming() }
        } catch {
            writeFailed = true
            closeFile()
            if let n = fileName { try? FileManager.default.removeItem(at: server.staging.appendingPathComponent(n)) }
            reply(.text(500, "could not write file (the device may be out of space)"))
        }
    }

    private func completeStreaming() {
        closeFile()
        if let n = fileName { server.fileReceived(n) }
        reply(.text(200, "ok"))
    }

    private func closeFile() { try? fileHandle?.close(); fileHandle = nil }

    private func reply(_ r: HTTPResponse) {
        guard !responded else { return }
        responded = true
        var head = "HTTP/1.1 \(r.status) \(HTTPResponse.reason(r.status))\r\n"
        head += "Content-Type: \(r.contentType)\r\n"
        head += "Content-Length: \(r.body.count)\r\n"
        head += "Access-Control-Allow-Origin: *\r\n"
        head += "Access-Control-Allow-Methods: GET, PUT, POST, OPTIONS\r\n"
        head += "Connection: close\r\n\r\n"
        var out = Data(head.utf8); out.append(r.body)
        conn.send(content: out, completion: .contentProcessed { [weak self] _ in
            self?.conn.cancel(); self?.finish()
        })
    }

    /// Release the self-retain so the connection can deallocate. Idempotent.
    private func finish() { retainSelf = nil }
}
