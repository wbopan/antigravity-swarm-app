"""How a tool step reads in one row: an icon, a short action and the one detail that tells you
what the step is about.

    [icon] Read  app.js, lines 120–180
    [icon] Searched the web  "swift concurrency"

`row()` returns {"icon", "act": [doing, done], "detail"}. `act` is a verb phrase of two or three
words, in the -ing form while the step runs and the past tense once it has finished; `detail` is
the key argument (a file, a query, a command, a date range), possibly empty. Built-in tools carry
a Material Symbol name; MCP tools carry "extension".

Every built-in agy and Claude Code tool has an entry; an MCP tool can get one in `MCP`. Anything
else falls back to a verb found in its name.

Standard library only, Python 3.9 (macOS's system Python).
"""

import os
import re

from phrases import _ing, _past, IRREGULAR, REGULAR, inflect, clip, quote, cron_words, _span, _tag, _num

ACT_MAX = 40
# The app ellipsizes to the width it has; this only bounds the payload.
DETAIL_MAX = 200
MONTHS = "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec".split()


# ---- helpers ----------------------------------------------------------------

def A(verb, rest=""):
    """("read", "chat") → ("Reading chat", "Read chat"). `verb` may be "sign in" (first word inflects)."""
    head, _, more = verb.partition(" ")
    tail = " ".join(x for x in (more, rest) if x)
    tail = (" " + tail) if tail else ""
    return _ing(head).capitalize() + tail, _past(head).capitalize() + tail


def J(*parts):
    """The non-empty parts, joined with commas."""
    return ", ".join(str(p) for p in parts if p not in (None, "", [], {}))


def q(v, n=40):
    return quote(v, n) if v not in (None, "") else ""


def s(v, n=40):
    """A short scalar as text ("" for nothing, lists joined)."""
    if v in (None, "", [], {}):
        return ""
    if isinstance(v, (list, tuple)):
        v = ", ".join(str(x) for x in v if x not in (None, ""))
    return clip(str(v), n)


def day(v):
    """"2026-11-25" or an ISO time → "Nov 25"; words like "today" stay as written."""
    t = str(v or "").strip()
    m = re.match(r"(\d{4})-(\d{2})-(\d{2})(?:[T ](\d{2}):(\d{2}))?", t)
    if not m:
        return t
    out = "%s %d" % (MONTHS[int(m.group(2)) - 1], int(m.group(3)))
    if m.group(4) and (m.group(4), m.group(5)) != ("00", "00"):
        out += " %s:%s" % (m.group(4), m.group(5))
    return out


def span(start, end=None):
    a, b = day(start), day(end)
    if a and b:
        return a if a == b else "%s – %s" % (a, b)
    if a:
        return "from " + a
    if b:
        return "until " + b
    return ""


def last(n, what):
    n = _num(n)
    return ("last %d %s" % (n, what)) if n else ""


def count(v, what):
    n = len(v) if isinstance(v, (list, tuple)) else _num(v)
    if not n:
        return ""
    return "%d %s%s" % (n, what, "" if n == 1 else "s")


def host(url):
    u = re.sub(r"^[a-z]+://", "", str(url or ""))
    u = u.split("?")[0].split("#")[0].rstrip("/")
    return u if len(u) <= 48 else u.split("/")[0]


def fname(path):
    return os.path.basename(str(path or "").rstrip("/"))


def cmd(text, n=60):
    """A command line on one row."""
    return clip(" ".join(str(text or "").split()), n)


def at(node):
    return (" on " + str(node)) if node else ""


def member(name):
    name = str(name or "").strip()
    return name if name.startswith("@") or not name else "@" + name


# ---- MCP tools ----------------------------------------------------------------
# Rows for particular MCP tools: tool → f(args) → ((doing, done), detail). Keep each to what a person
# would want to see on one row. Tools without an entry get a row from guess().
MCP = {}


def guess(tool, server=""):
    """A tool not in any table: the verb in its name first ("things_find_tasks" → "Found tasks")."""
    words = [w for w in str(tool).lower().split("_") if w]
    prefix = str(server or "").lower().split("_")[-1].split("-")[-1]
    if len(words) > 1 and words[0] in (prefix, "mcp"):
        words = words[1:]
    if words and words[-1] == "status":
        return A("check", " ".join(words[:-1]) or "status")
    for i, w in enumerate(words):
        if w in IRREGULAR or w in REGULAR or w == "exec" or w == "get":
            rest = " ".join(words[:i] + words[i + 1:])
            if w == "get":
                return A("fetch", rest)
            return A("run" if w == "exec" else w, rest)
    return A("call", str(tool))


def _first_scalar(a):
    if not isinstance(a, dict):
        return ""
    for k in ("query", "q", "keyword", "name", "title", "path", "url", "id"):
        v = a.get(k)
        if isinstance(v, (str, int)) and str(v).strip():
            return q(v) if k in ("query", "q", "keyword", "title") else s(v, 40)
    return ""


def mcp_row(server, tool, args):
    a = args if isinstance(args, dict) else {}
    icon = "extension"
    f = MCP.get(tool)
    if f:
        try:
            act, detail = f(a)
            return icon, act, detail
        except Exception:
            pass
    detail = _first_scalar(a)
    if server:
        detail = J(detail, "on " + str(server).split("_")[-1])
    return icon, guess(tool, server), detail


# ---- built-in agy tools -----------------------------------------------------

def _summary_act(summary, verb="run", obj="a command"):
    """A model-written summary as the whole row ("Rendered web screenshots"), or verb + summary."""
    t = " ".join(str(summary or "").split())
    if not t:
        return A(verb, obj), ""
    doing, done = inflect(t, "ing"), inflect(t, "past")
    if doing and done:
        # The verb is the action, the rest of the summary the detail: "Checked" + "skills and CLI tools".
        d0, _, rest = doing.partition(" ")
        d1, _, _ = done.partition(" ")
        return (d0, d1), rest
    return A(verb), t


def _read(a, summary):
    path = str(a.get("Path") or "")
    m = re.search(r"\.system_generated/steps/(\d+)/output\.txt$", path)
    if m:
        return A("read", "output"), "of step " + m.group(1)
    if re.search(r"\.system_generated/logs/transcript", path):
        return A("read", "its transcript"), ""
    name = fname(path) if path else (summary or "a file")
    start, end = _num(a.get("StartLine")), _num(a.get("EndLine"))
    if start and end and start <= 1:
        return A("read"), "%s, first %d lines" % (name, end)
    if start and end:
        return A("read"), "%s, lines %d–%d" % (name, start, end)
    if start and start > 1:
        return A("read"), "%s, from line %d" % (name, start)
    return A("read"), name


def builtin_row(tool, verb, summary, a, post):
    """(icon, act, detail) for agy's own tools; None when `tool` is not one."""
    t = " ".join(str(summary or "").split())
    if tool == "run_command":
        if verb == "Canceled":
            doing = inflect(t, "ing") if t else None
            stopped = "Stopped " + (doing[0].lower() + doing[1:] if doing else "a command")
            return "terminal", (stopped, stopped), ""
        act, detail = _summary_act(t or a.get("toolSummary"))
        return "terminal", act, detail
    if tool == "read_file":
        act, detail = _read(a, t)
        return "description", act, detail
    if tool == "edit_file":
        return "edit", A("edit"), fname(a.get("Path")) or t
    if tool == "write_file":
        f = fname(a.get("Path")) or t
        if a.get("Append"):
            return "edit", ("Appending to", "Appended to"), f
        if verb == "Edited" or a.get("Overwrite"):
            return "edit", A("rewrite"), f
        return "note_add", A("create"), f
    if tool == "search_web":
        where = a.get("domain")
        return "travel_explore", A("search", where or "the web"), q(a.get("query") or a.get("Query") or t)
    if tool == "search_marketplace":
        return "storefront", A("search", "the marketplace"), J(*[q(x, 30) for x in (a.get("queries") or []) if x][:3])
    if tool == "read_url":
        return "globe", A("read"), host(a.get("Url") or a.get("url") or t)
    if tool == "execute_url":
        return "globe", A("open"), host(a.get("Url") or a.get("url") or t)
    if tool == "webview_browser":
        act, detail = _summary_act(a.get("intention") or "", "use", "the browser")
        return "web", act, detail
    if tool == "read_board":
        m = re.match(r"(\d+) messages? from board \((#[^)]*)\)", t)
        return "forum", A("read", "the board"), (m.group(2) if m else "")
    if tool == "swarm_wait":
        what = "mentions" if a.get("mentions_only") or "@mentions" in t else "board messages"
        since = a.get("since")
        return "hourglass_empty", ("Waiting for " + what, "Waited for " + what), ("after #%s" % since) if since not in (None, "") else ""
    if tool == "post_message":
        body = str(post or a.get("text") or "")
        to = re.match(r"\s*(@[\w.#-]+)", body)
        where = to.group(1) if to else "the board"
        text = re.sub(r"^\s*(?:@[\w.#-]+[ \t]*)+", "", body)
        return "send", ("Posting to " + where, "Posted to " + where), clip(" ".join(str(a.get("title") or "").split()) or text, DETAIL_MAX)
    if tool == "send_message":
        who = re.sub(r"\s*\([^)]*\)$", "", t) or "an agent"
        if who == "Parent Agent":
            who = "the parent agent"
        return "send", A("message", who), clip(str(a.get("Message") or a.get("message") or a.get("text") or ""), DETAIL_MAX)
    if tool == "swarm":
        action = a.get("action") or ""
        who = member(a.get("name") or re.sub(r"^worker\s+", "", t))
        if action == "add":
            return "person_add", A("start"), J(who, q(a.get("title"))) if a.get("title") else who
        if action == "kill":
            return "person_remove", A("stop"), who
        if action == "status":
            return "hive", A("check", "the swarm"), ""
        if action == "models":
            return "hive", A("list", "models"), ""
        if action == "progress":
            return "checklist", A("update", "progress"), s(a.get("title"), 80)
        if action == "title":
            return "hive", A("rename", "the swarm"), q(a.get("title"))
        if action == "model":
            model = re.sub(r"\s*\([\w.-]+\)$", "", t.split(" to ", 1)[-1]) if " to " in t else s(a.get("model"))
            return "hive", A("switch", who), ("to " + model) if model else ""
        return "hive", A("update", "the swarm"), ""
    if tool == "read_conversation":
        return "forum", A("read", "the conversation of"), member(a.get("agent"))
    if tool == "invoke_subagent":
        return "robot_2", A("start", "subagent"), q(a.get("Role") or a.get("TypeName"))
    if tool == "manage_subagents":
        return "robot_2", A("list", "subagents"), ""
    if tool == "manage_task":
        action = str(a.get("Action") or "").lower()
        if action == "list":
            n = _num(t.split(" ")[0]) if t else None
            if n == 0:
                return "task_alt", ("Listing background tasks", "Found no background tasks"), ""
            return "task_alt", A("list", "background tasks"), (str(n) if n else "")
        if action == "kill":
            return "task_alt", A("stop", "background task"), q(t)
        return "task_alt", ("Checking on background task", "Checked on background task"), q(t)
    if tool == "schedule":
        tag = _tag(a.get("Prompt"))
        if a.get("CronExpression"):
            return "alarm", A("repeat", q(tag)) if tag else A("repeat", "a prompt"), cron_words(a["CronExpression"])
        return "alarm", ("Waking up in", "Woke up after"), J(_span(a.get("DurationSeconds")), q(tag))
    if tool == "update_steps":
        steps = [x for x in (a.get("steps") or []) if isinstance(x, dict)] if isinstance(a.get("steps"), list) else []
        done = sum(1 for x in steps if x.get("status") == "done")
        now_ = next((str(x.get("title") or "") for x in steps if x.get("status") == "in_progress"), "")
        detail = J("%d of %d done" % (done, len(steps)) if steps else "", q(now_, 60) if now_ else "")
        return "checklist", A("update", "steps"), detail
    if tool == "enter_plan_mode":
        return "map", A("switch", "to planning"), ""
    if tool == "exit_plan_mode":
        return "map", A("propose", "a plan"), ""
    if tool == "ask_question":
        qs = a.get("questions") if isinstance(a.get("questions"), list) else []
        first = qs[0].get("question") if qs and isinstance(qs[0], dict) else a.get("question")
        return "help", A("ask"), q(first, 60)
    if tool == "list_resources":
        return "extension", A("list", "resources"), str(a.get("ServerName") or "").split("_")[-1]
    if tool == "list_plugin_accounts":
        return "extension", A("list", "plugin accounts"), ""
    return None


# ---- Claude Code's own tools -------------------------------------------------

def _claude_read(a):
    name = fname(a.get("file_path")) or "a file"
    off, lim = _num(a.get("offset")), _num(a.get("limit"))
    if off and lim:
        return A("read"), "%s, lines %d–%d" % (name, off, off + lim - 1)
    if lim:
        return A("read"), "%s, first %d lines" % (name, lim)
    return A("read"), name


def claude_row(tool, a):
    """(icon, act, detail) for Claude Code's built-in tools; None when `tool` is not one."""
    if tool == "Bash":
        desc = " ".join(str(a.get("description") or "").split())
        if desc:
            act, detail = _summary_act(desc)
            return "terminal", act, detail or cmd(a.get("command"))
        return "terminal", A("run", "a command"), cmd(a.get("command"))
    if tool == "BashOutput":
        return "terminal", A("check", "a background command"), ""
    if tool in ("KillShell", "KillBash"):
        return "terminal", A("stop", "a background command"), ""
    if tool == "Read":
        act, detail = _claude_read(a)
        return "description", act, detail
    if tool in ("Edit", "MultiEdit", "NotebookEdit"):
        return "edit", A("edit"), fname(a.get("file_path") or a.get("notebook_path"))
    if tool == "Write":
        return "note_add", A("write"), fname(a.get("file_path"))
    if tool == "Grep":
        return "search", A("search", "code"), J(q(a.get("pattern")), fname(a.get("path")))
    if tool == "Glob":
        return "search", A("find", "files"), J(q(a.get("pattern")), fname(a.get("path")))
    if tool == "WebSearch":
        return "travel_explore", A("search", "the web"), q(a.get("query"))
    if tool == "WebFetch":
        return "globe", A("read"), host(a.get("url"))
    if tool in ("Agent", "Task"):
        return "robot_2", A("start", "subagent"), q(a.get("description") or a.get("subagent_type"))
    if tool == "Skill":
        return "extension", A("use", "a skill"), s(a.get("skill") or a.get("command"), 40)
    if tool == "ToolSearch":
        return "extension", A("look", "up tools"), q(a.get("query"))
    if tool in ("ExitPlanMode", "EnterPlanMode"):
        return "map", A("propose", "a plan") if tool == "ExitPlanMode" else A("switch", "to planning"), ""
    if tool in ("ScheduleWakeup", "CronCreate"):
        return "alarm", A("schedule", "a wakeup"), ""
    if tool == "Monitor":
        return "hourglass_empty", A("watch", "a command"), ""
    return None


# ---- entry point ------------------------------------------------------------

def board_detail(posts):
    """read_board's detail: who wrote the newest post and its title, or how it starts when it has none
    ("@exp23: 425734 is at …")."""
    if not posts:
        return ""
    p = posts[-1]
    more = " and %d more" % (len(posts) - 1) if len(posts) > 1 else ""
    line = " ".join(str(p.get("title") or p.get("text") or "").split())
    return clip("@%s%s: %s" % (str(p.get("agent") or "").lstrip("@"), more, line), DETAIL_MAX)


def row(name, verb="", summary="", args=None, post=""):
    a = args if isinstance(args, dict) else {}
    tool = str(name or "").split("/")[-1]
    got = None if tool == "call_mcp_tool" else (builtin_row(tool, verb, summary, a, post) or claude_row(tool, a))
    if tool == "call_mcp_tool":
        icon, act, detail = mcp_row(a.get("ServerName"), str(a.get("ToolName") or summary or "tool"), a.get("Arguments"))
    elif got:
        icon, act, detail = got
    elif tool.startswith("mcp__") and tool.count("__") >= 2:  # Claude Code: mcp__<server>__<tool>
        _, server, name = tool.split("__", 2)
        icon, act, detail = mcp_row(server, name, a)
    elif tool.startswith("mcp_"):
        icon, act, detail = mcp_row("", tool[4:], a)
    elif tool in MCP:
        icon, act, detail = mcp_row("", tool, a)
    else:
        t = " ".join(str(summary or "").split())
        if t and inflect(t, "past"):
            icon, (act, detail) = "build", _summary_act(t)
        else:
            icon, act, detail = "build", A("use"), tool
    act = [clip(act[0], ACT_MAX), clip(act[1], ACT_MAX)]
    return {"icon": icon, "act": act, "detail": clip(detail or "", DETAIL_MAX)}


def sentence(r, running=False):
    """The row as one line ("Read app.js, lines 120–180"), for older app builds."""
    act = r["act"][0 if running else 1]
    return (act + " " + r["detail"]).strip() if r["detail"] else act
