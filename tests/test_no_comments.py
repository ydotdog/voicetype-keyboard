import io
import re
import subprocess
import tokenize
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PATTERNS = ("*.py", "*.swift", "*.h", "*.m", "*.sh", "*.yml", "*.yaml", "*.html", "*.css", "*.js")


def tracked():
    out = subprocess.run(["git", "ls-files", "-z", *PATTERNS], cwd=ROOT, capture_output=True, check=True).stdout
    return [ROOT / name for name in out.decode().split("\0") if name]


def python_comments(src):
    starts = [0]
    for line in src.splitlines(keepends=True):
        starts.append(starts[-1] + len(line))
    spans = []
    for token in tokenize.generate_tokens(io.StringIO(src).readline):
        if token.type == tokenize.COMMENT:
            (row, col), (end_row, end_col) = token.start, token.end
            if row == 1 and token.string.startswith("#!"):
                continue
            spans.append((starts[row - 1] + col, starts[end_row - 1] + end_col))
    return spans


def line_end(src, i):
    end = src.find("\n", i)
    return len(src) if end < 0 else end


class CLike:
    def __init__(self, src, lang):
        self.src, self.lang, self.spans = src, lang, []

    def scan(self, i=0, until=None):
        src, n, depth = self.src, len(self.src), 0
        last = ""
        while i < n:
            c = src[i]
            if until is not None:
                if c in "({[":
                    depth += 1
                elif c in ")}]":
                    if depth == 0 and c == until:
                        return i + 1
                    depth -= 1
            if src.startswith("//", i) and self.lang != "css":
                end = line_end(src, i)
                self.spans.append((i, end))
                i = end
                continue
            if src.startswith("/*", i):
                i = self.block(i)
                continue
            if self.lang == "swift" and c == "#":
                hashes = len(src[i:]) - len(src[i:].lstrip("#"))
                if src.startswith('"', i + hashes):
                    i = self.raw_string(i, hashes)
                    last = '"'
                    continue
            if c == '"' or (c == "'" and self.lang in ("objc", "js", "css")):
                i = self.string(i)
                last = c
                continue
            if c == "`" and self.lang == "js":
                i = self.template(i)
                last = c
                continue
            if c == "/" and self.lang == "js" and self.regex_allowed(last, i):
                i = self.regex(i)
                last = "/"
                continue
            if not c.isspace():
                last = c
            i += 1
        return i

    def regex_allowed(self, last, i):
        if last == "" or last in "(,=:[!&|?{};+-*%<>~^":
            return True
        word = re.search(r"([A-Za-z_]+)\s*$", self.src[:i])
        return bool(word) and word.group(1) in ("return", "typeof", "case", "in", "of", "delete", "void", "throw")

    def regex(self, i):
        src, i, in_class = self.src, i + 1, False
        while i < len(src) and src[i] != "\n":
            c = src[i]
            if c == "\\":
                i += 2
                continue
            if c == "[":
                in_class = True
            elif c == "]":
                in_class = False
            elif c == "/" and not in_class:
                return i + 1
            i += 1
        return i

    def block(self, i):
        src, start, depth = self.src, i, 0
        while i < len(src):
            if src.startswith("/*", i):
                depth += 1
                i += 2
                if self.lang != "swift" and depth > 1:
                    depth = 1
                continue
            if src.startswith("*/", i):
                depth -= 1
                i += 2
                if depth == 0:
                    break
                continue
            i += 1
        self.spans.append((start, i))
        return i

    def string(self, i):
        src, quote = self.src, self.src[i]
        if self.lang == "swift" and src.startswith('"""', i):
            i += 3
            while i < len(src):
                if src[i] == "\\":
                    if src.startswith("\\(", i):
                        i = self.scan(i + 2, ")")
                        continue
                    i += 2
                    continue
                if src.startswith('"""', i):
                    return i + 3
                i += 1
            return i
        i += 1
        while i < len(src):
            c = src[i]
            if c == "\\":
                if self.lang == "swift" and src.startswith("\\(", i):
                    i = self.scan(i + 2, ")")
                    continue
                i += 2
                continue
            if c == quote:
                return i + 1
            if c == "\n" and self.lang != "css":
                return i
            i += 1
        return i

    def raw_string(self, i, hashes):
        src = self.src
        i += hashes
        close = ('"""' if src.startswith('"""', i) else '"') + "#" * hashes
        i += 3 if close.startswith('"""') else 1
        end = src.find(close, i)
        return len(src) if end < 0 else end + len(close)

    def template(self, i):
        src, i = self.src, i + 1
        while i < len(src):
            if src[i] == "\\":
                i += 2
                continue
            if src.startswith("${", i):
                i = self.scan(i + 2, "}")
                continue
            if src[i] == "`":
                return i + 1
            i += 1
        return i


def c_comments(src, lang):
    scanner = CLike(src, lang)
    scanner.scan()
    return scanner.spans


def html_comments(src):
    spans, i = [], 0
    pattern = re.compile(r"<!--|<script\b[^>]*>|<style\b[^>]*>", re.I)
    while True:
        match = pattern.search(src, i)
        if not match:
            return spans
        if match.group().startswith("<!--"):
            end = src.find("-->", match.end())
            end = len(src) if end < 0 else end + 3
            spans.append((match.start(), end))
            i = end
            continue
        tag = "script" if match.group().lower().startswith("<script") else "style"
        close = re.compile(rf"</{tag}\s*>", re.I).search(src, match.end())
        stop = len(src) if not close else close.start()
        inner = src[match.end():stop]
        spans += [(match.end() + a, match.end() + b) for a, b in c_comments(inner, "js" if tag == "script" else "css")]
        i = stop


def shell_comments(src, start=0, stop=None):
    stop = len(src) if stop is None else stop
    spans, i = [], start
    heredocs = []
    while i < stop:
        c = src[i]
        if c == "\n":
            i += 1
            for word, strip in heredocs:
                while i < stop:
                    end = line_end(src, i)
                    line = src[i:end]
                    i = end + 1
                    if (line.lstrip("\t") if strip else line) == word:
                        break
            heredocs = []
            continue
        if c == "#" and (i == 0 or src[i - 1] in " \t\n;&|(") and not (i == 0 and src.startswith("#!", 0)):
            end = min(line_end(src, i), stop)
            spans.append((i, end))
            i = end
            continue
        if c == "'":
            end = src.find("'", i + 1)
            i = stop if end < 0 else end + 1
            continue
        if c == '"':
            i += 1
            while i < stop and src[i] != '"':
                i += 2 if src[i] == "\\" else 1
            i += 1
            continue
        if c == "\\":
            i += 2
            continue
        if src.startswith("<<", i) and not src.startswith("<<<", i):
            match = re.match(r"<<(-?)\s*(['\"]?)([A-Za-z_][A-Za-z_0-9]*)\2", src[i:])
            if match:
                heredocs.append((match.group(3), bool(match.group(1))))
                i += match.end()
                continue
        if c == "$" and i + 1 < stop and src[i + 1] in "#{(":
            i += 2
            continue
        i += 1
    return spans


def yaml_comments(src):
    spans, offset, block_indent, block_is_shell = [], 0, None, False
    for line in src.splitlines(keepends=True):
        body = line.rstrip("\n")
        indent = len(body) - len(body.lstrip(" "))
        if block_indent is not None and body.strip() and indent <= block_indent:
            block_indent = None
        if block_indent is not None:
            if block_is_shell:
                spans += shell_comments(src, offset, offset + len(body))
            offset += len(line)
            continue
        quote, i = None, 0
        while i < len(body):
            c = body[i]
            if quote:
                if c == quote:
                    quote = None
            elif c in "'\"" and (i == 0 or body[i - 1] in " :[{,-"):
                quote = c
            elif c == "#" and (i == 0 or body[i - 1] in " \t"):
                spans.append((offset + i, offset + len(body)))
                break
            i += 1
        code = body[:i]
        block = re.search(r"^(\s*)(-\s+)?([\w-]+)?\s*:?\s*[|>][-+]?\s*$", code)
        if block and code.rstrip().endswith(("|", ">", "|-", ">-", "|+", ">+")):
            block_indent = indent
            block_is_shell = (block.group(3) or "") == "run"
        offset += len(line)
    return spans


def comments(path, src):
    suffix = path.suffix
    if suffix == ".py":
        return python_comments(src)
    if suffix == ".swift":
        return c_comments(src, "swift")
    if suffix in (".h", ".m"):
        return c_comments(src, "objc")
    if suffix == ".js":
        return c_comments(src, "js")
    if suffix == ".css":
        return c_comments(src, "css")
    if suffix == ".html":
        return html_comments(src)
    if suffix == ".sh":
        return shell_comments(src)
    return yaml_comments(src)


def test_code_has_no_comments():
    found = []
    for path in tracked():
        src = path.read_text()
        for start, _ in comments(path, src):
            found.append(f"{path.relative_to(ROOT)}:{src.count(chr(10), 0, start) + 1}")
    assert not found, "Code carries no comments (AGENTS.md): " + ", ".join(found[:50])


def test_the_comment_check_finds_comments_and_skips_strings():
    swift = 'let a = "// no" + #"/* no */"# + "\\("x // no")"  // yes\n/* yes /* nested */ */\n'
    assert [swift[a:b] for a, b in c_comments(swift, "swift")] == ["// yes", "/* yes /* nested */ */"]
    js = "const r = /\\/\\//g; const u = 'http://x'; // yes\n"
    assert [js[a:b] for a, b in c_comments(js, "js")] == ["// yes"]
    sh = "#!/bin/sh\necho \"#no\" '#no' ${#x} # yes\ncat <<EOF\n# no\nEOF\n"
    assert [sh[a:b] for a, b in shell_comments(sh)] == ["# yes"]
    yml = "a: 1 # yes\nb: \"#no\"\nrun: |\n  echo hi # yes\n  url#no\nc: 2\n"
    assert [yml[a:b] for a, b in yaml_comments(yml)] == ["# yes", "# yes"]
    py = "#!/usr/bin/env python\nx = '#no'  # yes\n"
    assert [py[a:b] for a, b in python_comments(py)] == ["# yes"]
    html = "<p>a</p><!-- yes --><style>a{b:url(http://x)}/* yes */</style><script>x='//no' // yes\n</script>"
    assert [html[a:b] for a, b in html_comments(html)] == ["<!-- yes -->", "/* yes */", "// yes"]
