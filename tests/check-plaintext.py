#!/usr/bin/env python3
"""Every QML Text that shows computed text must be Text.PlainText.

Qt's default is AutoText: a sampled name that looks like HTML (a process,
an app, a drive model, an event message) would be rendered as rich text,
and an <img> in it becomes a network request. Only a Text whose text is a
single string literal may keep the default. Prints the offenders, one
FILE:LINE each, and exits 1 when there are any.

Usage: check-plaintext.py FILE...
"""
import re
import sys

LITERAL = re.compile(r'"(?:[^"\\]|\\.)*"\s*(?:;.*|\}.*)?')


def offenders(path):
    src = open(path, encoding='utf-8').read()
    for m in re.finditer(r'^ *Text \{', src, re.M):
        end, depth = m.end(), 1
        while depth and end < len(src):
            depth += (src[end] == '{') - (src[end] == '}')
            end += 1
        block = src[m.start():end]
        text = re.search(r'\btext:\s*(.*)', block)
        if 'Text.PlainText' in block or (text and LITERAL.fullmatch(text.group(1))):
            continue
        yield '%s:%d' % (path.rsplit('/', 1)[-1], src.count('\n', 0, m.start()) + 1)


found = [o for path in sys.argv[1:] for o in offenders(path)]
if found:
    print('\n'.join(found))
sys.exit(1 if found else 0)
