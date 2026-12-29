"""The step definitions of the Rust scenario runners (apps/desktop, apps/mobile),
read from their source, and the step lines they match: no build.

A runner matches a step only when its scenario runs, so a second definition of one
step breaks someone else's scenario hours later, on main. `definitions` reads every
`steps.step(<pattern>, ..)` and `steps.surface_step(<pattern>, ..)`; `Matcher` answers
and `chosen` together what the runner's `Steps::find` (harness.rs) would.

A pattern is a string literal, a `format!` over constants (`{Q}`), or one of a list a
`for` goes over. One written another way raises `Unreadable`, naming its line, so a
definition is never skipped in silence: write it as one of those, or teach `Reader`.
"""

import re
from bisect import bisect_right
from pathlib import Path

TOKEN = re.compile(
    r"""
    (?P<skip>\s+|//[^\n]*)
  | (?P<comment>/\*)
  | (?P<raw>b?r(?P<h>\#*)".*?"(?P=h))
  | (?P<str>b?"(?:[^"\\]|\\.)*")
  | (?P<char>b?'(?:[^'\\]|\\(?:u\{[^}]*\}|x..|.))')
  | (?P<life>'\w+)
  | (?P<word>\w+)
  | (?P<punct>::|=>|->|==|!=|<=|>=|.)
    """,
    re.X | re.S,
)
COMMENT = re.compile(r"/\*|\*/")
ESCAPE = re.compile(r"\\(?:\n\s*|u\{([0-9a-fA-F_]+)\}|x([0-9a-fA-F]{2})|(.))", re.S)
ESCAPED = {"n": "\n", "t": "\t", "r": "\r", "0": "\0"}
# `(?i)` or `(?x: ..)`: the text matched need not be the text written.
FLAGS = re.compile(r"\(\?[A-Za-z-]+[:)]")
CLOSES = {")": "(", "]": "[", "}": "{"}
# Calls that leave a string or a list what it was.
SAME = {"to_owned", "to_string", "as_str", "into", "iter", "into_iter", "as_ref", "clone"}


class Unreadable(Exception):
    """A step pattern this reader cannot work out."""


class Definition:
    def __init__(self, pattern: str, own: bool, path: str, line: int):
        self.pattern, self.own, self.path, self.line = pattern, own, path, line

    def __str__(self):
        return f"/{self.pattern}/  {self.path}:{self.line}"


def unescape(text: str) -> str:
    def one(m):
        if m[1] or m[2]:
            return chr(int((m[1] or m[2]).replace("_", ""), 16))
        return ESCAPED.get(m[3], m[3]) if m[3] else ""

    return ESCAPE.sub(one, text) if "\\" in text else text


def comment_end(text: str, at: int) -> int:
    """Where the block comment that opens at `at` ends; Rust's nest."""
    depth = 0
    for m in COMMENT.finditer(text, at):
        depth += 1 if m[0] == "/*" else -1
        if depth == 0:
            return m.end()
    return len(text)


class Source:
    """One file's tokens, with the bracket each is in and where each bracket closes."""

    def __init__(self, path: str, text: str):
        self.path = path
        self.kind, self.text, starts = [], [], []
        self.parent, self.close, self.opens = [], {}, {}
        open_, newlines = [], [m.start() for m in re.finditer("\n", text)]
        pos = 0
        while m := TOKEN.match(text, pos):
            kind, pos = m.lastgroup, m.end()
            if kind == "comment":
                pos = comment_end(text, m.start())
            if kind in ("skip", "comment"):
                continue
            word = m[0]
            if kind == "raw":
                word = word[word.index('"') + 1 : len(word) - 1 - len(m["h"])]
                kind = "str"
            elif kind == "str":
                word = unescape(word[word.index('"') + 1 : -1])
            at = len(self.text)
            if kind == "punct" and word in CLOSES and open_:
                self.opens[at] = open_.pop()
                self.close[self.opens[at]] = at
            self.kind.append(kind)
            self.text.append(word)
            starts.append(m.start())
            self.parent.append(open_[-1] if open_ else -1)
            if kind == "punct" and word in "([{":
                open_.append(at)
        self._starts, self._newlines = starts, newlines

    def line(self, at: int) -> int:
        return bisect_right(self._newlines, self._starts[at]) + 1

    def is_(self, at: int, word: str) -> bool:
        return 0 <= at < len(self.text) and self.text[at] == word and self.kind[at] != "str"

    def split(self, start: int, end: int) -> list[tuple[int, int]]:
        """The comma-separated parts of the tokens [start, end)."""
        parts, begin, at = [], start, start
        while at < end:
            if self.is_(at, ","):
                parts.append((begin, at))
                begin = at + 1
            at = self.close.get(at, at) + 1
        if begin < end:
            parts.append((begin, end))
        return parts


class Reader:
    """Works out what a pattern expression can be: `values` yields each value with the
    `for` elements and calls it took, so two variables of one loop, or two parameters
    of one function, move together."""

    def __init__(self, sources: list[Source]):
        self.consts: dict[str, list[tuple[Source, int, int]]] = {}
        for src in sources:
            for at, word in enumerate(src.text):
                if word in ("const", "static") and src.kind[at] == "word" and src.parent[at] == -1:
                    eq = end = at
                    while not src.is_(eq, "=") and not src.is_(eq, ";"):
                        eq = src.close.get(eq, eq) + 1
                    end = eq
                    while not src.is_(end, ";"):
                        end = src.close.get(end, end) + 1
                    self.consts.setdefault(src.text[at + 1], []).append((src, eq + 1, end))

    def fail(self, src: Source, at: int, what: str):
        raise Unreadable(f"{src.path}:{src.line(at)}: {what}")

    def values(self, src: Source, start: int, end: int, taken: dict):
        while start < end and (src.is_(start, "&") or src.is_(start, "*")):
            start += 1
        if start >= end:
            self.fail(src, start, "nothing where a step pattern is expected")
        last = end - 1
        if start == last and src.kind[start] == "str":
            yield src.text[start], taken
        elif src.is_(start, "format") and src.is_(start + 1, "!") and src.close.get(start + 2) == last:
            yield from self.formatted(src, src.split(start + 3, last), taken)
        elif src.is_(start, "if"):
            yield from self.either(src, start, end, taken)
        elif src.is_(last, ")") and (call := self.method(src, last)):
            dot, name, args = call
            if name in SAME and not args:
                yield from self.values(src, start, dot, taken)
            elif name == "replace" and len(args) == 2:
                for text, t1 in self.values(src, start, dot, taken):
                    for old, t2 in self.values(src, *args[0], t1):
                        for new, t3 in self.values(src, *args[1], t2):
                            yield text.replace(old, new), t3
            elif name == "join" and len(args) == 1:
                items = [next(self.values(s, a, b, taken))[0] for s, a, b in self.items(src, start, dot)]
                for sep, t in self.values(src, *args[0], taken):
                    yield sep.join(items), t
            else:
                self.fail(src, start, f"cannot read a step pattern through .{name}(..)")
        elif src.kind[last] == "word" and all(
            src.kind[i] == "word" or src.is_(i, "::") for i in range(start, end)
        ):
            yield from self.named(src, src.text[last], start, taken)
        else:
            self.fail(src, start, "cannot read this step pattern")

    def method(self, src: Source, last: int):
        """`(dot, name, args)` when the tokens up to `last` end in `.name(args)`."""
        open_ = src.opens[last]
        if src.is_(open_ - 2, "."):
            return open_ - 2, src.text[open_ - 1], src.split(open_ + 1, last)
        return None

    def formatted(self, src, args, taken):
        template = src.text[args[0][0]]
        if src.kind[args[0][0]] != "str":
            self.fail(src, args[0][0], "format! without a literal")
        named = {src.text[a]: (a + 2, b) for a, b in args[1:] if src.is_(a + 1, "=")}
        placed = [(a, b) for a, b in args[1:] if not src.is_(a + 1, "=")]
        parts = re.split(r"(\{\{|\}\}|\{[^{}]*\})", template)

        def fill(i, nth, done, taken):
            if i == len(parts):
                yield done, taken
                return
            part = parts[i]
            if part in ("{{", "}}"):
                yield from fill(i + 1, nth, done + part[0], taken)
            elif i % 2 == 0:
                yield from fill(i + 1, nth, done + part, taken)
            else:
                name = part[1:-1]
                if not re.fullmatch(r"\w*", name):
                    self.fail(src, args[0][0], f"cannot read {part} in a step pattern")
                if name == "" or name.isdigit():
                    found = self.values(src, *placed[int(name) if name else nth], taken)
                    nth += name == ""
                elif name in named:
                    found = self.values(src, *named[name], taken)
                else:
                    found = self.named(src, name, args[0][0], taken)
                for value, t in found:
                    yield from fill(i + 1, nth, done + value, t)

        yield from fill(0, 0, "", taken)

    def either(self, src, start, end, taken):
        """Both arms of an `if` with an `else`."""
        at = start
        while at < end:
            if src.is_(at, "{"):
                yield from self.values(src, at + 1, src.close[at], taken)
            at = src.close.get(at, at) + 1

    def named(self, src, name, at, taken):
        """What `name` is at the token `at`: a `let`, a `for`'s variable, a parameter of
        the function around it (each caller's argument), or a constant."""
        child, block = at, src.parent[at]
        while block != -1:
            if src.is_(block, "{"):
                for i in range(child - 1, block, -1):
                    if src.is_(i, name) and src.is_(i - 1, "let") and src.parent[i] == block:
                        yield from self.values(src, *self.assigned(src, i), taken)
                        return
                head = self.head(src, block)
                if src.is_(head, "for"):
                    into = next(i for i in range(head, block) if src.is_(i, "in") and src.parent[i] == src.parent[head])
                    if any(src.is_(i, name) for i in range(head + 1, into)):
                        yield from self.looped(src, name, head + 1, into, block, taken)
                        return
                fn = next((i for i in range(head, block) if src.is_(i, "fn")), None)
                if fn is not None:
                    params = next(i for i in range(fn, block) if src.is_(i, "("))
                    for n, (a, _) in enumerate(src.split(params + 1, src.close[params])):
                        if src.is_(a, name):
                            yield from self.passed(src, src.text[fn + 1], n, taken)
                            return
            child, block = block, src.parent[block]
        found = self.consts.get(name, [])
        found = [c for c in found if c[0] is src] or found
        if len(found) != 1:
            self.fail(src, at, f"cannot tell what `{name}` is in a step pattern")
        yield from self.values(*found[0], taken)

    def head(self, src, block):
        """Where the statement whose body opens at `block` begins."""
        at = block
        while at - 1 > src.parent[block] and not (
            src.parent[at - 1] == src.parent[block] and (src.is_(at - 1, ";") or src.is_(at - 1, "}"))
        ):
            at -= 1
        return at

    def assigned(self, src, at):
        """The tokens after the `=` of the `let` whose name is at `at`."""
        eq = at
        while not src.is_(eq, "="):
            eq = src.close.get(eq, eq) + 1
        end = eq
        while not src.is_(end, ";"):
            end = src.close.get(end, end) + 1
        return eq + 1, end

    def looped(self, src, name, pat, into, block, taken):
        items = self.items(src, into + 1, block)
        chosen = [taken[(src.path, block)]] if (src.path, block) in taken else range(len(items))
        for n in chosen:
            s, a, b = self.part(src, name, (pat, into), items[n])
            yield from self.values(s, a, b, {**taken, (src.path, block): n})

    def part(self, src, name, pattern, item):
        """What of `item` the variable `name` of `pattern` is."""
        a, b = pattern
        s, x, y = item
        if src.is_(a, "(") and src.close[a] == b - 1:
            names = src.split(a + 1, b - 1)
            n = next(i for i, (p, q) in enumerate(names) if any(src.is_(j, name) for j in range(p, q)))
            if not (s.is_(x, "(") and s.close[x] == y - 1):
                self.fail(s, x, f"cannot take `{name}` out of this")
            return self.part(src, name, names[n], (s, *s.split(x + 1, y - 1)[n]))
        return item

    def passed(self, src, fn, n, taken):
        """The `n`th argument of every call of the file's own function `fn`, or of the
        one call another of its parameters was taken from."""
        call = (src.path, fn)
        for at in [taken[call]] if call in taken else range(len(src.text)):
            if src.text[at] == fn and src.kind[at] == "word" and src.is_(at + 1, "(") and not (
                src.is_(at - 1, "fn") or src.is_(at - 1, ".") or src.is_(at - 1, "::")
            ):
                yield from self.values(src, *src.split(at + 2, src.close[at + 1])[n], {**taken, call: at})

    def items(self, src, start, end):
        """The elements of the list the tokens [start, end) are, as (source, start, end)."""
        while src.is_(start, "&") or src.is_(start, "vec") or src.is_(start, "!"):
            start += 1
        last = end - 1
        if src.is_(start, "[") and src.close[start] == last:
            return [(src, a, b) for a, b in src.split(start + 1, last)]
        if src.is_(last, ")") and (call := self.method(src, last)):
            dot, name, args = call
            if (name in SAME or name == "collect") and not args:
                return self.items(src, start, dot)
            # `.map(|(name, _)| *name)`: one part of each element.
            if name == "map" and len(args) >= 1 and src.is_(args[0][0], "|"):
                a, b = args[0][0], args[-1][1]
                bar = next(i for i in range(a + 1, b) if src.is_(i, "|"))
                if src.kind[b - 1] == "word" and all(src.is_(i, "*") for i in range(bar + 1, b - 1)):
                    return [
                        self.part(src, src.text[b - 1], (a + 1, bar), item)
                        for item in self.items(src, start, dot)
                    ]
        if start == last and src.kind[start] == "word":
            name, child, block = src.text[start], start, src.parent[start]
            while block != -1:
                for i in range(child - 1, block, -1):
                    if src.is_(i, name) and src.is_(i - 1, "let") and src.parent[i] == block:
                        return self.items(src, *self.assigned(src, i))
                child, block = block, src.parent[block]
            found = self.consts.get(name, [])
            found = [c for c in found if c[0] is src] or found
            if len(found) == 1:
                return self.items(*found[0])
        self.fail(src, start, "cannot read the list a step pattern is taken from")


def definitions(root: Path, files: list[Path]) -> list[Definition]:
    """Every step definition in `files`, in order. Raises `Unreadable` for a pattern
    that cannot be worked out."""
    sources = [Source(f.relative_to(root).as_posix(), f.read_text(encoding="utf-8")) for f in files]
    reader, found = Reader(sources), []
    for src in sources:
        for at, word in enumerate(src.text):
            if word in ("step", "surface_step") and src.is_(at - 1, ".") and src.is_(at + 1, "("):
                args = src.split(at + 2, src.close[at + 1])
                if len(args) < 2:
                    continue
                for pattern, _ in reader.values(src, *args[0], {}):
                    found.append(Definition(pattern, word == "surface_step", src.path, src.line(at)))
    return found


def plain(pattern: str) -> tuple[str, str]:
    """`(start, stretch)`: the plain text a match of `pattern` begins with, and the
    longest plain text it holds anywhere. Empty where there is none to trust."""
    if FLAGS.search(pattern):
        return "", ""
    runs, run, opening, depth, at = [], "", True, 0, 0
    start = None

    def cut():
        nonlocal run, start
        if start is None:
            start = run
        runs.append(run)
        run = ""

    while at < len(pattern):
        c = pattern[at]
        if c == "\\":
            literal = not pattern[at + 1].isalnum()
            c, at = pattern[at + 1], at + 1
        elif c == "[":
            at = pattern.index("]", at + (3 if pattern[at + 1] == "^" else 2))
            literal = False
        elif c == "|" and depth == 0:
            return "", ""
        else:
            literal = c not in ".^$*+?()|{}"
            depth += (c == "(") - (c == ")")
        if c in "?*+{" and not literal:
            run = run[:-1]
        if literal and depth == 0:
            run += c
        else:
            cut()
        if c == "{" and not literal:
            at = pattern.index("}", at)
        at += 1
    cut()
    return start or "", max(runs, key=len)


class Matcher:
    """Which definitions the runner would find for a step. Trying them all on each line
    takes a minute, so what a pattern begins with, or a word it holds, picks the few to
    try, and only those are compiled."""

    def __init__(self, found: list[Definition]):
        self.starts: dict[str, list[Definition]] = {}
        self.words: dict[str, list[Definition]] = {}
        self.rest: list[Definition] = []
        self.regexes: dict[str, re.Pattern] = {}
        for d in found:
            start, stretch = plain(d.pattern)
            # Its first and last may be parts of longer words.
            whole = stretch.split(" ")[1:-1]
            if start:
                self.starts.setdefault(start, []).append(d)
            elif any(whole):
                self.words.setdefault(max(whole, key=len), []).append(d)
            else:
                self.rest.append(d)
        self.lengths = sorted({len(start) for start in self.starts})

    def matches(self, d: Definition, text: str) -> bool:
        regex = self.regexes.get(d.pattern)
        if regex is None:
            try:
                # Python writes a named group its own way.
                regex = re.compile(re.sub(r"\(\?<(?=\w)", "(?P<", d.pattern))
            except re.error as e:
                raise Unreadable(f"{d.path}:{d.line}: cannot read the pattern /{d.pattern}/: {e}") from e
            self.regexes[d.pattern] = regex
        return regex.fullmatch(text) is not None

    def find(self, text: str) -> list[Definition]:
        """Every definition that matches `text`, a surface's own and shared alike."""
        maybe = list(self.rest)
        for length in self.lengths:
            if length > len(text):
                break
            maybe += self.starts.get(text[:length], ())
        for word in set(text.split(" ")):
            maybe += self.words.get(word, ())
        return [d for d in maybe if self.matches(d, text)]


def chosen(hits: list[Definition]) -> list[Definition]:
    """What `Steps::find` is left with: a surface's own definitions win over shared ones."""
    return [d for d in hits if d.own] or hits
