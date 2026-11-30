import unittest

import phrases as P
import tools as T

def mcp(server, tool, args=None):
    return T.row("call_mcp_tool", "", tool, {"ServerName": server, "ToolName": tool, "Arguments": args or {}})


def done(r):
    return r["act"][1], r["detail"]


class Builtins(unittest.TestCase):
    def test_command_summary_is_the_row(self):
        r = T.row("run_command", "Ran", "run fixed 417477 scan on build-box", {})
        self.assertEqual(r["act"], ["Running", "Ran"])
        self.assertEqual(r["detail"], "fixed 417477 scan on build-box")
        self.assertEqual(done(T.row("run_command", "Ran", "check skills and CLI tools", {})), ("Checked", "skills and CLI tools"))
        self.assertEqual(P.inflect("extract, trim, copy, and full-verify the dataset", "past"),
                         "Extracted, trimmed, copied, and full-verified the dataset")
        self.assertEqual(P.inflect("Verify md5s and find gate scripts", "past"), "Verified md5s and found gate scripts")
        self.assertEqual(P.inflect("check job status, loss, and queue capacity", "past"), "Checked job status, loss, and queue capacity")

    def test_command_without_a_verb(self):
        self.assertEqual(done(T.row("run_command", "Ran", "server unit tests", {})), ("Ran", "server unit tests"))
        self.assertEqual(done(T.row("run_command", "Ran", "", {})), ("Ran a command", ""))
        self.assertEqual(T.row("run_command", "Canceled", "scan scores", {})["act"][1], "Stopped scanning scores")

    def test_files(self):
        r = T.row("read_file", "Analyzed", "app.js", {"Path": "/a/app.js", "StartLine": 120, "EndLine": 180})
        self.assertEqual(r["act"], ["Reading", "Read"])
        self.assertEqual(r["detail"], "app.js, lines 120–180")
        self.assertEqual(T.row("read_file", "", "c.md", {"Path": "/a/c.md", "StartLine": 1, "EndLine": 250})["detail"], "c.md, first 250 lines")
        self.assertEqual(done(T.row("read_file", "", "", {"Path": "/b/.system_generated/steps/44/output.txt"})), ("Read output", "of step 44"))
        self.assertEqual(done(T.row("write_file", "Edited", "A.swift", {"Path": "/x/A.swift", "Overwrite": True})), ("Rewrote", "A.swift"))
        self.assertEqual(T.row("write_file", "Created", "d.py", {"Path": "/x/d.py"})["icon"], "note_add")
        self.assertEqual(done(T.row("search_web", "", "herdr app", {"query": "herdr app"})), ("Searched the web", '"herdr app"'))

    def test_board_swarm_and_timers(self):
        self.assertEqual(done(T.row("read_board", "Read", "3 messages from board (#1–#3)", {})), ("Read the board", "#1–#3"))
        self.assertEqual(done(T.row("post_message", "Posted", "#5 to board", {"text": "@coordinator hi"}, "@coordinator hi")),
                         ("Posted to @coordinator", "hi"))
        self.assertEqual(T.board_detail([{"agent": "a", "text": "x"}, {"agent": "exp", "text": "425734  done"}]),
                         "@exp and 1 more: 425734 done")
        self.assertEqual(T.board_detail([{"agent": "exp", "title": "Run 2 finished", "text": "425734 done, details …"}]),
                         "@exp: Run 2 finished")
        self.assertEqual(T.row("swarm_wait", "", "for @mentions after #47", {"since": 47, "mentions_only": True})["act"][0],
                         "Waiting for mentions")
        self.assertEqual(done(T.row("swarm", "Spawned", "worker @a", {"action": "add", "name": "a"})), ("Started", "@a"))
        self.assertEqual(T.row("schedule", "", "4m", {"DurationSeconds": 840, "Prompt": "go"})["detail"], "14 minutes")
        self.assertEqual(T.row("schedule", "", "", {"CronExpression": "*/30 * * * *", "Prompt": "[check] x"})["detail"], "every 30 minutes")
        self.assertEqual(T.row("manage_task", "", "0 tasks", {"Action": "list"})["act"][1], "Found no background tasks")

    def test_long_text_is_cut_at_a_word(self):
        r = T.row("run_command", "Ran", "check " + "very long words " * 20, {})
        self.assertLessEqual(len(r["detail"]), T.DETAIL_MAX + 1)
        self.assertTrue(r["detail"].endswith("…"))


class Mcp(unittest.TestCase):
    def test_rows(self):
        T.MCP["notes_read"] = lambda a: (T.A("read", "note"), T.q(a.get("title")))
        try:
            self.assertEqual(mcp("notes_notes", "notes_read", {"title": "Groceries"}),
                             {"icon": "extension", "act": ["Reading note", "Read note"], "detail": '"Groceries"'})
        finally:
            del T.MCP["notes_read"]
        r = T.row("mcp__github__search_issues", "", "", {"query": "crash on launch"})
        self.assertEqual(r["icon"], "extension")
        self.assertEqual(done(r), ("Searched issues", '"crash on launch", on github'))

    def test_unknown(self):
        r = mcp("figma_figma", "figma_get_file", {"name": "Board"})
        self.assertEqual(r["icon"], "extension")
        self.assertEqual(done(r), ("Fetched file", "Board, on figma"))
        self.assertEqual(mcp("todo_todo", "todo_frobnicate")["act"][1], "Called todo_frobnicate")

if __name__ == "__main__":
    unittest.main()


class WaitingStateTest(unittest.TestCase):
    """A turn parked in swarm_wait is not working, for the app; the turn itself stays open."""

    def test_wait_is_not_busy(self):
        import runner
        s = runner.Session("wait-test", "cli")
        s.turn = True
        s.last_step = (132, 1, "swarm_wait")
        self.assertTrue(s.working)
        self.assertTrue(s.waiting)
        self.assertFalse(s.busy)
        s.read_db = lambda: False
        s.chunk("agent", "more")  # the wait returned and the model is writing again
        self.assertTrue(s.busy)
        s.tail_open = False
        s.last_step = (132, 1, "run_command")
        self.assertTrue(s.busy)

    def test_turn_left_open_after_the_answer_is_not_busy(self):
        import runner
        s = runner.Session("answered-test", "cli")
        s.turn = True
        s.last_step = (15, 3, None)  # a finished reply, nothing after it
        s.updated = runner.now() - 2
        self.assertTrue(s.busy)  # a tool call may still follow it
        s.updated = runner.now() - 60
        self.assertTrue(s.working)
        self.assertFalse(s.busy)
        s.running = True  # a background command still runs behind the reply
        self.assertFalse(s.busy)
        s.turn = False  # and with the turn closed
        self.assertTrue(s.working)
        self.assertFalse(s.busy)
        s.turn = True
        s.running = False
        s.read_db = lambda: False
        s.chunk("agent", "more")  # writing again
        self.assertTrue(s.busy)
        s.tail_open = False
        s.last_step = (15, 1, None)  # the reply is still being written
        self.assertTrue(s.busy)
