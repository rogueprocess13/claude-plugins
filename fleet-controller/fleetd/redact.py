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
#: Six characters at least: "Which token: left or right?" is a question.
_NAMED = re.compile(
    r'(?i)((?:api[_-]?key|token|secret|password|credential)[\'"]?\s*[:=]\s*)'
    r'[^\s,;]{6,}')
_VALUE_NAME = re.compile(r'(TOKEN|KEY|SECRET|PASSWORD)$')


def redact(text):
    """`text` with `MASK` for each secret found. Give it the whole text: a
    secret that was cut is not found."""
    text = ''.join(c if c.isprintable() else ' ' for c in str(text))
    text = observer._redact(text, sorted(
        {value for name, value in os.environ.items()
         if value and _VALUE_NAME.search(name)}, key=len, reverse=True))
    for pattern in _PATTERNS:
        text = pattern.sub(MASK, text)
    return _NAMED.sub(lambda m: m.group(1) + MASK, text)
