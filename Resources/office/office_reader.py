#!/usr/bin/env python3
"""Read-only reader of docx, xlsx, pptx and pdf for the TrackTasks «Файлы» chat.

  office_reader.py serve --root DIR                  MCP server over stdio (one tool: read_document)
  office_reader.py read --root DIR --path REL [--range A-B] [--row-from N]

All checks use only the standard library and syntax of Python 3.9, so refusals work without the libraries.
The document is parsed by a child process under sandbox-exec: no network, no writes, no reading of the home folder.
Macros are never run; nothing is written to disk.
"""
import fcntl, io, json, os, re, resource, stat, subprocess, sys, zipfile

MAX_FILE = 50 * 1024 * 1024
MAX_ENTRIES = 10000
MAX_UNPACKED = 300 * 1024 * 1024
MAX_RATIO = 500
MAX_CHARS = 30000
HARD_CHARS = 60000
TIMEOUT = 60
F_GETPATH = getattr(fcntl, "F_GETPATH", 50)
SF_DATALESS = 0x40000000
SANDBOX = "/usr/bin/sandbox-exec"
TOOL = "read_document"
LEGACY = {"doc": "Word 97–2003", "xls": "Excel 97–2003", "ppt": "PowerPoint 97–2003",
          "docm": "Word с макросами", "pptm": "PowerPoint с макросами"}
KINDS = {"docx": "docx", "xlsx": "xlsx", "xlsm": "xlsx", "pptx": "pptx", "pdf": "pdf"}


class Refusal(Exception):
    pass


def refuse(text):
    raise Refusal(text)


# ---- path ----------------------------------------------------------------------------------------------------

def open_inside(root, rel):
    """Opens a regular file inside root; the real path of the descriptor is checked, not the text of the path."""
    if not isinstance(rel, str) or not rel.strip() or "\0" in rel:
        refuse("Укажи путь к файлу относительно папки.")
    if rel.startswith(("/", "~")) or any(p == ".." for p in rel.split("/")):
        refuse("Путь должен быть относительным и внутри папки: без «/» в начале и без «..».")
    base = os.path.realpath(root)
    if not os.path.isdir(base):
        refuse("Папка недоступна.")
    full = os.path.join(base, rel)
    try:
        st = os.stat(full)
    except FileNotFoundError:
        refuse("Файла нет: " + rel)
    except OSError as e:
        refuse("Файл недоступен: %s" % e.strerror)
    if getattr(st, "st_flags", 0) & SF_DATALESS:
        refuse("Файл лежит только в iCloud и не скачан; скачай его в Finder и повтори.")
    if not stat.S_ISREG(st.st_mode):
        refuse("Это не обычный файл (папка, канал или устройство).")
    if st.st_size > MAX_FILE:
        refuse("Файл больше %d МБ." % (MAX_FILE // 1048576))
    try:
        fd = os.open(full, os.O_RDONLY | os.O_NONBLOCK | os.O_CLOEXEC)
    except OSError as e:
        refuse("Файл не открыть: %s" % e.strerror)
    try:
        st2 = os.fstat(fd)
        if (st2.st_dev, st2.st_ino) != (st.st_dev, st.st_ino) or not stat.S_ISREG(st2.st_mode):
            refuse("Файл изменился во время проверки.")
        try:
            real = os.path.realpath(fcntl.fcntl(fd, F_GETPATH, b"\0" * 1024).split(b"\0")[0].decode("utf-8", "surrogateescape"))
        except OSError:
            real = os.path.realpath(full)
        if not real.startswith(base.rstrip("/") + "/"):
            refuse("Файл за пределами папки (ссылка наружу): чтение отклонено.")
        data = b""
        while len(data) <= MAX_FILE:
            chunk = os.read(fd, 1 << 20)
            if not chunk:
                break
            data += chunk
        if len(data) > MAX_FILE:
            refuse("Файл больше %d МБ." % (MAX_FILE // 1048576))
        return data
    finally:
        os.close(fd)


# ---- container checks -----------------------------------------------------------------------------------------

def check_zip(data):
    try:
        zf = zipfile.ZipFile(io.BytesIO(data))
        infos = zf.infolist()
    except (zipfile.BadZipFile, EOFError, OSError, ValueError):
        refuse("Документ повреждён или обрезан (не открывается как архив).")
    if len(infos) > MAX_ENTRIES:
        refuse("В документе больше %d частей: похоже на архивную бомбу." % MAX_ENTRIES)
    if sum(i.file_size for i in infos) > MAX_UNPACKED:
        refuse("Документ распаковался бы больше чем в %d МБ: отклонён." % (MAX_UNPACKED // 1048576))
    if sum(i.file_size for i in infos) > 10 * 1048576 and sum(i.file_size for i in infos) > len(data) * MAX_RATIO:
        refuse("Слишком большая степень сжатия: похоже на архивную бомбу.")
    total = 0
    for i in infos:
        n = i.filename
        if n.startswith("/") or ".." in n.split("/"):
            refuse("В документе есть часть с недопустимым путём.")
        if i.flag_bits & 1:
            refuse("Документ зашифрован: снимите пароль и положите копию.")
        xml = n.endswith((".xml", ".rels"))
        seen = 0
        tail = b""
        try:
            with zf.open(i) as f:
                while True:
                    chunk = f.read(1 << 20)
                    if not chunk:
                        break
                    seen += len(chunk)
                    total += len(chunk)
                    if total > MAX_UNPACKED:
                        refuse("Документ распаковался бы больше чем в %d МБ: отклонён." % (MAX_UNPACKED // 1048576))
                    if xml and b"<!doctype" in (tail + chunk).lower():
                        refuse("В XML документа есть DOCTYPE: отклонён (защита от внешних сущностей).")
                    tail = chunk[-16:]
        except Refusal:
            raise
        except (zipfile.BadZipFile, zlib_error(), EOFError, OSError, ValueError, NotImplementedError, RuntimeError):
            refuse("Документ повреждён: часть «%s» не читается." % n)
        if seen != i.file_size:
            refuse("Документ повреждён: размер части «%s» не совпадает с заявленным." % n)
    return {i.filename for i in infos}


def zlib_error():
    import zlib
    return zlib.error


def classify(rel, data):
    ext = rel.rsplit(".", 1)[-1].lower() if "." in rel.rsplit("/", 1)[-1] else ""
    if ext in LEGACY:
        refuse("Формат %s (.%s) не читается: сохрани копию как docx, xlsx или pptx." % (LEGACY[ext], ext))
    kind = KINDS.get(ext)
    if kind is None:
        refuse("Формат .%s этот инструмент не читает: он для docx, xlsx, pptx и pdf (текст, CSV и картинки читай обычным Read)." % ext if ext else "У файла нет расширения.")
    if data[:8] == b"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1":
        refuse("Файл зашифрован паролем или это старый двоичный формат: снимите пароль или сохраните копию в новом формате.")
    if not data:
        refuse("Файл пустой.")
    if kind == "pdf":
        if not data.lstrip(b"\0 \t\r\n")[:5] == b"%PDF-":
            refuse("Это не PDF или он повреждён.")
        return kind
    if data[:2] != b"PK":
        refuse("Это не %s или документ повреждён." % ext)
    names = check_zip(data)
    need = {"docx": "word/document.xml", "xlsx": "xl/workbook.xml", "pptx": "ppt/presentation.xml"}[kind]
    if need not in names:
        refuse("В файле нет %s: это не %s или он повреждён." % (need, ext))
    return kind


# ---- parse (in the sandboxed child) ---------------------------------------------------------------------------

class Out:
    def __init__(self, limit):
        self.limit, self.parts, self.size = limit, [], 0

    def full(self):
        return self.size >= self.limit

    def add(self, text):
        if self.size + len(text) > self.limit and self.parts:
            return False
        if len(text) > self.limit:
            text = text[: self.limit] + " […обрезано]"
        self.parts.append(text)
        self.size += len(text) + 1
        return True


def clean(v):
    return re.sub(r"\s+", " ", str(v)).strip() if v is not None else ""


def parse_range(r, total):
    if not r:
        return 1, total
    m = re.fullmatch(r"\s*(\d+)\s*(?:-\s*(\d+))?\s*", str(r))
    if not m:
        raise ValueError("range: ожидается «5» или «5-9»")
    a = int(m.group(1))
    b = int(m.group(2) or a)
    return max(a, 1), min(max(b, a), total)


def paged(units, total, rng, limit, what, header=""):
    """units: iterator of (number, text) from the first number of the range."""
    a, b = parse_range(rng, total)
    out = Out(limit)
    last = a - 1
    if header:
        out.add(header)
    for n, text in units(a, b):
        if not out.add(text):
            break
        last = n
    note = ""
    if total == 0:
        note = "[Пусто: ни одного элемента (%s)]" % what
    elif last < b:
        note = "[Показано %s %d–%d из %d. Продолжение: range=\"%d-%d\"]" % (what, a, last, total, last + 1, min(total, last + 1 + (b - a)))
    elif b < total:
        note = "[Показано %s %d–%d из %d. Дальше: range=\"%d-%d\"]" % (what, a, b, total, b + 1, min(total, b + 1 + (b - a)))
    return "\n".join(out.parts + ([note] if note else []))


def parse_pdf(data, rng, row_from, limit):
    from pypdf import PdfReader
    r = PdfReader(io.BytesIO(data))
    if r.is_encrypted:
        raise ValueError("PDF зашифрован паролем")
    pages = r.pages

    def units(a, b):
        for n in range(a, b + 1):
            t = (pages[n - 1].extract_text() or "").strip()
            yield n, "=== Страница %d ===\n%s" % (n, t if t else "[текста нет: возможно, это скан; страницу можно посмотреть как картинку]")
    return paged(units, len(pages), rng, limit, "страницы")


def parse_docx(data, rng, row_from, limit):
    from docx import Document
    from docx.table import Table
    from docx.text.paragraph import Paragraph
    doc = Document(io.BytesIO(data))
    blocks = list(doc.element.body.iterchildren())
    blocks = [b for b in blocks if b.tag.endswith("}p") or b.tag.endswith("}tbl")]

    def units(a, b):
        tables = 0
        for n, el in enumerate(blocks, 1):
            is_table = el.tag.endswith("}tbl")
            if is_table:
                tables += 1
            if n < a:
                continue
            if n > b:
                return
            if is_table:
                rows = []
                for row in Table(el, doc).rows:
                    cells = []
                    for c in row.cells:
                        t = clean(c.text)
                        if not cells or cells[-1] != t:
                            cells.append(t)
                    rows.append(" | ".join(cells))
                yield n, "[Таблица, блок %d]\n%s" % (n, "\n".join(rows))
            else:
                p = Paragraph(el, doc)
                t = clean(p.text)
                if not t:
                    yield n, ""
                    continue
                style = p.style.name if p.style is not None and p.style.name else ""
                mark = " (%s)" % style if style.lower().startswith(("heading", "title", "заголовок")) else ""
                yield n, "[Абзац %d]%s %s" % (n, mark, t)
    head = "В Word нет номеров страниц: даны номера блоков (абзацев и таблиц) по порядку; заголовки помечены."
    text = paged(units, len(blocks), rng, limit, "блоки", head)
    return re.sub(r"\n\n+", "\n", text)


def parse_xlsx(data, rng, row_from, limit):
    from openpyxl import load_workbook
    wb_f = load_workbook(io.BytesIO(data), read_only=True, data_only=False, keep_vba=False)
    wb_v = load_workbook(io.BytesIO(data), read_only=True, data_only=True, keep_vba=False)
    names = wb_f.sheetnames
    start = max(int(row_from or 1), 1)

    def units(a, b):
        for n in range(a, b + 1):
            name = names[n - 1]
            ws_f, ws_v = wb_f[name], wb_v[name]
            state = "" if getattr(ws_f, "sheet_state", "visible") == "visible" else " [скрытый]"
            lines = ["=== Лист %d «%s»%s ===" % (n, name, state)]
            used = len(lines[0])
            first = start if n == a else 1
            for r, (rf, rv) in enumerate(zip(ws_f.iter_rows(min_row=first, max_col=200), ws_v.iter_rows(min_row=first, max_col=200)), first):
                cells = []
                for cf, cv in zip(rf, rv):
                    f, v = cf.value, cv.value
                    if f is None and v is None:
                        cells.append("")
                    elif isinstance(f, str) and f.startswith("="):
                        cells.append("%s → %s" % (clean(f), clean(v)) if v is not None else clean(f))
                    else:
                        cells.append(clean(f))
                while cells and not cells[-1]:
                    cells.pop()
                if cells:
                    line = "Строка %d: %s" % (r, " | ".join(cells))
                    if used + len(line) > limit - 300:
                        lines.append("[Лист «%s» обрезан на строке %d. Продолжение: range=\"%d\", row_from=%d]" % (name, r, n, r))
                        break
                    lines.append(line)
                    used += len(line) + 1
            yield n, "\n".join(lines)
    return paged(units, len(names), rng, limit, "листы")


def shape_text(shape, lines):
    if getattr(shape, "shapes", None) is not None and shape.shape_type == 6:
        for s in shape.shapes:
            shape_text(s, lines)
        return
    if getattr(shape, "has_table", False) and shape.has_table:
        for row in shape.table.rows:
            lines.append(" | ".join(clean(c.text) for c in row.cells))
    elif getattr(shape, "has_text_frame", False) and shape.has_text_frame:
        t = clean(shape.text_frame.text)
        if t:
            lines.append(t)


def parse_pptx(data, rng, row_from, limit):
    from pptx import Presentation
    prs = Presentation(io.BytesIO(data))
    slides = list(prs.slides)

    def units(a, b):
        for n in range(a, b + 1):
            s = slides[n - 1]
            lines = []
            for sh in s.shapes:
                shape_text(sh, lines)
            text = "=== Слайд %d ===\n%s" % (n, "\n".join(lines) if lines else "[текста нет]")
            if s.has_notes_slide:
                notes = clean(s.notes_slide.notes_text_frame.text) if s.notes_slide.notes_text_frame is not None else ""
                if notes:
                    text += "\n[Заметки]\n" + notes
            yield n, text
    return paged(units, len(slides), rng, limit, "слайды")


PARSERS = {"pdf": parse_pdf, "docx": parse_docx, "xlsx": parse_xlsx, "pptx": parse_pptx}


def child_main(argv):
    kind, opts = argv[0], json.loads(argv[1])
    data = sys.stdin.buffer.read()
    try:
        text = PARSERS[kind](data, opts.get("range"), opts.get("row_from"), opts["limit"])
    except ImportError as e:
        sys.stderr.write("NOLIB " + str(e))
        return 3
    except Exception as e:
        sys.stderr.write("%s: %s" % (type(e).__name__, str(e)[:300]))
        return 2
    sys.stdout.buffer.write(text[: opts["limit"] + 500].encode("utf-8", "replace"))
    return 0


def profile_args():
    home = os.path.expanduser("~")
    allow = {os.path.realpath(sys.prefix), os.path.realpath(sys.base_prefix), os.path.dirname(os.path.realpath(__file__))}
    prof = ['(version 1)', '(allow default)', '(deny network*)', '(deny file-write*)',
            '(deny process-fork)', '(deny appleevent-send)', '(deny lsopen)',
            '(allow file-write* (literal "/dev/null") (literal "/dev/dtracehelper"))',
            '(deny file-read* (subpath (param "HOME")))']
    args = ["-D", "HOME=" + os.path.realpath(home)]
    for i, p in enumerate(sorted(allow)):
        prof.append('(allow file-read* (subpath (param "P%d")))' % i)
        args += ["-D", "P%d=%s" % (i, p)]
    return args + ["-p", "\n".join(prof)]


def preexec():
    try:
        resource.setrlimit(resource.RLIMIT_CPU, (TIMEOUT, TIMEOUT))
        resource.setrlimit(resource.RLIMIT_FSIZE, (0, 0))
    except (ValueError, OSError):
        pass


def parse_sandboxed(kind, data, opts):
    if not os.path.exists(SANDBOX):
        refuse("sandbox-exec недоступен: чтение документов отключено (без изоляции разбор чужих файлов не запускается).")
    cmd = [SANDBOX] + profile_args() + [sys.executable, "-I", "-B", os.path.realpath(__file__), "--parse", kind, json.dumps(opts)]
    try:
        r = subprocess.run(cmd, input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=TIMEOUT, preexec_fn=preexec)
    except subprocess.TimeoutExpired:
        refuse("Разбор документа занял больше %d с и остановлен." % TIMEOUT)
    except OSError as e:
        refuse("Не удалось запустить изолированный разбор: %s" % e)
    err = r.stderr.decode("utf-8", "replace")
    if r.returncode == 3:
        refuse("Нет нужной библиотеки Python (%s): переустанови среду в Настройках → «Файлы»." % err.strip()[:200])
    if r.returncode != 0:
        if "sandbox" in err.lower() and "deny" in err.lower():
            refuse("Изоляция запретила действие при разборе: %s" % err.strip()[:200])
        refuse("Документ не разобрался (повреждён или нестандартный): %s" % (err.strip()[:300] or "код %d" % r.returncode))
    return r.stdout.decode("utf-8", "replace")


def read_document(root, args):
    rel = args.get("path")
    data = open_inside(root, rel)
    kind = classify(rel, data)
    limit = MAX_CHARS
    if args.get("max_chars") is not None:
        limit = max(1000, min(int(args["max_chars"]), HARD_CHARS))
    rng = args.get("range")
    rf = args.get("row_from")
    if rf is not None and not str(rf).isdigit():
        refuse("row_from: нужно целое число.")
    return parse_sandboxed(kind, data, {"range": None if rng is None else str(rng), "row_from": None if rf is None else int(rf), "limit": limit})


# ---- MCP over stdio ---------------------------------------------------------------------------------------------

SCHEMA = {"type": "object", "properties": {
    "path": {"type": "string", "description": "Путь к файлу docx, xlsx, pptx или pdf относительно открытой папки, без «/» в начале и без «..»."},
    "range": {"type": "string", "description": "Страницы PDF, листы xlsx, слайды pptx или блоки docx: «5» или «5-9». По умолчанию с первого; длинный вывод обрезается с подсказкой, как продолжить."},
    "row_from": {"type": "integer", "description": "Только xlsx: с какой строки читать первый показанный лист."}},
    "required": ["path"]}


def reply(i, result=None, error=None):
    m = {"jsonrpc": "2.0", "id": i}
    m["error" if error else "result"] = error or result
    sys.stdout.write(json.dumps(m, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def serve(root):
    for line in sys.stdin:
        line = line.strip()
        if not line:
            continue
        try:
            m = json.loads(line)
        except ValueError:
            continue
        i, method = m.get("id"), m.get("method")
        if i is None:
            continue
        if method == "initialize":
            reply(i, {"protocolVersion": (m.get("params") or {}).get("protocolVersion", "2024-11-05"), "capabilities": {"tools": {}},
                      "serverInfo": {"name": "tracktasks_office", "version": "1"}})
        elif method == "tools/list":
            reply(i, {"tools": [{"name": TOOL, "description": "Читает docx, xlsx, pptx или pdf из открытой папки в текст с номерами страниц, листов и слайдов. Только чтение.", "inputSchema": SCHEMA}]})
        elif method == "tools/call":
            p = m.get("params") or {}
            if p.get("name") != TOOL:
                reply(i, error={"code": -32602, "message": "unknown tool"})
                continue
            try:
                text, bad = read_document(root, p.get("arguments") or {}), False
            except Refusal as e:
                text, bad = str(e), True
            except Exception as e:
                text, bad = "Ошибка чтения: %s" % type(e).__name__, True
            reply(i, {"content": [{"type": "text", "text": text}], "isError": bad})
        elif method == "ping":
            reply(i, {})
        else:
            reply(i, error={"code": -32601, "message": "method not found"})


def main(argv):
    if argv and argv[0] == "--parse":
        return child_main(argv[1:])
    opts = {}
    it = iter(argv[1:])
    for k in it:
        opts[k.lstrip("-")] = next(it, "")
    if not argv or "root" not in opts:
        sys.stderr.write(__doc__)
        return 64
    if argv[0] == "serve":
        serve(opts["root"])
        return 0
    if argv[0] == "read":
        try:
            sys.stdout.write(read_document(opts["root"], {"path": opts.get("path"), "range": opts.get("range"), "row_from": opts.get("row-from")}) + "\n")
            return 0
        except Refusal as e:
            sys.stderr.write(str(e) + "\n")
            return 1
    return 64


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
