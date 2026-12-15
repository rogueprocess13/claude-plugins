#!/usr/bin/env python3
"""Static rules for the names `wz_view` and `wz_open` give (worker-zone.sh).

    bash_view_rules.py FILE...     one line per fault, exit 1 when any

In a two-user deployment `$_WZ_PATH` is a descriptor of the checked file, not
its name. A function that looks for the ticket id in it, for a file beside it,
or writes to it gets nothing, and gives no error. And `_WZ_PATH` is one
variable: a later view in the same shell replaces it. So:

 1. A view (`$_WZ_PATH`, `$..._view`, `$..._VIEW`) is given to a function of
    these scripts only when that function keeps it in a `..._view` variable.
    Every other function gets the file's name and opens its own view.
 2. A view is never cut into folder and name, or printed, and it is written
    to or locked only between `wz_open` and `wz_close`.
 3. Between the `wz_view` or `wz_open` and the last `$_WZ_PATH` read from it,
    the same shell calls no function that opens or closes one. A caller that
    needs the view for longer copies it into a `..._view` variable: those
    stay open until the shell ends.
 4. Between `wz_open` and `wz_close` nothing in the same shell calls a
    function that calls either: there is one such descriptor at a time.
 5. A function that sets a `..._view` variable declares it local.
 6. The other way round, a function that keeps an argument in a `..._view`
    variable is given a view there (calls in the same file).

Read line by line, in the order of the text: both branches of an `if` count.
A call inside `$( )` or `( )` has its own shell and replaces nothing here.
"""

import re
import sys

FUNC = re.compile(r'^(\s*)([A-Za-z_]\w*)\(\)\s*[{(]')
VIEW = r'\$\{?(?:_WZ_PATH|\w*_(?:view|VIEW))\b'
ARG = re.compile(r'"' + VIEW + r'\}?"')
OPENERS = {'wz_view', 'wz_open', 'wz_close', 'wz_view_scan', 'wz_view_end'}
SINGLE = {'wz_open', 'wz_close'}
# Functions whose answer is `$_WZ_PATH`, as `wz_view`'s is.
GIVERS = {'wz_view', 'wz_open', '_merge_log_readable'}
WORD = re.compile(r'[A-Za-z_]\w*')
BEFORE = {'if', 'elif', 'while', 'until', 'then', 'else', 'do', '!', '{'}
CUT = re.compile(r'(?:basename|dirname)\s+(?:--\s+)?"' + VIEW
                 + r'|\$\{(?:_WZ_PATH|\w*_(?:view|VIEW))[#%/]')
WRITE = re.compile(r'>>?\s*"' + VIEW + r'|\b(?:tee|touch|rm|mv|flock|wz_append'
                   r'|wz_append_own|wz_put|wz_new|wz_rm|wz_copy|wz_stop'
                   r'|wz_ensure|_plog)\b[^;|&]*"' + VIEW)
SHOW = re.compile(r'\b(?:echo|printf)\b[^;|&>]*' + VIEW)
ARGS = re.compile(r'(?:\s+(?:"(?:[^"\\$]|\$(?!\())*"|[^\s;|&()<>"]+))*')


def functions(path, text):
    """[(name, first line, [lines])], the text outside a function as ''."""
    lines = text.split('\n')
    out, top, i = [], [''] * len(lines), 0
    while i < len(lines):
        m = FUNC.match(lines[i])
        if not m:
            top[i] = lines[i]
            i += 1
            continue
        j = i
        if not re.search(r'[})]\s*$', lines[i]):
            j = i + 1
            while j < len(lines) and lines[j] not in (
                    m.group(1) + '}', m.group(1) + ')'):
                j += 1
        out.append((m.group(2), i + 1, lines[i:j + 1]))
        i = j + 1
    out.append(('', 1, top))
    return out


def commands(line):
    """(position, word, depth) for each word in command position; depth > 0
    is inside `$( )` or `( )`. Text in quotes is skipped, a substitution in
    double quotes is not."""
    out, stack, i, start = [], ['n'], 0, True
    while i < len(line):
        c = line[i]
        if stack[-1] == 's':
            if c == "'":
                stack.pop()
            i += 1
            continue
        if c == '\\':
            i, start = i + 2, False
            continue
        if line.startswith('$(', i) and not line.startswith('$((', i):
            stack.append('n')
            i, start = i + 2, True
            continue
        if stack[-1] == 'd':
            if c == '"':
                stack.pop()
            i += 1
            continue
        if c in '"\'':
            stack.append('d' if c == '"' else 's')
            start = False
        elif c == '#' and (i == 0 or line[i - 1] in ' \t;'):
            break
        elif c == '(':
            stack.append('n')
            start = True
        elif c == ')':
            if len(stack) > 1:
                stack.pop()
                start = False
            else:
                start = True        # a case pattern
        elif c in ';&|{!':
            start = True
        elif c not in ' \t':
            m = WORD.match(line, i)
            if m and start:
                word = m.group()
                after = line[m.end():m.end() + 1]
                if after not in ('=', '[', '+', '/', '-', '.', ':'):
                    out.append((i, word, len(stack) - 1))
                    start = word in BEFORE
                else:
                    # An assignment before a command keeps the position.
                    rest = re.match(r'\w+\+?=(?:"[^"$]*"|[^\s;"$]*)\s', line[i:])
                    start = bool(rest)
                    if rest:
                        i += rest.end()
                        continue
                i = m.end()
                continue
            start = False
        i += 1
    return out


def faults(files):
    bodies, calls = [], {}
    for path, text in files:
        for name, first, lines in functions(path, text):
            lines = ['' if x.lstrip().startswith('#') else x for x in lines]
            got = [commands(x) for x in lines]
            bodies.append((path, name, first, lines, got))
            if name:
                calls.setdefault(name, set()).update(
                    w for row in got for _p, w, d in row if d == 0)
    names = set(calls)

    def reach(targets):
        found = set(targets)
        while True:
            more = {n for n, c in calls.items() if n not in found and c & found}
            if not more:
                return found
            found |= more

    opens, single = reach(OPENERS), reach(SINGLE)
    keeps = set()
    for _p, name, _f, lines, _c in bodies:
        for text in lines:
            for m in re.finditer(r'\w*_(?:view|VIEW)="?\$\{?(\d)', text):
                keeps.add((name, int(m.group(1))))
    here = {(p, n) for p, n, *_rest in bodies}

    for path, name, first, lines, got in bodies:
        spoiled = held = ''
        own = set()
        for off, text in enumerate(lines):
            where = f'{path}:{first + off}'
            if not text:
                continue
            for rule, what in ((CUT, 'is cut into folder and name'),
                               (WRITE, 'is written to or locked'),
                               (SHOW, 'is printed')):
                if rule.search(text) and not (
                        rule is WRITE and (held or 'wz_open' in text)):
                    yield f'{where}: 2: a view {what}'
            m = re.match(r'\s*(?:local|declare|typeset)\b(.*)', text)
            if m:
                own.update(re.findall(r'(\w+_(?:view|VIEW))\b', m.group(1)))
            for var in re.findall(r'(?:^|[\s;&])(\w+_(?:view|VIEW))=', text):
                if name and var not in own:
                    yield f'{where}: 5: {var} is set and not local'
            # A call takes effect after its arguments are read.
            marks = [(p + (0 if w in OPENERS else ARGS.match(
                text[p + len(w):]).end() + len(w)), 'call', w)
                for p, w, d in got[off] if d == 0]
            marks += [(m.start(), 'use', '') for m in
                      re.finditer(r'\$\{?_WZ_PATH\b', text)]
            for pos, kind, word in sorted(marks):
                if kind == 'use':
                    if spoiled:
                        yield (f'{where}: 3: $_WZ_PATH is read after '
                               f'{spoiled}, which opens or closes a view')
                        spoiled = ''
                    continue
                if word in GIVERS:
                    spoiled = ''
                elif word in opens and word not in OPENERS:
                    spoiled = word
                if word == 'wz_open':
                    held = 'wz_open'
                elif word == 'wz_close':
                    held = ''
                elif held and word in single:
                    yield f'{where}: 4: {word} uses wz_open inside wz_open'
            for pos, word, _depth in got[off]:
                if word not in names or word in ('wz_view', 'wz_view_scan'):
                    continue
                args = ARGS.match(text[pos + len(word):]).group()
                parts = re.findall(r'"[^"]*"|[^\s"]+', args)
                for n, part in enumerate(parts, 1):
                    if ARG.fullmatch(part) and (word, n) not in keeps:
                        yield (f'{where}: 1: {word} gets a view and does not '
                               f'keep it in a _view variable')
                    elif (word, n) in keeps and not ARG.fullmatch(part) \
                            and (path, word) in here:
                        yield (f'{where}: 6: {word} keeps argument {n} as a '
                               f'view and gets {part}')


def main(paths):
    files = []
    for path in paths:
        with open(path, encoding='utf-8') as handle:
            files.append((path, handle.read()))
    found = list(faults(files))
    for line in found:
        print(line)
    return 1 if found else 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
