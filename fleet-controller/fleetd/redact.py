"""Secrets out of a worker's words before fleetd sends them on
(control-enforcement, slice E2d): to the chat, the tracker, the decision
ledger's shown text, a log or the dashboard.

The patterns of the observer and of `human-hold-parse.sh`, and the values of
fleetd's own secret environment variables. It finds what it knows the shape
of, no more: a person who reads worker text must still not trust it.
"""

import os
import re

try:
    from . import observer
except ImportError:  # run as a plain script
    from fleetd import observer

MASK = '<redacted>'

_PATTERNS = (
    re.compile(r'gh[pousr]_[A-Za-z0-9]{20,}'),
    re.compile(r'github_pat_[A-Za-z0-9_]{20,}'),
    re.compile(r'xox[a-z]-[A-Za-z0-9-]+'),
    re.compile(r'sk-[A-Za-z0-9_-]{20,}'),
    re.compile(r'AKIA[0-9A-Z]{16}'),
    re.compile(r'eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}'),
)
_NAMED = re.compile(
    r'(?i)((?:api[_-]?key|access[_-]?key|token|secret|password|'
    r'passwd|passphrase|pwd|credential)'
    r'[\'"]?\s*[:=]\s*|authorization[\'"]?\s*[:=]\s*[\'"]?'
    r'(?:basic|bearer)\s+)([^\s,;]{6,})')
#: "Which token: production or staging?" is a question. Words of one case, or
#: with a capital in front, and no longer than a word is.
_WORDS = re.compile(
    r'[(\'"]*(?:[A-Z]?[a-z]+|[A-Z]+)(?:[-/_.](?:[A-Z]?[a-z]+|[A-Z]+))*'
    r'[)\'".:?!]*\Z')
_WORDS_LIMIT = 20
_VALUE_NAME = re.compile(r'(TOKEN|KEY|SECRET|PASSWORD)$')
#: A shorter value is a piece of many words.
_VALUE_MIN = 8


def _named(found):
    value = found.group(2)
    if (len(value) <= _WORDS_LIMIT and _WORDS.match(value)
            # An assignment is no question, and a password can be a word.
            and not re.search('=|pass|pwd', found.group(1), re.I)
            # `client_secret: x` is a setting, `which secret: x` is not.
            and found.string[max(found.start() - 1, 0):found.start()]
            not in ('_', '-')):
        return found.group(0)
    return found.group(1) + MASK


def redact_lines(text):
    """(text, hidden) for a text of several lines. With no secret in it the
    text comes back as it is, control characters too, and `hidden` is 0: it
    has the hash of the original. Else the masked text, in which a character
    that cannot be printed is a space, and how many masks it has got."""
    text = str(text)
    plain = ''.join(c if c.isprintable() or c in '\n\t' else ' '
                    for c in text)
    masked = _mask(plain)
    if masked == plain:
        return text, 0
    return masked, max(1, masked.count(MASK) - plain.count(MASK))


def redact(text):
    """`text` with `MASK` for each secret found, on one line. Give it the
    whole text: a secret that was cut is not found."""
    return _mask(''.join(c if c.isprintable() else ' ' for c in str(text)))


def _mask(text):
    text = observer._redact(text, sorted(
        {value for name, value in os.environ.items()
         if len(value) >= _VALUE_MIN and _VALUE_NAME.search(name)},
        key=len, reverse=True))
    for pattern in _PATTERNS:
        text = pattern.sub(MASK, text)
    return _NAMED.sub(_named, text)
