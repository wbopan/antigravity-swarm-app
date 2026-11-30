"""English verb helpers for tool rows (tools.py): inflecting a model-written summary ("check
skills" → "Checked skills"), cutting text at a word, quoting, and reading timers and cron
schedules as words.

Standard library only, Python 3.9 (the work Mac's system Python).
"""

import re

MAX = 80  # characters before a phrase is cut at a word boundary

# Past tense and -ing form of verbs agy's models open a summary with ("check …", "run …").
IRREGULAR = {
    "be": ("was", "being"), "begin": ("began", "beginning"), "bring": ("brought", "bringing"),
    "build": ("built", "building"), "buy": ("bought", "buying"), "catch": ("caught", "catching"),
    "choose": ("chose", "choosing"), "do": ("did", "doing"), "draw": ("drew", "drawing"),
    "dig": ("dug", "digging"), "feed": ("fed", "feeding"), "find": ("found", "finding"),
    "get": ("got", "getting"), "give": ("gave", "giving"), "go": ("went", "going"),
    "hold": ("held", "holding"), "keep": ("kept", "keeping"), "know": ("knew", "knowing"),
    "lay": ("laid", "laying"), "lead": ("led", "leading"), "leave": ("left", "leaving"),
    "let": ("let", "letting"), "make": ("made", "making"), "put": ("put", "putting"),
    "read": ("read", "reading"), "rebuild": ("rebuilt", "rebuilding"), "redo": ("redid", "redoing"),
    "rerun": ("reran", "rerunning"), "reread": ("reread", "rereading"), "resend": ("resent", "resending"),
    "rewrite": ("rewrote", "rewriting"), "run": ("ran", "running"), "see": ("saw", "seeing"),
    "seek": ("sought", "seeking"), "send": ("sent", "sending"), "set": ("set", "setting"),
    "shut": ("shut", "shutting"), "sleep": ("slept", "sleeping"), "spin": ("spun", "spinning"),
    "split": ("split", "splitting"), "take": ("took", "taking"), "tell": ("told", "telling"),
    "think": ("thought", "thinking"), "understand": ("understood", "understanding"),
    "undo": ("undid", "undoing"), "upset": ("upset", "upsetting"), "wake": ("woke", "waking"),
    "write": ("wrote", "writing"),
}

# Regular verbs that double their last consonant (stop → stopped, scan → scanning).
DOUBLING = set("""
    ban chat drop grab grep jot log map nab nag plan plot pin pop prep prod rip rub scan ship
    shop skim skip slim snap spot stab stop strip swap tag tap trim tug wrap zip submit commit
    refer transfer unzip unwrap
""".split())

# Regular verbs a summary opens with. A first word not here (or in IRREGULAR) is not inflected.
REGULAR = set("""
    add adjust align analyze annotate append apply archive ask assemble assess audit backfill
    backup benchmark bisect block bootstrap bump calculate call cancel capture change check clean
    clear click clone close collect compare compile complete compute configure confirm connect
    convert copy count crawl create curl debug decode delete deploy detect diagnose diff disable
    download dump edit enable enumerate estimate evaluate examine execute expand export extract
    fetch fill filter finalize fix flush follow force format generate gather grade handle hash
    identify import index initialize inspect install investigate join kill label launch list
    load locate look measure merge migrate monitor mount move navigate note notify observe open
    parse patch pause peek ping poll post prepare prerender preview print probe profile prune pull
    push query queue re-check recheck re-run record recover refresh register reload remove rename
    render reorder repair replace reply report reproduce request rerender reset resize resolve
    restart restore resume retry return review revert sample save scaffold schedule score
    scroll search select serve show simulate smoke-test sort start stash stat stream submit sum
    summarize switch sync tail terminate test touch trace track train transcribe trigger truncate
    try tune type uncomment uninstall unlock unpack update upgrade upload validate verify view
    visit wait walk watch fix full-verify re-verify reverify
""".split()) | DOUBLING

# Verbs that rarely read as nouns, so "… and <verb>" starts a second action ("verify md5s and find
# the scripts"). Anything else after "and" stays as written ("check tasks and queue capacity").
AFTER_AND = set("""
    analyze apply audit build check clean collect compare compute confirm convert create delete deploy
    download extract fetch find generate get inspect install investigate kill launch locate make
    measure merge open parse prepare pull push read remove rename rerun restart retry run save
    send show start submit summarize upload validate verify write
""".split())


def _past(verb):
    if verb in IRREGULAR:
        return IRREGULAR[verb][0]
    if verb in DOUBLING:
        return verb + verb[-1] + "ed"
    if verb.endswith("e"):
        return verb + "d"
    if re.search(r"[^aeiou]y$", verb):
        return verb[:-1] + "ied"
    return verb + "ed"


def _ing(verb):
    if verb in IRREGULAR:
        return IRREGULAR[verb][1]
    if verb in DOUBLING:
        return verb + verb[-1] + "ing"
    if verb.endswith("ie"):
        return verb[:-2] + "ying"
    if verb.endswith("e") and not verb.endswith(("ee", "ye", "oe")):
        return verb[:-1] + "ing"
    return verb + "ing"


def _form(word, form):
    """`word` ("re-run", "full-verify") in `form` ("past" or "ing"); None when it is not a verb."""
    low = word.lower()
    if low not in IRREGULAR and low not in REGULAR:
        head, _, tail = low.rpartition("-")
        if head and (tail in IRREGULAR or tail in REGULAR):
            return head + "-" + (_past(tail) if form == "past" else _ing(tail))
        return None
    return _past(low) if form == "past" else _ing(low)


def inflect(summary, form):
    """An imperative summary ("check skills and CLI tools") in another form ("Checked skills and
    CLI tools"). The verbs of a list at its start change together ("extract, trim, and copy …"),
    as does a clear verb after "and" or "then". None when the summary does not open with a verb."""
    words = summary.split(" ")
    if not words or _form(words[0].rstrip(","), form) is None:
        return None
    out = []
    leading = True  # still in the list of verbs the summary opens with
    for i, w in enumerate(words):
        core = w.rstrip(",;")
        tail = w[len(core):]
        prev = words[i - 1].lower() if i else ""
        changed = None
        if i == 0:
            changed = _form(core, form)
        elif leading and (words[i - 1].endswith(",") or prev in ("and", "or", "&")):
            changed = _form(core, form)
        elif prev == "then" or (prev == "and" and core.lower() in AFTER_AND):
            changed = _form(core, form)
        if changed is None:
            if core.lower() not in ("and", "or", "&"):
                leading = False
            out.append(w)
        else:
            out.append(changed + tail)
    text = " ".join(out)
    return text[0].upper() + text[1:]


def clip(text, n=MAX):
    """Cut at a word boundary, closing an open quote."""
    text = " ".join(str(text).split())
    if len(text) <= n:
        return text
    cut = text[:n].rsplit(" ", 1)[0] if " " in text[:n] else text[:n]
    # Text without spaces (Chinese) cuts anywhere, not at a space far back.
    if len(cut) < n * 0.7:
        cut = text[:n]
    cut = cut.rstrip(",;:-/ ")
    if cut.count('"') % 2:
        return cut + '…"'
    return cut + "…"


def quote(text, n=50):
    """Free text in double quotes; text that already carries its own quotes stays as written."""
    text = str(text).strip()
    if '"' in text:
        return clip(text, n)
    return '"%s"' % clip(text, n)


def _num(v):
    try:
        return int(v)
    except (TypeError, ValueError):
        return None


def _span(seconds):
    s = _num(seconds) or 0
    if s >= 3600 and s % 3600 == 0:
        h = s // 3600
        return "%d hour%s" % (h, "" if h == 1 else "s")
    m = max(1, round(s / 60)) if s >= 60 else 0
    if m:
        return "%d minute%s" % (m, "" if m == 1 else "s")
    return "%d second%s" % (s, "" if s == 1 else "s")


def cron_words(expr):
    f = str(expr or "").split()
    if len(f) != 5:
        return 'on schedule "%s"' % expr
    mi, h, dom, mon, dow = f
    rest_all = dom == "*" and mon == "*" and dow == "*"
    m = re.fullmatch(r"\*/(\d+)", mi)
    if m and h == "*" and rest_all:
        n = int(m.group(1))
        return "every minute" if n == 1 else "every %d minutes" % n
    if mi == "*" and h == "*" and rest_all:
        return "every minute"
    m = re.fullmatch(r"\*/(\d+)", h)
    if mi.isdigit() and m and rest_all:
        n = int(m.group(1))
        return "every hour" if n == 1 else "every %d hours" % n
    if mi.isdigit() and h == "*" and rest_all:
        return "every hour"
    if mi.isdigit() and h.isdigit() and rest_all:
        return "daily at %02d:%02d" % (int(h), int(mi))
    return 'on schedule "%s"' % expr


def _tag(prompt):
    """The [label] a scheduled prompt opens with, if any."""
    m = re.match(r"\s*\[([^\]\n]{1,40})\]", str(prompt or ""))
    return m.group(1).strip() if m else ""
