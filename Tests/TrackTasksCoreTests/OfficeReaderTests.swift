import Foundation
import Testing
@testable import TrackTasksCore

/// The reader script of the «Файлы» mode. Refusals need only a Python 3; the samples need the real environment
/// (TT_OFFICE_ENV = a venv with the packages of requirements.lock) and are skipped with a note without it.
enum OfficePython {
    static var envPython: String? {
        guard let e = ProcessInfo.processInfo.environment["TT_OFFICE_ENV"], !e.isEmpty else { return nil }
        let p = e + "/bin/python"
        return FileManager.default.isExecutableFile(atPath: p) ? p : nil
    }
    static var any: String? {
        let tools = FileManager.default.fileExists(atPath: "/Library/Developer/CommandLineTools/usr/bin")
        return ([envPython].compactMap { $0 } + ["/opt/homebrew/bin/python3", "/usr/local/bin/python3"] + (tools ? ["/usr/bin/python3"] : []))
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    static let reader = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/office/office_reader.py").path

    struct Result { var code: Int32, out: String, err: String }

    static func run(_ python: String, _ args: [String], input: String? = nil) -> Result {
        let p = Process(), o = Pipe(), e = Pipe(), i = Pipe()
        p.executableURL = URL(fileURLWithPath: python)
        p.arguments = ["-I", "-B"] + args
        p.standardOutput = o; p.standardError = e; p.standardInput = i
        do { try p.run() } catch { return Result(code: -1, out: "", err: "\(error)") }
        if let input { i.fileHandleForWriting.write(Data(input.utf8)) }
        try? i.fileHandleForWriting.close()
        // Both pipes are drained while the child runs: a big output must not block it.
        var err = Data()
        let g = DispatchGroup()
        g.enter()
        DispatchQueue.global().async { err = e.fileHandleForReading.readDataToEndOfFile(); g.leave() }
        let out = o.fileHandleForReading.readDataToEndOfFile()
        g.wait()
        p.waitUntilExit()
        return Result(code: p.terminationStatus, out: String(decoding: out, as: UTF8.self), err: String(decoding: err, as: UTF8.self))
    }

    static func read(_ python: String, root: URL, _ path: String, _ extra: [String] = []) -> Result {
        run(python, [reader, "read", "--root", root.path, "--path", path] + extra)
    }

    static func temp() throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("tt-office-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Writes a helper script into its own folder, outside the one the reader sees.
    static func script(_ text: String, in dir: URL, name: String) throws -> String {
        let f = dir.appendingPathComponent(name)
        try text.write(to: f, atomically: true, encoding: .utf8)
        return f.path
    }
}

@Suite("Office: чтение документов — отказы", .serialized)
struct OfficeReaderRefusalTests {
    private static let fixtures = #"""
    import sys, zipfile, struct
    cmd, out = sys.argv[1], sys.argv[2]
    def mk(path, files):
        with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
            for n, d in files:
                z.writestr(n, d)
    def patch_size(path, new):
        b = bytearray(open(path, "rb").read())
        i = b.find(b"PK\x01\x02")
        struct.pack_into("<I", b, i + 24, new)
        open(path, "wb").write(b)
    base = [("[Content_Types].xml", "<Types/>"), ("word/document.xml", "<w:document/>")]
    if cmd == "bomb": mk(out, [("word/document.xml", b"\0" * (60 * 1024 * 1024))])
    elif cmd == "huge": mk(out, base); patch_size(out, 0xFFFFFFF0)
    elif cmd == "liar": mk(out, [("word/document.xml", "<w:document>" + "a" * 5000 + "</w:document>")]); patch_size(out, 20)
    elif cmd == "doctype": mk(out, [("word/document.xml", '<!DOCTYPE d [<!ENTITY e "x">]><w:document/>')])
    elif cmd == "truncated":
        mk(out, [("word/document.xml", "".join(chr(65 + (i * 7919) % 26) for i in range(20000)))])
        b = open(out, "rb").read(); open(out, "wb").write(b[:len(b) // 2])
    elif cmd == "nodoc": mk(out, [("hello.txt", "hi")])
    elif cmd == "many": mk(out, base + [("f%d" % i, "") for i in range(10001)])
    elif cmd == "enc":
        mk(out, base); b = bytearray(open(out, "rb").read())
        for sig, off in ((b"PK\x03\x04", 6), (b"PK\x01\x02", 8)):
            i = b.find(sig); b[i + off] |= 1
        open(out, "wb").write(b)
    else: sys.exit("unknown " + cmd)
    """#

    private struct Box {
        let py: String, root: URL, outside: URL
        func refuse(_ path: String, contains text: String, sourceLocation: SourceLocation = #_sourceLocation) {
            let r = OfficePython.read(py, root: root, path)
            #expect(r.code == 1 && r.err.contains(text) && r.out.isEmpty, "\(path): код \(r.code), \(r.err)", sourceLocation: sourceLocation)
        }
    }

    private func box() throws -> Box? {
        guard let py = OfficePython.any else { return nil }
        let top = try OfficePython.temp(), root = top.appendingPathComponent("папка"), outside = top.appendingPathComponent("снаружи")
        for d in [root, outside] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        return Box(py: py, root: root, outside: outside)
    }

    private func make(_ b: Box, _ kind: String, as name: String) throws {
        let s = try OfficePython.script(Self.fixtures, in: b.outside, name: "fixtures.py")
        let r = OfficePython.run(b.py, [s, kind, b.root.appendingPathComponent(name).path])
        #expect(r.code == 0, "fixture \(kind): \(r.err)")
    }

    @Test(.enabled(if: OfficePython.any != nil, "нет Python 3: тест пропущен"))
    func pathsOutsideTheFolderAreRefused() throws {
        let b = try #require(try box())
        try "секрет".write(to: b.outside.appendingPathComponent("secret.docx"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: b.outside.appendingPathComponent("dir"), withIntermediateDirectories: true)
        try "секрет".write(to: b.outside.appendingPathComponent("dir/in.docx"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: b.root.appendingPathComponent("link.docx"), withDestinationURL: b.outside.appendingPathComponent("secret.docx"))
        try FileManager.default.createSymbolicLink(at: b.root.appendingPathComponent("linkdir"), withDestinationURL: b.outside.appendingPathComponent("dir"))
        b.refuse("../снаружи/secret.docx", contains: "относительным")
        b.refuse("a/../../снаружи/secret.docx", contains: "относительным")
        b.refuse(b.outside.appendingPathComponent("secret.docx").path, contains: "относительным")
        b.refuse("~/secret.docx", contains: "относительным")
        b.refuse("link.docx", contains: "за пределами папки")
        b.refuse("linkdir/in.docx", contains: "за пределами папки")
        b.refuse("нет.docx", contains: "Файла нет")
        b.refuse("", contains: "Укажи путь")
        // a link that stays inside the folder is fine up to the format check
        try "x".write(to: b.root.appendingPathComponent("t.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: b.root.appendingPathComponent("inside.pdf"), withDestinationURL: b.root.appendingPathComponent("t.txt"))
        b.refuse("inside.pdf", contains: "не PDF")
    }

    @Test(.enabled(if: OfficePython.any != nil, "нет Python 3: тест пропущен"))
    func specialFilesAndFormatsAreRefused() throws {
        let b = try #require(try box())
        #expect(mkfifo(b.root.appendingPathComponent("pipe.docx").path, 0o600) == 0)
        b.refuse("pipe.docx", contains: "не обычный файл")
        b.refuse(".", contains: "не обычный файл")
        for (name, text) in [("a.doc", "Word 97"), ("a.xls", "Excel 97"), ("a.ppt", "PowerPoint 97"), ("a.docm", "макросами"), ("a.pptm", "макросами")] {
            try "x".write(to: b.root.appendingPathComponent(name), atomically: true, encoding: .utf8)
            b.refuse(name, contains: text)
        }
        try "x".write(to: b.root.appendingPathComponent("a.exe"), atomically: true, encoding: .utf8)
        b.refuse("a.exe", contains: "не читает")
        try Data([0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 64)).write(to: b.root.appendingPathComponent("enc.docx"))
        b.refuse("enc.docx", contains: "зашифрован")
        try Data().write(to: b.root.appendingPathComponent("empty.xlsx"))
        b.refuse("empty.xlsx", contains: "пустой")
        try "не zip".write(to: b.root.appendingPathComponent("fake.pptx"), atomically: true, encoding: .utf8)
        b.refuse("fake.pptx", contains: "не pptx")
        try "PK не zip".write(to: b.root.appendingPathComponent("fake2.docx"), atomically: true, encoding: .utf8)
        b.refuse("fake2.docx", contains: "повреждён")
    }

    @Test(.enabled(if: OfficePython.any != nil, "нет Python 3: тест пропущен"))
    func brokenAndHostileDocumentsAreRefused() throws {
        let b = try #require(try box())
        for (kind, text) in [("truncated", "повреждён или обрезан"), ("liar", "повреждён"), ("nodoc", "нет word/document.xml"),
                             ("doctype", "DOCTYPE"), ("bomb", "степень сжатия"), ("huge", "300 МБ"), ("many", "10000 частей"), ("enc", "зашифрован")] {
            try make(b, kind, as: kind + ".docx")
            b.refuse(kind + ".docx", contains: text)
        }
    }

    @Test(.enabled(if: OfficePython.any != nil, "нет Python 3: тест пропущен"))
    func tooBigFileIsRefusedWithoutReadingIt() throws {
        let b = try #require(try box())
        let f = b.root.appendingPathComponent("big.pdf")
        FileManager.default.createFile(atPath: f.path, contents: nil)
        let h = try FileHandle(forWritingTo: f)
        try h.truncate(atOffset: 51 * 1024 * 1024)
        try h.close()
        b.refuse("big.pdf", contains: "больше 50 МБ")
    }

    @Test(.enabled(if: OfficePython.any != nil, "нет Python 3: тест пропущен"))
    func serverSpeaksMCPAndRefusesThroughIt() throws {
        let b = try #require(try box())
        let input = [#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}"#,
                     #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#,
                     #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#,
                     #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"read_document","arguments":{"path":"../x.docx"}}}"#,
                     #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"bash","arguments":{}}}"#].joined(separator: "\n") + "\n"
        let r = OfficePython.run(b.py, [OfficePython.reader, "serve", "--root", b.root.path], input: input)
        let lines = r.out.split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        #expect(r.code == 0 && lines.count == 4)
        #expect((lines[0]["result"] as? [String: Any])?["protocolVersion"] as? String == "2025-06-18")
        let tools = ((lines[1]["result"] as? [String: Any])?["tools"] as? [[String: Any]]) ?? []
        #expect(tools.map { $0["name"] as? String } == ["read_document"])
        let call = lines[2]["result"] as? [String: Any]
        #expect(call?["isError"] as? Bool == true && (call?["content"] as? [[String: Any]])?.first?["text"] as? String != nil)
        #expect(lines[3]["error"] != nil)
    }
}

@Suite("Office: разбор образцов", .serialized)
struct OfficeReaderSampleTests {
    private static let maker = #"""
    import sys
    d = sys.argv[1]
    from docx import Document
    doc = Document(); doc.add_heading("Отчёт", 1); doc.add_paragraph("Первый абзац про выручку.")
    t = doc.add_table(rows=2, cols=2); t.cell(0, 0).text = "Квартал"; t.cell(0, 1).text = "Сумма"; t.cell(1, 0).text = "Q1"; t.cell(1, 1).text = "100"
    doc.save(d + "/a.docx")
    import openpyxl
    wb = openpyxl.Workbook(); ws = wb.active; ws.title = "Продажи"; ws.append(["Месяц", "Сумма"]); ws.append(["Янв", 10]); ws.append(["Фев", 20])
    ws["A5"] = "Итого"; ws["B5"] = "=SUM(B2:B3)"; wb.create_sheet("Второй")["A1"] = "x"
    big = wb.create_sheet("Длинный")
    for i in range(1, 3001): big.append(["строка %d" % i, i])
    wb.save(d + "/a.xlsx")
    from pptx import Presentation
    p = Presentation()
    for k in (1, 2):
        s = p.slides.add_slide(p.slide_layouts[1]); s.shapes.title.text = "Слайд номер %d" % k; s.placeholders[1].text = "Пункт %d" % k
        s.notes_slide.notes_text_frame.text = "Заметка %d" % k
    p.save(d + "/a.pptx")
    import matplotlib; matplotlib.use("Agg")
    import matplotlib.pyplot as plt
    with __import__("matplotlib.backends.backend_pdf", fromlist=["PdfPages"]).PdfPages(d + "/a.pdf") as pdf:
        for k in (1, 2):
            f = plt.figure(); f.text(0.1, 0.5, "Hello PDF page %d" % k); pdf.savefig(f); plt.close(f)
    """#

    private func samples() throws -> (py: String, root: URL) {
        let py = try #require(OfficePython.envPython)
        let top = try OfficePython.temp(), root = top.appendingPathComponent("папка")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let s = try OfficePython.script(Self.maker, in: top, name: "maker.py")
        let m = OfficePython.run(py, [s, root.path])
        try #require(m.code == 0, "образцы не созданы: \(m.err)")
        return (py, root)
    }

    @Test(.enabled(if: OfficePython.envPython != nil, "нет среды (TT_OFFICE_ENV): разбор образцов пропущен, проверять вручную по 101709"))
    func readsDocxXlsxPptxPdf() throws {
        let (py, root) = try samples()
        let docx = OfficePython.read(py, root: root, "a.docx")
        #expect(docx.code == 0 && docx.out.contains("[Абзац 1] (Heading 1) Отчёт") && docx.out.contains("Первый абзац про выручку.") && docx.out.contains("Q1 | 100"), "\(docx.err)")
        #expect(docx.out.contains("нет номеров страниц"))
        let xlsx = OfficePython.read(py, root: root, "a.xlsx", ["--range", "1-2"])
        #expect(xlsx.code == 0 && xlsx.out.contains("=== Лист 1 «Продажи» ===") && xlsx.out.contains("Строка 3: Фев | 20") && xlsx.out.contains("Строка 5: Итого | =SUM(B2:B3)")
                && xlsx.out.contains("=== Лист 2 «Второй» ==="), "\(xlsx.err)")
        let pptx = OfficePython.read(py, root: root, "a.pptx", ["--range", "2"])
        #expect(pptx.code == 0 && pptx.out.contains("=== Слайд 2 ===") && pptx.out.contains("Слайд номер 2") && pptx.out.contains("[Заметки]\nЗаметка 2") && !pptx.out.contains("Слайд номер 1"), "\(pptx.err)")
        let pdf = OfficePython.read(py, root: root, "a.pdf", ["--range", "1-2"])
        #expect(pdf.code == 0 && pdf.out.contains("=== Страница 1 ===\nHello PDF page 1") && pdf.out.contains("=== Страница 2 ===\nHello PDF page 2"), "\(pdf.err)")
    }

    @Test(.enabled(if: OfficePython.envPython != nil, "нет среды (TT_OFFICE_ENV): разбор образцов пропущен, проверять вручную по 101709"))
    func longOutputIsCutWithAHowToContinueHint() throws {
        let (py, root) = try samples()
        let r = OfficePython.read(py, root: root, "a.xlsx", ["--range", "3"])
        #expect(r.code == 0 && r.out.contains("Строка 1: строка 1 | 1") && r.out.contains("обрезан на строке") && r.out.contains("row_from="), "\(r.err)")
        let rest = OfficePython.read(py, root: root, "a.xlsx", ["--range", "3", "--row-from", "2900"])
        #expect(rest.code == 0 && rest.out.contains("Строка 3000: строка 3000 | 3000") && !rest.out.contains("Строка 1: "))
        let bad = OfficePython.read(py, root: root, "a.xlsx", ["--range", "x"])
        #expect(bad.code == 1 && bad.err.contains("range"))
    }

    @Test(.enabled(if: OfficePython.envPython != nil, "нет среды (TT_OFFICE_ENV): разбор образцов пропущен, проверять вручную по 101709"))
    func brokenDocumentWithValidZipIsRefusedWithoutCrash() throws {
        let (py, root) = try samples()
        // a valid zip with the right part names but garbage XML: the library fails inside the sandboxed child
        let s = try OfficePython.script("import zipfile,sys\nz=zipfile.ZipFile(sys.argv[1],'w')\nz.writestr('word/document.xml','not xml')\nz.writestr('[Content_Types].xml','x')\nz.close()\n", in: root.deletingLastPathComponent(), name: "g.py")
        #expect(OfficePython.run(py, [s, root.appendingPathComponent("garbage.docx").path]).code == 0)
        let r = OfficePython.read(py, root: root, "garbage.docx")
        #expect(r.code == 1 && r.err.contains("не разобрался"), "\(r.err)")
    }

    @Test(.enabled(if: OfficePython.envPython != nil, "нет среды (TT_OFFICE_ENV): разбор образцов пропущен"))
    func parserRunsWithoutNetworkOrWrites() throws {
        let py = try #require(OfficePython.envPython)
        // The child profile is the one of the script: this runs its own code under it.
        let top = try OfficePython.temp()
        let probe = try OfficePython.script(#"""
        import importlib.util, subprocess, sys
        spec = importlib.util.spec_from_file_location("r", sys.argv[1]); r = importlib.util.module_from_spec(spec); spec.loader.exec_module(r)
        code = "import socket,sys\ntry:\n open(sys.argv[1],'w'); print('write-ok')\nexcept OSError: print('write-denied')\ntry:\n socket.create_connection(('1.1.1.1',80),2); print('net-ok')\nexcept OSError: print('net-denied')"
        out = subprocess.run(["/usr/bin/sandbox-exec"] + r.profile_args() + [sys.executable, "-I", "-B", "-c", code, sys.argv[2]], capture_output=True, text=True)
        print(out.stdout, out.stderr)
        """#, in: top, name: "probe.py")
        let r = OfficePython.run(py, [probe, OfficePython.reader, top.appendingPathComponent("w.txt").path])
        #expect(r.out.contains("write-denied") && r.out.contains("net-denied") && !r.out.contains("-ok"), "\(r.out) \(r.err)")
        #expect(!FileManager.default.fileExists(atPath: top.appendingPathComponent("w.txt").path))
    }
}
