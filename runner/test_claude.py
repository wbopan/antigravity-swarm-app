"""Claude Code conversations: the transcript file read as steps, the models, the question form."""

import datetime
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

    def test_a_running_subagent_shows_its_newest_step(self):
        self.write(user("export it"),
                   assistant([{"type": "tool_use", "id": "toolu_A", "name": "Agent",
                               "input": {"description": "Export snapshot", "subagent_type": "general-purpose", "prompt": "go"}}]))
        self.assertTrue(self.s.read_db())
        folder = os.path.join(runner.claude_project_dir(self.cwd), "abc-1", "subagents")
        os.makedirs(folder)

        def agent(aid, meta, *blocks, bump=1):
            with open(os.path.join(folder, "agent-%s.meta.json" % aid), "w") as f:
                json.dump(meta, f)
            path = os.path.join(folder, "agent-%s.jsonl" % aid)
            with open(path, "a") as f:
                f.write("".join(assistant([b], agentId=aid) for b in blocks))
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + bump))

        agent("p1", {"toolUseId": "toolu_A"}, {"type": "tool_use", "id": "x1", "name": "Bash", "input": {"command": "ls", "description": "Listing files"}})
        # A subagent of the subagent, written later: its step is the newest.
        agent("c1", {"toolUseId": "toolu_B", "parentAgentId": "p1"},
              {"type": "tool_use", "id": "x2", "name": "Bash", "input": {"command": "pytest", "description": "Running tests"}},
              {"type": "thinking", "thinking": "Tests pass, now the README.\nMore."}, bump=5)
        self.assertTrue(self.s.read_db())
        tool = self.s.db_items[-1]["tool"]
        self.assertEqual(tool["status"], "running")
        self.assertEqual(tool["sub"]["steps"], 2)
        self.assertEqual(tool["detail"], "Tests pass, now the README.")
        self.assertEqual(tool["act"][0], "Run subagent")
        self.assertFalse(self.s.read_db())  # nothing new
        # The call returns: the item is the finished call again.
        self.write(result("toolu_A", "done"))
        self.assertTrue(self.s.read_db())
        self.assertNotIn("sub", self.s.db_items[-1]["tool"])

    def test_a_background_subagent_is_live_until_it_reports(self):
        launched = ("Async agent launched successfully.\nagentId: a9f (internal ID - do not mention to user.)\n"
                    "The agent is working in the background.")
        self.write(user("audit"),
                   assistant([{"type": "tool_use", "id": "toolu_A", "name": "Agent",
                               "input": {"description": "Audit memory", "subagent_type": "general-purpose", "prompt": "Check the files"}}]),
                   result("toolu_A", [{"type": "text", "text": launched}]))
        folder = os.path.join(runner.claude_project_dir(self.cwd), "abc-1", "subagents")
        os.makedirs(folder)
        with open(os.path.join(folder, "agent-a9f.meta.json"), "w") as f:
            json.dump({"toolUseId": "toolu_A", "description": "Audit memory"}, f)
        sub = os.path.join(folder, "agent-a9f.jsonl")
        with open(sub, "w") as f:
            f.write(user("Check the files", agentId="a9f").replace('"isSidechain": false', '"isSidechain": true'))
            f.write(assistant([{"type": "tool_use", "id": "x1", "name": "Bash", "input": {"command": "ls", "description": "Listing files"}}])
                    .replace('"isSidechain": false', '"isSidechain": true'))
        self.assertTrue(self.s.read_db())
        live = self.s.live_subagents()
        self.assertEqual([(x["name"], x["conversation"], x["steps"], x["doing"]) for x in live],
                         [("Audit memory", "abc-1~a9f", 1, "List files")])
        # The chat leads no board, so its summary says a subagent is at work: the app loads its overview from it.
        self.assertEqual((self.s.summary()["subagents"], self.s.summary()["members"]), (1, 0))
        # Its own transcript, read-only, opens from the row: the task arrives from the parent, not as the user's bubble.
        child = runner.ClaudeSubagent("abc-1~a9f", self.s)
        self.assertTrue(child.read_db())
        self.assertEqual([it["kind"] for it in child.db_items], ["inbox", "tool"])
        self.assertEqual(child.db_items[0]["text"], "Check the files")
        self.assertEqual((child.subagent_of, child.title), ("abc-1", "Audit memory"))
        # It reports back: its result is a row from the subagent, and it leaves the live list.
        note = ("<task-notification>\n<task-id>a9f</task-id>\n<tool-use-id>toolu_A</tool-use-id>\n<status>completed</status>\n"
                "<summary>Agent \"Audit memory\" finished</summary>\n<result>Found 3 problems.</result>\n</task-notification>")
        at = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        self.write(line(type="user", timestamp=at, isSidechain=False, message={"role": "user", "content": note}))
        st = os.stat(sub)
        os.utime(sub, (st.st_atime, st.st_mtime - 5))
        self.assertTrue(self.s.read_db())
        last = self.s.db_items[-1]
        self.assertEqual((last["kind"], last["sender"], last["text"], last["subagent"]), ("inbox", "Audit memory", "Found 3 problems.", True))
        self.assertEqual(self.s.live_subagents(), [])
        self.assertEqual(self.s.summary()["subagents"], 0)
        # It was waiting on its own background job and carries on: live again until the next report.
        with open(sub, "a") as f:
            f.write(assistant([{"type": "text", "text": "Counting now."}]).replace('"isSidechain": false', '"isSidechain": true'))
        os.utime(sub, (st.st_atime, st.st_mtime + 30))
        self.s.read_db()
        self.assertEqual([x["doing"] for x in self.s.live_subagents()], ["Counting now."])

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


class ClaudeInfoTest(unittest.TestCase):
    def test_tokens_context_and_time_from_the_transcript(self):
        u1 = {"input_tokens": 10, "cache_creation_input_tokens": 1000, "cache_read_input_tokens": 0, "output_tokens": 50}
        u2 = {"input_tokens": 5, "cache_creation_input_tokens": 100, "cache_read_input_tokens": 1000, "output_tokens": 20}
        text = (user("hi", ts="2026-11-28T14:00:00Z")
                + line(type="assistant", timestamp="2026-11-28T14:00:03Z", isSidechain=False,
                       message={"id": "m1", "model": "claude-opus", "usage": u1, "content": [{"type": "thinking", "thinking": "."}]})
                + line(type="assistant", timestamp="2026-11-28T14:00:05Z", isSidechain=False,
                       message={"id": "m1", "model": "claude-opus", "usage": u1, "content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {}}]})
                + line(type="user", timestamp="2026-11-28T14:00:15Z", isSidechain=False,
                       message={"content": [{"type": "tool_result", "tool_use_id": "t1", "content": "ok"}]})
                + line(type="assistant", timestamp="2026-11-28T14:00:17Z", isSidechain=False,
                       message={"id": "m2", "model": "claude-opus", "usage": u2, "content": [{"type": "text", "text": "done"}]}))
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write(text)
        info = runner.claude_info(f.name)
        os.unlink(f.name)
        self.assertEqual(info["calls"], 2)
        self.assertEqual(info["tokens"], {"input": 1115, "cached": 1000, "output": 70, "thinking": 0})
        self.assertEqual(info["context"]["used"], 1105)
        self.assertEqual(info["context"]["max"], 200_000)
        ctx = {g["key"]: g["tokens"] for g in info["context"]["groups"]}
        self.assertEqual(list(ctx), ["system", "user", "thinking", "replies", "results"])
        self.assertEqual(ctx["system"], 1010)
        self.assertGreater(ctx["replies"], ctx["results"])
        self.assertLessEqual(abs(sum(ctx.values()) - 1105), 2)
        groups = {g["key"]: g["seconds"] for g in info["time"]["groups"]}
        self.assertEqual(groups, {"first_token": 5.0, "output": 2.0, "tools": 10.0})
        self.assertEqual(info["time"]["runs"], 1)

    def test_a_wait_on_the_board_is_not_work(self):
        u = {"input_tokens": 1, "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0, "output_tokens": 1}
        wait = {"type": "tool_use", "id": "w1", "name": "mcp__claude_ai_agentix__wait", "input": {}}
        text = (user("go", ts="2026-11-28T14:00:00Z")
                + line(type="assistant", timestamp="2026-11-28T14:00:02Z", isSidechain=False,
                       message={"id": "m1", "usage": u, "content": [wait]})
                + line(type="user", timestamp="2026-11-28T14:25:02Z", isSidechain=False,
                       message={"content": [{"type": "tool_result", "tool_use_id": "w1", "content": "posts"}]})
                + line(type="assistant", timestamp="2026-11-28T14:25:05Z", isSidechain=False,
                       message={"id": "m2", "usage": u, "content": [{"type": "text", "text": "ok"}]}))
        with tempfile.NamedTemporaryFile("w", suffix=".jsonl", delete=False) as f:
            f.write(text)
        info = runner.claude_info(f.name)
        os.unlink(f.name)
        self.assertEqual({g["key"]: g["seconds"] for g in info["time"]["groups"]}, {"first_token": 5.0})
        self.assertEqual(info["time"]["total"], 5.0)


class UsageTest(unittest.TestCase):
    """Settings > Usage: each plan's limits, the ones that run out first."""

    def test_claude_weekly_and_fable_are_key_and_an_idle_five_hour_window_is_all_left(self):
        data = {"five_hour": None, "limits": [
            {"kind": "weekly_all", "group": "weekly", "percent": 74, "percent_precise": 73.6,
             "resets_at": "2026-12-07T00:59:59.597879+00:00", "scope": None},
            {"kind": "weekly_scoped", "group": "weekly", "percent": 32, "percent_precise": 31.1,
             "resets_at": "2026-12-07T00:59:59.598043+00:00", "scope": {"model": {"id": None, "display_name": "Fable"}}},
            {"kind": "weekly_scoped", "group": "weekly", "percent": 5, "scope": {"model": {"display_name": "Sonnet"}}},
        ]}
        limits = runner.claude_limits(data)
        self.assertEqual([(l["title"], l["key"]) for l in limits],
                         [("Week", True), ("Fable, Week", True), ("Sonnet, Week", False), ("5 Hours", False)])
        self.assertAlmostEqual(limits[0]["remaining"], 0.264)
        self.assertEqual(limits[0]["reset"], datetime.datetime(2026, 12, 7, 0, 59, 59, 597879, datetime.timezone.utc).timestamp())
        self.assertEqual(limits[3]["remaining"], 1.0)

    def test_antigravity_only_the_gemini_week_is_key(self):
        groups = [{"name": "Gemini Models", "models": "Gemini 4 Neon, Orchestrator (Neon)", "buckets": [
                      {"id": "gemini-weekly", "window": "weekly", "remaining": 0.79, "reset": 1},
                      {"id": "gemini-5h", "window": "5h", "remaining": 0.92, "reset": 2}]},
                  {"name": "Claude and GPT models", "models": "Claude Opus 5.5", "buckets": [
                      {"id": "3p-weekly", "window": "weekly", "remaining": 0.99, "reset": 3}]}]
        acct = runner.antigravity_account(groups)
        self.assertEqual([(l["title"], l["key"]) for l in acct["limits"]],
                         [("Gemini, Week", True), ("Gemini, 5 Hours", False), ("Claude and GPT, Week", False)])
        self.assertEqual(acct["note"], "Gemini 4 Neon")
