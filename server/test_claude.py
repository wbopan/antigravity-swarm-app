"""Claude Code conversations: the transcript file read as steps, the models, the question form."""

import json
import os
import tempfile
import unittest

import runner


def line(**kw):
    return json.dumps(kw, ensure_ascii=False) + "\n"


def user(text, ts="2026-11-28T14:04:13.052Z", **kw):
    return line(type="user", timestamp=ts, isSidechain=False, message={"role": "user", "content": [{"type": "text", "text": text}]}, **kw)


def assistant(blocks, ts="2026-11-28T14:04:22.388Z", **kw):
    return line(type="assistant", timestamp=ts, isSidechain=False, message={"role": "assistant", "content": blocks}, **kw)


def result(tid, content, is_error=False, use_result=None):
    return line(type="user", timestamp="2026-11-28T14:04:23.000Z", isSidechain=False, toolUseResult=use_result,
                message={"role": "user", "content": [{"type": "tool_result", "tool_use_id": tid, "content": content,
                                                      "is_error": is_error}]})


class ClaudeTranscriptTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.old = runner.CLAUDE_PROJECTS
        runner.CLAUDE_PROJECTS = self.tmp.name
        self.cwd = os.path.realpath(self.tmp.name)
        self.s = runner.ClaudeSession("abc-1", self.cwd)
        os.makedirs(runner.claude_project_dir(self.cwd), exist_ok=True)
        self.path = os.path.join(runner.claude_project_dir(self.cwd), "abc-1.jsonl")
        open(self.path, "w").close()

    def tearDown(self):
        runner.CLAUDE_PROJECTS = self.old
        self.tmp.cleanup()

    def write(self, *lines):
        with open(self.path, "a") as f:
            f.write("".join(lines))
        st = os.stat(self.path)
        os.utime(self.path, (st.st_atime, st.st_mtime + 1))

    def kinds(self):
        return [(it["kind"], (it.get("tool") or {}).get("name"), (it.get("tool") or {}).get("status")) for it in self.s.db_items]

    def test_a_turn_reads_as_message_tool_and_reply(self):
        q = {"questions": [{"question": "你喜欢哪种颜色？", "header": "颜色", "options": [{"label": "红色"}, {"label": "蓝色"}],
                            "multiSelect": False}]}
        self.write(line(type="queue-operation", operation="enqueue"),
                   user("pick a color"),
                   line(type="attachment", attachment={}),
                   user("<system-reminder>x</system-reminder>", isMeta=True),
                   assistant([{"type": "tool_use", "id": "t1", "name": "AskUserQuestion", "input": q}]))
        self.assertTrue(self.s.read_db())
        self.assertEqual(self.kinds(), [("user", None, None), ("tool", "ask_question", "running")])
        self.assertTrue(self.s.running)
        self.write(result("t1", "answered", use_result=dict(q, answers={"你喜欢哪种颜色？": "红色"})),
                   assistant([{"type": "tool_use", "id": "t2", "name": "Bash", "input": {"command": "echo hi", "description": "Print hi"}}]),
                   result("t2", "hi"),
                   assistant([{"type": "thinking", "thinking": "", "signature": "x"}]),
                   assistant([{"type": "thinking", "thinking": "They chose red.", "signature": "x"}]),
                   assistant([{"type": "text", "text": "你选了红色。"}]),
                   line(type="ai-title", aiTitle="颜色偏好"))
        self.assertTrue(self.s.read_db())
        self.assertEqual(self.kinds(), [("user", None, None), ("tool", "ask_question", "done"), ("tool", "Bash", "done"),
                                        ("thought", None, None), ("agent", None, None)])
        ask, bash = self.s.db_items[1]["tool"], self.s.db_items[2]["tool"]
        self.assertEqual(ask["output"], "A1: 红色")
        self.assertEqual(json.loads(ask["args"])["questions"][0]["question"], "你喜欢哪种颜色？")
        self.assertEqual((bash["command"], bash["output"], bash["icon"]), ("echo hi", "hi", "terminal"))
        self.assertEqual(self.s.meta["title"], "颜色偏好")
        self.assertEqual(self.s.last_step[0], 15)
        self.assertFalse(self.s.running)
        self.assertEqual(self.s.user_steps, 1)
        self.assertTrue(all("_use" not in it for it in self.s.db_items))
        full = self.s.full_item(self.s.db_items[2]["id"])
        self.assertEqual(full["tool"]["output"], "hi")
        self.assertFalse(self.s.read_db())  # nothing new

    def test_a_tool_left_without_result_is_stopped_by_the_next_message(self):
        self.write(user("go"), assistant([{"type": "tool_use", "id": "t1", "name": "Read", "input": {"file_path": "/a/b.py"}}]))
        self.s.read_db()
        self.write(user("[Request interrupted by user for tool use]"), user("something else"))
        self.s.read_db()
        self.assertEqual(self.kinds(), [("user", None, None), ("tool", "Read", "canceled"), ("user", None, None)])

    def test_a_partial_last_line_waits(self):
        self.write(user("one"))
        with open(self.path, "a") as f:
            f.write(user("two")[:20])
        self.s.read_db()
        self.assertEqual(len(self.s.db_items), 1)
        with open(self.path, "a") as f:
            f.write(user("two")[20:])
        os.utime(self.path, None)
        self.s.db_stamp = None
        self.s.read_db()
        self.assertEqual([it["text"] for it in self.s.db_items], ["one", "two"])

    def test_todo_write_is_the_checklist(self):
        todos = {"todos": [{"content": "A", "status": "completed", "activeForm": "Doing A"},
                           {"content": "B", "status": "in_progress", "activeForm": "Doing B"}]}
        self.write(user("go"), assistant([{"type": "tool_use", "id": "t1", "name": "TodoWrite", "input": todos}]))
        self.s.read_db()
        tool = self.s.db_items[1]["tool"]
        self.assertEqual(tool["name"], "update_steps")
        self.assertEqual(tool["steps"], [{"title": "A", "status": "done"}, {"title": "B", "status": "in_progress"}])


class ClaudeModelsTest(unittest.TestCase):
    def test_models_and_efforts_are_one_list(self):
        opts = [{"id": "model", "currentValue": "opus", "options": [
            {"value": "default", "name": "Default"}, {"value": "opus", "name": "Opus 5.5"}, {"value": "haiku", "name": "Haiku 4.5"}]},
            {"id": "effort", "currentValue": "high", "options": [{"value": "default"}, {"value": "low"}, {"value": "high"}, {"value": "max"}]}]
        models, current = runner.claude_models(opts)
        self.assertEqual(models, [{"id": "opus@low", "name": "Opus 5.5 (Low)"}, {"id": "opus@high", "name": "Opus 5.5 (High)"},
                                  {"id": "haiku", "name": "Haiku 4.5"}])
        self.assertEqual(current, "opus@high")
        self.assertEqual(runner.claude_split_model("opus@high"), ("opus", "high"))
        self.assertEqual(runner.claude_split_model("haiku"), ("haiku", None))

    def test_question_form(self):
        schema = {"type": "object", "properties": {
            "question_0": {"type": "string", "title": "颜色", "oneOf": [{"const": "红色", "title": "红色"}, {"const": "蓝色", "title": "蓝色"}]},
            "question_0_custom": {"type": "string", "title": "Other"},
            "question_1": {"type": "array", "title": "水果", "description": "哪些水果？", "items": {"anyOf": [{"const": "苹果", "title": "苹果"}]}},
            "question_1_custom": {"type": "string", "title": "Other"}}}
        qs = runner.form_questions(schema)
        self.assertEqual([(q["key"], q["title"], q["multi"], q["other"]) for q in qs],
                         [("question_0", "颜色", False, "question_0_custom"), ("question_1", "哪些水果？", True, "question_1_custom")])
        self.assertEqual(qs[0]["options"][0], {"id": "红色", "name": "红色"})


if __name__ == "__main__":
    unittest.main()
