"""The versions of a ticket's regression risk that a person must see before
the plan is approved (control-enforcement, slice E4, task 5.10). Managed
deployments only.

A worker can record a risk and then write it again in milder words. The plan
then shows the mild version and nothing says that there was another one. The
pipeline keeps every version in the ticket's manifest (`regression_risks`,
`lib/regression-risk.sh`); the request for an approval carries each one that
is not the plan's own, and an approval counts only while it carried all of
them (`facts.Recorder`).

The manifest is a worker's file: a worker that deletes an entry from it, or
never records one, is not seen here.

`section` gives the same text as `regression_risk_body` in the script, so
that both know a version by the same hash; a test holds the two equal.
"""

import hashlib
import re
from collections import namedtuple

try:
    from . import content_id as cid
except ImportError:  # run as a plain script
    from fleetd import content_id as cid

#: More versions than this, or more text, and nobody can be asked.
MAX_VERSIONS = 50
MAX_BYTES = cid.DISPLAY_LIMIT

#: `versions`: [(hash, text or None)], the oldest first; None for a text the
#: manifest does not keep, or keeps with another hash. `unread`: the manifest
#: cannot be read. `aside`: a risk stands in a section of notes.md that is no
#: part of the plan. `too_many`: over the limits.
Risks = namedtuple('Risks', 'versions unread aside too_many')

_HEADING = re.compile(rb' ? ? ?(##+)[ \t]')
_SPACE = re.compile(rb'[ \t]+')
_FIXED = (
    re.compile(rb'\*\*Status:\*\* ?(UNACKNOWLEDGED|ACKNOWLEDGED)\Z'),
    re.compile('→ Edit this file and change Status to `ACKNOWLEDGED` before '
               'running `/ticket-implement [A-Za-z{}-]+[0-9]*`\\.\\Z'
               .encode()),
    re.compile('→ A person acknowledges this from a terminal: `bash '
               '~/\\.claude/skills/lib/regression-ack\\.sh '
               '[A-Za-z{}-]+[0-9]*`\\. An edit here does not\\.\\Z'
               .encode()),
)
_HASH = re.compile(r'[0-9a-f]{64}\Z')


def section(notes):
    """The text of every Regression Risk section of `notes` (bytes), or None
    when there is none."""
    level, inside, found, out = 0, False, False, []
    for line in notes.replace(b'\r', b'').split(b'\n'):
        heading = _HEADING.match(line)
        if heading:
            this = len(heading.group(1))
            if b'regression risk' in line.lower():
                level, inside, found = this, True, True
                continue
            if inside and this <= level:
                inside = False
        if not inside:
            continue
        line = _SPACE.sub(b' ', line)
        line = line[1:] if line.startswith(b' ') else line
        line = line[:-1] if line.endswith(b' ') else line
        if line and not any(fixed.match(line) for fixed in _FIXED):
            out.append(line)
    return b'\n'.join(out) if found else None


def digest(text):
    return None if text is None else hashlib.sha256(text).hexdigest()


def _plan_part(notes):
    """`notes` without the text of the sections a person does not approve."""
    found = cid.split_sections(notes)
    if not found.ok:
        return notes
    return found.preamble + b''.join(
        data for name, data in found.sections
        if name not in cid.NOTES_EXCLUDED)


def recorded(manifest):
    """{hash: text or None} of the manifest's versions, the oldest first, or
    None when it has no readable list of them."""
    if not isinstance(manifest, dict):
        return None
    rows = manifest.get('regression_risks')
    rows = [] if rows is None else rows
    if not isinstance(rows, list):
        return None
    out = {}
    for row in rows:
        name = row.get('risk') if isinstance(row, dict) else None
        if not isinstance(name, str) or not _HASH.match(name):
            return None
        body = row.get('body')
        try:
            data = body.encode('utf-8') if isinstance(body, str) else None
        except UnicodeEncodeError:
            data = None
        out[name] = data if digest(data) == name else out.get(name)
    return out


def of(manifest, notes):
    """The `Risks` of a ticket. `notes`: notes.md as bytes, or None."""
    notes = notes or b''
    own = digest(section(_plan_part(notes)))
    aside = digest(section(notes)) != own
    found = recorded(manifest)
    if found is None:
        return Risks((), True, aside, False)
    versions = tuple((name, text) for name, text in found.items()
                     if name != own)
    return Risks(versions, False, aside, (
        len(versions) > MAX_VERSIONS
        or sum(len(text or b'') for _, text in versions) > MAX_BYTES))


def ext(risks):
    """What a request says of them: `risks` (None: not readable), each with
    whether its text is shown, and `risk_aside`."""
    return {'risks': None if risks.unread else [
                {'risk': name, 'text': text is not None}
                for name, text in risks.versions],
            'risk_aside': risks.aside}


def carried(request_ext, risks):
    """Whether a request with `request_ext` showed every version there is
    now. A list that cannot be read now is covered by a request that said
    the same; else the caller cannot tell: None."""
    had = (request_ext or {}).get('risks')
    if risks.unread:
        return True if had is None and 'risks' in (
            request_ext or {}) else None
    names = {row.get('risk') for row in had or () if isinstance(row, dict)}
    return all(name in names for name, _text in risks.versions)
