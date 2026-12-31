#!/usr/bin/env python3
"""
Test the kernel bridge for ipynb.nvim

Run with: uv run python tests/test_kernel_bridge.py
Or: uv run pytest tests/test_kernel_bridge.py -v
"""

import subprocess
import time
import json
import os
import queue
import random
import sys
import threading
from datetime import datetime
from unittest.mock import Mock, patch

# Get the path to the bridge script
SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
PLUGIN_DIR = os.path.dirname(SCRIPT_DIR)
BRIDGE_PATH = os.path.join(PLUGIN_DIR, "python", "kernel_bridge.py")


class KernelBridgeTest:
    """Test harness for kernel bridge."""

    def __init__(self):
        self.proc = None

    def start(self):
        """Start the kernel bridge process."""
        self.proc = subprocess.Popen(
            [sys.executable, BRIDGE_PATH],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            # Unbuffered: select() does not see a line that is already in Python's buffer.
            bufsize=0,
            cwd=PLUGIN_DIR,
        )

    def stop(self):
        """Stop the kernel bridge process."""
        if self.proc:
            try:
                self.send({"action": "shutdown"})
                self.proc.wait(timeout=5)
            except Exception:
                self.proc.terminate()
            self.proc = None

    def send(self, cmd: dict):
        """Send a command to the bridge."""
        self.proc.stdin.write((json.dumps(cmd) + "\n").encode())
        self.proc.stdin.flush()

    def read_message(self, timeout: float = 5.0) -> dict | None:
        """Read a single message from the bridge."""
        import select

        start = time.time()
        while time.time() - start < timeout:
            if select.select([self.proc.stdout], [], [], 0.1)[0]:
                line = self.proc.stdout.readline()
                if line:
                    return json.loads(line.strip())
        return None

    def read_messages(self, timeout: float = 5.0) -> list[dict]:
        """Read all available messages within timeout."""
        import select

        messages = []
        start = time.time()
        while time.time() - start < timeout:
            if select.select([self.proc.stdout], [], [], 0.1)[0]:
                line = self.proc.stdout.readline()
                if line:
                    messages.append(json.loads(line.strip()))
        return messages

    def wait_for_message(self, msg_type: str, timeout: float = 10.0) -> dict | None:
        """Wait for a specific message type."""
        start = time.time()
        while time.time() - start < timeout:
            msg = self.read_message(timeout=0.5)
            if not msg:
                continue

            if msg.get("type") == msg_type:
                return msg

            if msg.get("type") == "error":
                raise AssertionError(
                    f"Bridge error while waiting for '{msg_type}': {msg.get('error', 'Unknown error')}"
                )
        return None


def test_fast_output_finds_requesting_cell():
    sys.path.insert(0, os.path.dirname(BRIDGE_PATH))
    try:
        from kernel_bridge import KernelBridge
    finally:
        sys.path.pop(0)
    bridge = KernelBridge()
    messages = []
    bridge.send_message = messages.append
    receiving = threading.Event()
    delivered = threading.Event()

    def receive():
        receiving.set()
        bridge._handle_iopub_message({
            "msg_type": "stream", "parent_header": {"msg_id": "request"},
            "content": {"text": "first output", "name": "stdout"},
        })
        delivered.set()

    listener = threading.Thread(target=receive)

    def send(code, **options):
        listener.start()
        assert receiving.wait(2)
        delivered.wait(0.1)
        return "request"

    bridge.kernel_client = Mock()
    bridge.kernel_client.execute.side_effect = send
    bridge.execute("print(1)", "first-cell")
    listener.join(2)
    output, = [msg for msg in messages if msg["type"] == "output"]
    assert output["cell_id"] == "first-cell", output


def test_messages_from_two_threads_do_not_share_a_line():
    """With unbuffered output, as PYTHONUNBUFFERED=1 sets it for the bridge."""
    code = """
import threading
from kernel_bridge import KernelBridge
bridge = KernelBridge()
def send():
    for _ in range(2000):
        bridge.send_message({"type": "pong"})
threads = [threading.Thread(target=send) for _ in range(2)]
for thread in threads: thread.start()
for thread in threads: thread.join()
"""
    out = subprocess.run(
        [sys.executable, "-u", "-c", code],
        cwd=os.path.dirname(BRIDGE_PATH), stdout=subprocess.PIPE, text=True, check=True,
    ).stdout
    broken = [line for line in out.split("\n")[:-1] if line != '{"type": "pong"}']
    assert not broken, f"{len(broken)} of 4000 lines are broken, the first is {broken[0]!r}"


def new_bridge():
    sys.path.insert(0, os.path.dirname(BRIDGE_PATH))
    try:
        from kernel_bridge import KernelBridge
    finally:
        sys.path.pop(0)
    return KernelBridge()


def test_shutdown_while_the_same_thread_is_sending():
    """SIGTERM can stop the main thread in the middle of send_message."""
    bridge = new_bridge()

    def stopped_while_sending():
        with bridge.send_lock:
            bridge.shutdown()

    thread = threading.Thread(target=stopped_while_sending, daemon=True)
    thread.start()
    thread.join(5)
    assert not thread.is_alive(), "shutdown() waits for the lock its own thread holds"


def test_large_stderr_is_read_and_only_its_end_kept():
    """Far more than a pipe holds, from a kernel and from the one after a restart."""
    bridge = new_bridge()
    readers = []
    for name in ("first", "second"):
        code = f"import sys; sys.stderr.write('x' * 5_000_000 + 'end of the {name}')"

        def launch(**streams):
            subprocess.run([sys.executable, "-c", code], timeout=20, check=True, **streams)

        bridge._launch_kernel(launch)
        readers.append(bridge.stderr_thread)
        bridge.stderr_thread.join(5)
        assert bridge.kernel_stderr.endswith(f"end of the {name}".encode()), bridge.kernel_stderr[-50:]
        assert len(bridge.kernel_stderr) <= 4000, f"{len(bridge.kernel_stderr)} bytes are kept"
    assert not any(reader.is_alive() for reader in readers), "A reader should end with its kernel"


def test_failed_restart_says_which_command_failed():
    """The plugin hides the old kernel's output until it knows how the restart ended."""
    manager, client = Mock(), Mock()
    client.get_shell_msg.side_effect = client.get_iopub_msg.side_effect = queue.Empty
    for failing in (manager.restart_kernel, client.wait_for_ready):
        failing.side_effect = RuntimeError("no kernel")
        bridge = new_bridge()
        messages = []
        bridge.send_message = messages.append
        bridge.owns_kernel = True
        bridge.kernel_manager, bridge.kernel_client, bridge.stderr_thread = manager, client, Mock()
        bridge._launch_kernel = lambda launch: launch()
        bridge._start_iopub_listener = Mock()
        bridge.restart()
        failing.side_effect = None
        assert [msg.get("action") for msg in messages] == ["restart"], messages


def attached_bridge():
    """A bridge with a kernel that it only connected to, and the messages that it sends."""
    bridge = new_bridge()
    messages = []
    bridge.send_message = messages.append
    bridge.kernel_manager, bridge.kernel_client = Mock(), Mock()
    bridge.kernel_client.session.msg.side_effect = lambda *_: {"header": {"msg_id": "interrupt"}}
    bridge.kernel_client.get_shell_msg.side_effect = bridge.kernel_client.get_iopub_msg.side_effect = queue.Empty
    bridge._start_iopub_listener = Mock()
    return bridge, messages


def test_a_kernel_that_was_started_elsewhere_is_never_restarted():
    bridge, messages = attached_bridge()
    bridge.restart()
    assert not bridge.kernel_manager.mock_calls, bridge.kernel_manager.mock_calls
    assert [(msg["type"], msg["action"]) for msg in messages] == [("error", "restart")], messages


@patch("os.killpg")
@patch("os.kill")
def test_a_connected_kernel_is_asked_to_interrupt_and_need_not_answer(kill, killpg):
    """The process that seems to be the kernel can be a tunnel or a fork, so no process gets a signal."""
    bridge, messages = attached_bridge()
    bridge.commands.put("next")

    def answer(*replies):
        bridge.kernel_client.get_control_msg.side_effect = [
            queue.Empty if reply is None else {"parent_header": {"msg_id": reply}, "content": content}
            for reply, content in replies
        ]
        bridge.interrupt()
        assert bridge.next_command() == "next", "A command should not wait for the kernel"
        while bridge.interrupt_request:
            bridge._poll_interrupt()
        bridge.commands.put("next")
        return messages.pop()

    assert answer((None, {}), ("an earlier one", {}), ("interrupt", {"status": "ok"})) == {"type": "interrupted"}
    assert "no such process" in answer(("interrupt", {"status": "error", "evalue": "no such process"}))["error"]
    bridge.MAX_SECONDS_TO_INTERRUPT = 0
    assert "the kernel does not answer" in answer((None, {}))["error"]
    assert not messages, messages

    # It would be sent when the connection is back, and could stop another cell.
    bridge.lost_since = time.monotonic()
    bridge.kernel_client.control_channel.send.reset_mock()
    bridge.interrupt()
    assert "no connection" in messages[0]["error"] and not bridge.kernel_client.control_channel.send.called, messages
    assert not kill.called and not killpg.called and not bridge.kernel_manager.mock_calls


def test_after_a_break_an_answer_that_overtakes_a_cell_does_not_end_it():
    """ipykernel 6 reads the old and the new connection of a client in turn, version 7 does not."""
    bridge = new_bridge()
    messages = []
    bridge.send_message = messages.append
    bridge.kernel_client = Mock()
    bridge.seconds_lost = 5
    for cell in ("ended", "waiting"):  # sent before the break
        bridge.pending_executions[cell] = {"cell_id": cell, "in_break": True, "output_missing": True}

    def receive(msg_id, msg_type, **content):
        bridge._handle_iopub_message({
            "msg_type": msg_type, "content": content, "parent_header": {"msg_id": msg_id}, "header": {"session": "kernel"},
        })

    def settle(msg_id):
        bridge.kernel_client.kernel_info.return_value = msg_id
        bridge.settle_executions()
        messages.clear()
        receive(msg_id, "status", execution_state="busy")
        receive(msg_id, "status", execution_state="idle")
        return [(m["type"], m.get("cell_id")) for m in messages if m["type"] != "status" or m["cell_id"]]

    assert settle("first") == [("settle", None)], messages
    receive("waiting", "status", execution_state="busy")
    receive("waiting", "stream", name="stdout", text="hello")
    assert [m["output"]["text"] for m in messages if m["type"] == "output"] == ["hello"], messages
    assert ("status", "ended", "idle") in [(m["type"], m.get("cell_id"), m.get("state")) for m in messages], messages
    receive("waiting", "status", execution_state="idle")

    assert settle("second") == [("settle", None)], messages
    assert settle("third") == [("output", "ended"), ("status", "ended")], messages
    assert not bridge.pending_executions, bridge.pending_executions


def test_after_a_break_the_bridge_asks_until_it_hears_an_answer():
    """The kernel can answer before it knows our new subscription, and then nobody hears it."""
    bridge = new_bridge()
    messages = []
    bridge.send_message = messages.append
    bridge.kernel_client = Mock()
    bridge.connection_events = Mock(poll=Mock(return_value=0))
    bridge.pending_executions["ended"] = {"cell_id": "ended", "in_break": True}

    def ask(msg_id, waited):
        """Let that many seconds pass, and send the question if there is one."""
        messages.clear()
        at, pause = bridge.ask_again
        bridge.ask_again = (at - waited, pause)
        bridge._follow_connection()
        if {"type": "settle"} in messages:
            bridge.kernel_client.kernel_info.return_value = msg_id
            bridge.settle_executions()
            return True

    bridge._ask_to_settle()
    assert not ask("too early", 0.1)
    assert ask("first", 2), "It should ask again after a second"
    assert not ask("too early", 1.1), "A long cell may be running, so it should ask less often"
    assert ask("second", 2)
    for msg_id in ("second", "third"):
        for state in ("busy", "idle"):
            bridge._handle_iopub_message({
                "msg_type": "status", "content": {"execution_state": state}, "parent_header": {"msg_id": msg_id}, "header": {},
            })
        if msg_id == "second":
            assert ask("third", 2)
    assert {"type": "status", "state": "idle", "cell_id": "ended", "run": None} in messages, messages
    assert bridge.ask_again is None and not bridge.pending_executions, bridge.pending_executions


def test_late_output_finds_its_run():
    """What a thread or task prints after its cell has ended still belongs to that run of the cell."""
    bridge = new_bridge()
    messages = []
    bridge.send_message = messages.append
    bridge.owns_kernel = True
    bridge.kernel_client = Mock()
    bridge.kernel_client.session.session = "ours"

    def receive(msg_id, msg_type, request="execute_request", session="ours", **content):
        bridge._handle_iopub_message({
            "msg_type": msg_type, "content": content, "header": {"date": datetime.now()},
            "parent_header": {"msg_id": msg_id, "msg_type": request, "session": session},
        })

    def run(msg_id, cell_id, number, skipped=False):
        bridge.kernel_client.execute.return_value = msg_id
        bridge.execute("pass", cell_id, run=number)
        receive(msg_id, "status", execution_state="busy")
        if not skipped:
            receive(msg_id, "execute_input", execution_count=1)
        receive(msg_id, "status", execution_state="idle")

    def printed(*args, **kwargs):
        """Which cell and run an output with this parent is sent to."""
        messages.clear()
        receive(*args, "stream", name="stdout", text="late", **kwargs)
        output, = messages
        return output["cell_id"], output["run"]

    run("first", "a", 1)
    run("second", "b", 2)
    assert printed("first") == ("a", 1)
    assert printed("second") == ("b", 2)
    # A thread names the latest request, also if that ran no cell.
    assert printed("inspection", request="inspect_request") == ("b", 2)
    assert printed("inspection", request="inspect_request", session="of another program") == (None, None)
    run("skipped", "c", 3, skipped=True)
    assert printed("skipped") == ("b", 2)
    # Of each cell, only the last run counts.
    run("again", "a", 4)
    assert printed("first") == (None, None)
    assert printed("again") == ("a", 4)
    run("once more", "b", 5)
    assert printed("skipped") == (None, None)
    assert sorted(bridge.ended_executions) == ["again", "once more"], bridge.ended_executions


def bridge_to_a_busy_neovim():
    """A bridge whose messages go into a list, and a function that waits until it sends no more."""
    bridge, sent = new_bridge(), []
    bridge._write_message = sent.append

    def settle():
        count = -1
        while count != len(sent) or (bridge.waiting and bridge.sent_ahead < bridge.END_WAITING):
            count = len(sent)
            time.sleep(0.05)
        return sent

    return bridge, settle


def printed(text, cell_id="cell", name="stdout"):
    return {"type": "output", "cell_id": cell_id, "output": {"output_type": "stream", "name": name, "text": text}}


def displayed(text, cell_id="cell"):
    return {"type": "output", "cell_id": cell_id,
            "output": {"output_type": "display_data", "data": {"text/plain": text}, "metadata": {}}}


ERROR = {"type": "output", "cell_id": "cell", "output": {"output_type": "error", "ename": "E", "evalue": "", "traceback": []}}
IDLE = {"type": "status", "state": "idle", "cell_id": "cell"}


def text_of(messages, cell_id="cell"):
    return "".join(m.get("output", {}).get("text", "") for m in messages if m["type"] == "output" and m["cell_id"] == cell_id)


def waiting_size(bridge):
    with bridge.waiting_changed:  # another thread sends them
        return sum(msg.get("size", 0) for msg in bridge.waiting)


def confirm(bridge, settle, cut=False):
    """Receive everything, as Neovim would."""
    done = 0
    while done < len(messages := list(settle())):
        for msg in messages[done:]:
            if "size" in msg:
                bridge.output_received(msg["size"], bridge._run_of(msg), cut(msg) if callable(cut) else cut)
        done = len(messages)
    return messages


def test_output_waits_for_neovim_and_arrives_complete():
    bridge, settle = bridge_to_a_busy_neovim()
    lines = "".join(f"line {i}\n" for i in range(2_000_000))
    for start in range(0, len(lines), 5_000_000):
        bridge.send_message(printed(lines[start:start + 5_000_000]))
    bridge.send_message(displayed("a result"))
    bridge.send_message(ERROR)
    bridge.send_message(IDLE)
    bridge.send_message({"type": "input_request", "cell_id": "next"})
    bridge.send_message({"type": "interrupted"})

    sent = settle()
    size = len(text_of(sent))
    assert 900_000 < size < 1_100_000, f"{size} characters were sent ahead"
    assert max(len(m["output"]["text"]) for m in sent if "output" in m) <= bridge.MAX_TEXT
    others = [m["type"] for m in sent if m["type"] != "output"]
    assert others == ["input_request", "interrupted"], f"These do not wait: {others}"

    sent = confirm(bridge, settle)
    assert text_of(sent) == lines, "Text is missing, or in the wrong order"
    assert not any("missing" in m for m in sent)
    assert sent[-3]["output"]["data"] == {"text/plain": "a result"} and sent[-2:] == [ERROR, IDLE], sent[-3:]


def test_only_the_end_waits_when_neovim_cuts_the_output():
    bridge, settle = bridge_to_a_busy_neovim()
    kept = "1" * 900_000
    bridge.send_message(printed(kept))
    confirm(bridge, settle, cut=True)
    bridge.send_message(printed("another cell", "other"))
    lines = "".join(f"line {i}\n" for i in range(500_000))
    for start in range(0, len(lines), 1_000_000):
        bridge.send_message(printed(lines[start:start + 1_000_000]))
    waiting = waiting_size(bridge)
    assert waiting <= 2 * bridge.END_WAITING, f"messages with a size of {waiting} wait"
    for i in range(5000):
        bridge.send_message(displayed(str(i)))
    bridge.send_message(ERROR)
    bridge.send_message(IDLE)

    sent = confirm(bridge, settle, cut=True)
    assert text_of(sent, "other") == "another cell"
    assert sent[-2:] == [ERROR, IDLE], sent[-2:]
    assert sent[-3]["output"]["data"] == {"text/plain": "4999"}
    missing = {"text": 0, "lines": 0, "outputs": 0}
    for msg in sent:
        for what, count in msg.get("missing", {}).items():
            missing[what] += count
    text = text_of(sent)[len(kept):]
    assert missing["text"] + len(text) == len(lines), missing
    assert missing["lines"] + text.count("\n") == 500_000, missing
    assert missing["outputs"] + sum("data" in m.get("output", {}) for m in sent) == 5000, missing


def test_each_run_of_a_cell_has_its_own_limits():
    """A cell can print without end while it waits to run once more."""
    bridge, settle = bridge_to_a_busy_neovim()
    text = "x" * 900_000
    bridge.send_message({**printed(text), "run": 1})
    confirm(bridge, settle, cut=True)
    for run in (1, 2):
        for _ in range(3):
            bridge.send_message({**printed(text), "run": run})
        bridge.send_message({**IDLE, "run": run})

    sent = confirm(bridge, settle, cut=lambda msg: msg["run"] == 1)
    first, second = ([m for m in sent if m["run"] == run] for run in (1, 2))
    assert sent == first + second
    assert any("missing" in m for m in first)
    assert not any("missing" in m for m in second), "What is missing from run 1 is not missing from run 2"
    assert text_of(second) == 3 * text, "Run 2 should be complete"


def test_output_that_neovim_never_takes_is_limited():
    bridge, settle = bridge_to_a_busy_neovim()
    bridge.MAX_WAITING = 1 << 22
    for _ in range(100):
        bridge.send_message(printed("x" * 1_000_000))
        waiting = waiting_size(bridge)
        assert waiting <= bridge.MAX_WAITING, f"messages with a size of {waiting} wait"
    bridge.send_message(IDLE)
    sent = confirm(bridge, settle)
    missing = sum(m.get("missing", {}).get("text", 0) for m in sent)
    assert missing and missing + len(text_of(sent)) == 100_000_000, f"{missing} missing, {len(text_of(sent))} sent"
    assert sent[-1] == IDLE


def test_many_small_pieces_are_limited_too():
    """A message needs memory for more than its text, here and in Neovim."""
    bridge, settle = bridge_to_a_busy_neovim()
    bridge.MAX_WAITING = 1 << 22
    for _ in range(20_000):
        bridge.send_message(printed("out\n"))
        bridge.send_message(printed("err\n", name="stderr"))
    assert len(settle()) < 5000, f"{len(settle())} messages were sent ahead"
    assert len(bridge.waiting) < 5000, f"{len(bridge.waiting)} messages wait"
    sent = confirm(bridge, settle)
    assert sum(m.get("missing", {}).get("lines", 0) for m in sent) + text_of(sent).count("\n") == 40_000


CLEAR = {"type": "output", "cell_id": "cell", "clear": True}


def update(text, display_id="id"):
    return {"type": "update_display", "display_id": display_id, "data": {"text/plain": text}, "metadata": {}}


def test_clear_output_and_display_ids_are_passed_on():
    bridge, messages = new_bridge(), []
    bridge.send_message = messages.append
    bridge.pending_executions = {"first": {"cell_id": "a", "run": 1}, "second": {"cell_id": "b", "run": 2}}

    def receive(msg_id, msg_type, **content):
        messages.clear()
        bridge._handle_iopub_message({"msg_type": msg_type, "content": content, "parent_header": {"msg_id": msg_id}})
        return messages

    data = {"data": {"text/plain": "1"}, "metadata": {}}
    assert receive("first", "clear_output", wait=False) == [{**CLEAR, "cell_id": "a", "run": 1}]

    # With wait, the next output of the same cell clears it.
    assert receive("first", "clear_output", wait=True) == []
    assert "clear" not in receive("second", "stream", name="stdout", text="other cell")[0]
    assert "clear" not in receive("first", "update_display_data", **data, transient={"display_id": "id"})[0]
    assert "clear" not in receive("first", "stream", name="stdout", text="")[0], "This shows nothing"
    assert receive("first", "stream", name="stdout", text="new")[0]["clear"] is True
    assert "clear" not in receive("first", "stream", name="stdout", text="more")[0]
    for msg_type, content in (("display_data", data), ("execute_result", data), ("error", {})):
        receive("first", "clear_output", wait=True)
        assert receive("first", msg_type, **content)[0]["clear"] is True, msg_type

    for msg_type in ("display_data", "execute_result"):
        assert receive("first", msg_type, **data, transient={"display_id": "id"})[0]["display_id"] == "id"
        assert "display_id" not in receive("first", msg_type, **data, transient={})[0]
        assert "display_id" not in receive("first", msg_type, **data)[0]
    assert receive("first", "update_display_data", **data, transient={"display_id": "id"}) == [update("1")]
    assert receive("first", "update_display_data", **data, transient={}) == []


def test_cleared_output_does_not_wait_for_neovim():
    bridge, settle = bridge_to_a_busy_neovim()
    ahead = "x" * 900_000
    bridge.send_message(printed(ahead))
    settle()
    for i in range(20_000):
        bridge.send_message(printed(f"{i}\n"))
        bridge.send_message(ERROR)
        if i == 10_000:
            bridge.send_message(printed("another cell", "other"))
        bridge.send_message(CLEAR if i % 2 else {**printed("y" * 100_000), "clear": True})
    assert len(bridge.waiting) < 50 and waiting_size(bridge) < 2_000_000, f"{len(bridge.waiting)} messages wait"
    bridge.send_message(printed("end"))
    sent = confirm(bridge, settle)
    assert text_of(sent, "other") == "another cell"
    last = max(i for i, msg in enumerate(sent) if msg.get("clear"))
    assert text_of(sent[last:]) == "end"
    assert text_of(sent[:last]).startswith(ahead) and len(sent) < 100, f"{len(sent)} messages"
    assert not any("missing" in msg for msg in sent), "Output that was cleared is not missing"
    assert not +bridge.waiting_size, f"Nothing waits, but {bridge.waiting_size}"


def test_long_text_clears_the_cell_once():
    bridge, settle = bridge_to_a_busy_neovim()
    text = "x" * (3 * bridge.MAX_TEXT)
    bridge.send_message({**printed(text), "clear": True})
    sent = settle()
    assert text_of(sent) == text
    assert [msg.get("clear", False) for msg in sent] == [True, False, False]


def test_a_cell_is_still_cleared_when_the_output_that_does_it_is_dropped():
    bridge, settle = bridge_to_a_busy_neovim()
    bridge.send_message(printed("before"))
    confirm(bridge, settle, cut=True)
    bridge.sent_ahead = bridge.MAX_AHEAD  # Neovim is busy
    bridge.send_message({**printed("lost\n"), "clear": True})
    for _ in range(20):
        bridge.send_message(printed("x" * bridge.MAX_TEXT))
    bridge.output_received(bridge.MAX_AHEAD, ("cell", None), True)
    sent = confirm(bridge, settle, cut=True)[1:]
    assert sent[0]["clear"] is True and sent[0]["missing"]["lines"] == 1, sent[0].keys()
    assert not any("clear" in msg for msg in sent[1:])

    # An error after it is never dropped, so it has to do that.
    bridge.sent_ahead = bridge.MAX_AHEAD
    bridge.send_message({**printed("lost\n"), "clear": True})
    bridge.send_message({**ERROR})
    for _ in range(20):
        bridge.send_message(printed("x" * bridge.MAX_TEXT))
    bridge.output_received(bridge.MAX_AHEAD, ("cell", None), True)
    sent = confirm(bridge, settle, cut=True)[1 + len(sent):]
    assert sent[0] == {**ERROR, "clear": True}, sent[0].keys()
    assert not any("clear" in msg for msg in sent[1:])


def shown_by(messages):
    """What Neovim shows for the outputs with a display id: (cell, id, text)."""
    outputs = []
    for msg in messages:
        if msg.get("clear"):
            outputs = [output for output in outputs if output[0] != msg["cell_id"]]
        if "display_id" not in msg:
            continue
        text = msg.get("output", msg)["data"]["text/plain"]
        for output in outputs:
            if output[1] == msg["display_id"]:
                output[2] = text
        if msg["type"] == "output":
            outputs.append([msg["cell_id"], msg["display_id"], text])
    return outputs


def test_the_last_update_of_a_display_arrives_and_earlier_ones_do_not_wait():
    bridge, settle = bridge_to_a_busy_neovim()
    for display_id in "ab":
        bridge.send_message({**displayed("old", display_id), "display_id": display_id})
    confirm(bridge, settle)
    bridge.sent_ahead = bridge.MAX_AHEAD  # Neovim is busy
    for i in range(10_000):
        bridge.send_message(update(f"a{i}", "a"))
        bridge.send_message(update(f"b{i}", "b"))
        bridge.send_message({**displayed("again", "a"), "display_id": "a", "clear": True})
    bridge.send_message(update("last", "a"))
    # Too much output does not drop them, also if it comes from no known cell.
    for _ in range(300):
        bridge.send_message(printed("x" * 1_000_000, None))
    assert sum(msg["type"] == "update_display" for msg in bridge.waiting) == 2
    bridge.output_received(bridge.MAX_AHEAD, (None, None), False)
    sent = confirm(bridge, settle)
    assert shown_by(sent) == [["b", "b", "b9999"], ["a", "a", "last"]], shown_by(sent)
    assert any("missing" in msg for msg in sent)
    assert not bridge.waiting_updates and not bridge.waiting_displays and not +bridge.waiting_size


def test_updates_of_ever_new_displays_are_limited():
    """Neovim can be busy for long. An update must not wait longer than the output that it changes."""
    for cut, clear in ((False, False), (True, False), (False, True)):
        bridge, settle = bridge_to_a_busy_neovim()
        bridge.MAX_WAITING, bridge.MAX_DISPLAYS = 1 << 22, 100
        if cut:
            bridge.cut_runs.add(("cell", None))
        bridge.sent_ahead = bridge.MAX_AHEAD
        for i in range(2000):
            bridge.send_message({**displayed("x" * 10_000), "display_id": f"new{i}", **({"clear": True} if clear else {})})
            bridge.send_message(update("y" * 10_000, f"new{i}"))
            bridge.send_message(update(f"late{i}", f"new{max(0, i - 50)}"))
            waiting = waiting_size(bridge)
            assert waiting <= bridge.MAX_WAITING, f"messages with a size of {waiting} wait"
        kinds = {msg["type"] for msg in bridge.waiting}
        assert kinds == {"output"}, f"Neovim has none of these displays, but {kinds} wait"
        assert len(bridge.known_displays) <= bridge.MAX_DISPLAYS
        bridge.output_received(bridge.MAX_AHEAD, ("cell", None), cut)
        outputs = shown_by(confirm(bridge, settle, cut=cut))
        assert outputs[-1] == ["cell", "new1999", "y" * 10_000]

    # Small displays can get large with an update, those that wait and those that Neovim has.
    for has_them in (False, True):
        bridge, settle = bridge_to_a_busy_neovim()
        bridge.MAX_WAITING = 1 << 22
        bridge.sent_ahead = 0 if has_them else bridge.MAX_AHEAD
        for i in range(2000):
            bridge.send_message({**displayed("x"), "display_id": f"small{i}"})
        if has_them:
            confirm(bridge, settle)
            bridge.sent_ahead = bridge.MAX_AHEAD
        for i in range(2000):
            bridge.send_message(update("y" * 10_000, f"small{i}"))
            assert waiting_size(bridge) <= bridge.MAX_WAITING, f"Neovim has them: {has_them}"


def test_every_order_of_displays_updates_and_clears_ends_in_the_same_state():
    """However long messages wait and which of them are merged, Neovim shows the same in the end."""
    for seed in range(300):
        rnd = random.Random(seed)
        bridge, sent, expected = new_bridge(), [], []
        bridge._write_message = sent.append
        bridge.sent_ahead = bridge.MAX_AHEAD
        for i in range(40):
            cell, display_id = rnd.choice("AB"), rnd.choice("xyz")
            msg = rnd.choice([
                {**displayed(str(i), cell), "display_id": display_id}, {**displayed(str(i), cell), "display_id": display_id},
                update(str(i), display_id), update(str(i), display_id), update(str(i), display_id),
                {**CLEAR, "cell_id": cell}, {**displayed(str(i), cell), "display_id": display_id, "clear": True},
                printed("text", cell),
            ])
            expected.append(json.loads(json.dumps(msg)))
            bridge.send_message(msg)
            if rnd.random() < 0.1:  # Neovim takes some of them
                with bridge.waiting_changed:
                    count = rnd.randint(1, 5)
                    for _ in range(min(count, len(bridge.waiting))):
                        waiting = bridge.waiting.popleft()
                        bridge._end_waiting(waiting, sent=True)
                        sent.append(json.loads(json.dumps(waiting)))
        with bridge.waiting_changed:
            sent.extend(bridge.waiting)
        assert shown_by(sent) == shown_by(expected), (seed, shown_by(sent), shown_by(expected))


def test_bridge_ready():
    """Test that bridge starts and sends ready message."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        msg = bridge.read_message(timeout=5)
        assert msg is not None, "No message received"
        assert msg["type"] == "ready", f"Expected 'ready', got {msg['type']}"
        print("PASS: Bridge starts and sends ready message")
    finally:
        bridge.stop()


def test_ping_pong():
    """Test ping/pong functionality."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        bridge.send({"action": "ping"})
        msg = bridge.read_message(timeout=2)
        assert msg is not None, "No pong received"
        assert msg["type"] == "pong", f"Expected 'pong', got {msg['type']}"
        print("PASS: Ping/pong works")
    finally:
        bridge.stop()


def test_kernel_start():
    """Test starting a kernel."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        bridge.send({"action": "start", "kernel_name": "python3"})
        msg = bridge.wait_for_message("kernel_started", timeout=30)
        assert msg is not None, "Kernel did not start"
        assert msg["kernel_name"] == "python3"
        assert "kernel_id" in msg
        print(f"PASS: Kernel started with ID {msg['kernel_id']}")
    finally:
        bridge.stop()


def test_code_execution():
    """Test executing code in the kernel."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        msg = bridge.wait_for_message("kernel_started", timeout=30)
        assert msg is not None, "Kernel did not start"

        # Execute code
        bridge.send({
            "action": "execute",
            "code": "print('Hello from test!')",
            "cell_id": "cell-0"
        })

        # Collect messages until idle
        messages = []
        while True:
            msg = bridge.read_message(timeout=10)
            if msg is None:
                break
            messages.append(msg)
            if msg.get("type") == "status" and msg.get("state") == "idle":
                break

        # Verify we got expected message types
        msg_types = [m["type"] for m in messages]
        assert "execute_request" in msg_types, "Missing execute_request"
        assert "output" in msg_types, "Missing output"

        # Find the output message
        output_msg = next((m for m in messages if m["type"] == "output"), None)
        assert output_msg is not None
        assert output_msg["output"]["output_type"] == "stream"
        assert "Hello from test!" in output_msg["output"]["text"]

        print("PASS: Code execution works")
    finally:
        bridge.stop()


def test_execution_count():
    """Test that execution count increments."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute twice
        for i in range(2):
            bridge.send({
                "action": "execute",
                "code": "import time; time.sleep(0.05)",
                "cell_id": f"cell-{i}"
            })
            # Wait for idle
            while True:
                msg = bridge.read_message(timeout=10)
                if msg and msg.get("type") == "status" and msg.get("state") == "idle":
                    assert msg["cell_id"] == f"cell-{i}"
                    assert msg["duration_ms"] >= 50
                    break

        # Execute a third time and check execution count
        bridge.send({
            "action": "execute",
            "code": "y = 2",
            "cell_id": "cell-2"
        })

        exec_input = bridge.wait_for_message("execute_input", timeout=10)
        assert exec_input is not None
        assert exec_input["execution_count"] == 3, f"Expected count 3, got {exec_input['execution_count']}"

        print("PASS: Execution count increments correctly")
    finally:
        bridge.stop()


def test_execute_result():
    """Test execute_result output type."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute expression (should produce execute_result)
        bridge.send({
            "action": "execute",
            "code": "1 + 1",
            "cell_id": "cell-0"
        })

        # Collect until idle
        messages = []
        while True:
            msg = bridge.read_message(timeout=10)
            if msg is None:
                break
            messages.append(msg)
            if msg.get("type") == "status" and msg.get("state") == "idle":
                break

        # Find execute_result
        result_msg = next(
            (m for m in messages if m["type"] == "output" and
             m["output"]["output_type"] == "execute_result"),
            None
        )
        assert result_msg is not None, "Missing execute_result output"
        assert "2" in result_msg["output"]["data"]["text/plain"]

        print("PASS: Execute result works")
    finally:
        bridge.stop()


def test_error_handling():
    """Test error output from invalid code."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute invalid code
        bridge.send({
            "action": "execute",
            "code": "undefined_variable",
            "cell_id": "cell-0"
        })

        # Collect until idle
        messages = []
        while True:
            msg = bridge.read_message(timeout=10)
            if msg is None:
                break
            messages.append(msg)
            if msg.get("type") == "status" and msg.get("state") == "idle":
                break

        # Find error output
        error_msg = next(
            (m for m in messages if m["type"] == "output" and
             m["output"]["output_type"] == "error"),
            None
        )
        assert error_msg is not None, "Missing error output"
        assert error_msg["output"]["ename"] == "NameError"

        print("PASS: Error handling works")
    finally:
        bridge.stop()


def test_skipped_request_has_no_duration():
    """After an error the kernel skips what is queued. That is not a run of 0 ms."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.wait_for_message("ready", timeout=5)
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        bridge.send({"action": "execute", "code": "import time; time.sleep(0.5); 1 / 0", "cell_id": "fails"})
        bridge.send({"action": "execute", "code": "print(1)", "cell_id": "skipped"})
        ended = {}
        while "skipped" not in ended:
            msg = bridge.read_message(timeout=10)
            assert msg, f"No answer for both cells: {ended}"
            assert (msg["type"], msg.get("cell_id")) != ("execute_input", "skipped"), "The kernel should skip it"
            if msg["type"] == "status" and msg["state"] == "idle":
                ended[msg["cell_id"]] = msg
        assert ended["fails"]["duration_ms"] >= 500, ended
        assert "duration_ms" not in ended["skipped"], ended
        print("PASS: Skipped request has no duration")

    finally:
        bridge.stop()


def test_stdin_input_request_reply():
    """Test input_request/input_reply roundtrip."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute code that requires stdin input
        bridge.send({
            "action": "execute",
            "code": "name = input('Name: '); print('Hello', name)",
            "cell_id": "cell-input"
        })

        input_req = bridge.wait_for_message("input_request", timeout=10)
        assert input_req is not None, "Missing input_request"
        assert input_req.get("request_id"), "Missing request_id in input_request"
        assert "Name:" in input_req.get("prompt", ""), "Unexpected prompt"

        bridge.send({
            "action": "input_reply",
            "request_id": input_req["request_id"],
            "value": "Mohan",
        })

        messages = []
        while True:
            msg = bridge.read_message(timeout=10)
            if msg is None:
                break
            messages.append(msg)
            if msg.get("type") == "status" and msg.get("state") == "idle":
                break

        output_msg = next(
            (
                m for m in messages
                if m.get("type") == "output"
                and m.get("output", {}).get("output_type") == "stream"
                and "Hello Mohan" in m.get("output", {}).get("text", "")
            ),
            None,
        )
        assert output_msg is not None, "Missing expected stream output after input_reply"

        print("PASS: Stdin input_request/input_reply works")
    finally:
        bridge.stop()


def test_interrupt():
    """Test kernel interrupt."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute long-running code
        bridge.send({
            "action": "execute",
            "code": "import time; time.sleep(60)",
            "cell_id": "cell-0"
        })

        # Wait for busy state
        bridge.wait_for_message("status", timeout=5)

        # Interrupt
        time.sleep(0.5)  # Give kernel time to start execution
        bridge.send({"action": "interrupt"})

        # Should get interrupted message
        msg = bridge.wait_for_message("interrupted", timeout=10)
        assert msg is not None, "Interrupt did not work"

        print("PASS: Kernel interrupt works")
    finally:
        bridge.stop()


def test_interrupt_ends_a_top_level_await():
    """The kernel would notice the interrupt only when something else happens in its event loop."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.wait_for_message("ready", timeout=5)
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        bridge.send({"action": "execute", "code": "import asyncio; await asyncio.sleep(60)", "cell_id": "cell-0"})
        assert bridge.wait_for_message("execute_input", timeout=5)
        time.sleep(0.5)  # Give the cell time to reach the await
        bridge.send({"action": "interrupt"})
        output = bridge.wait_for_message("output", timeout=5)
        assert output and output["output"]["ename"] == "CancelledError", output

        time.sleep(0.5)  # The kernel skips what arrives right after an error
        bridge.send({"action": "execute", "code": "print('next')", "cell_id": "cell-1"})
        output = bridge.wait_for_message("output", timeout=5)
        assert output and output["output"]["text"] == "next\n", output
        print("PASS: An interrupt ends a top-level await")
    finally:
        bridge.stop()


def test_inspect_does_not_wait_for_a_cell_that_just_started():
    """The kernel would answer only after the cell, and nothing else is handled meanwhile."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.wait_for_message("ready", timeout=5)
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        bridge.send({"action": "execute", "code": "import time; time.sleep(60)", "cell_id": "cell-0"})
        started = time.time()
        for name in ("a", "b", "c"):
            bridge.send({"action": "inspect", "code": name, "cursor_pos": 1, "request_id": name})
        bridge.send({"action": "interrupt"})
        for name in ("a", "b", "c"):
            reply = bridge.wait_for_message("inspect_reply", timeout=10)
            assert reply and reply["request_id"] == name, reply
            assert reply["busy"] and not reply["found"], reply
        assert bridge.wait_for_message("interrupted", timeout=10)
        assert time.time() - started < 5, f"The interrupt was sent after {time.time() - started:.1f} s"
        print("PASS: Inspect does not wait for a running cell")
    finally:
        bridge.stop()


def test_commands_do_not_wait_for_an_inspection():
    """An object can take long to show itself."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.wait_for_message("ready", timeout=5)
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)
        bridge.send({
            "action": "execute",
            "code": "import time\nclass Slow:\n    def __repr__(self):\n        for _ in range(100): time.sleep(0.1)\nslow, x = Slow(), 5",
            "cell_id": "cell-0",
        })
        while bridge.wait_for_message("status", timeout=10).get("duration_ms") is None:
            pass
        time.sleep(0.2)

        def inspect(name):
            bridge.send({"action": "inspect", "code": name, "cursor_pos": len(name), "request_id": name})

        inspect("slow")
        time.sleep(0.5)
        started = time.time()
        bridge.send({"action": "ping"})
        assert bridge.wait_for_message("pong", timeout=10)
        inspect("x")  # The kernel is not asked, so an interrupt leaves nothing behind.
        reply = bridge.wait_for_message("inspect_reply", timeout=10)
        assert reply["request_id"] == "x" and reply["busy"], reply
        bridge.send({"action": "interrupt"})
        assert bridge.wait_for_message("interrupted", timeout=10)
        bridge.send({"action": "execute", "code": "print('next')", "cell_id": "cell-1"})
        assert bridge.wait_for_message("output", timeout=10)["output"]["text"] == "next\n"
        assert time.time() - started < 3, f"This took {time.time() - started:.1f} s"
        while bridge.wait_for_message("status", timeout=10).get("duration_ms") is None:
            pass
        time.sleep(0.2)
        inspect("x")
        reply = bridge.wait_for_message("inspect_reply", timeout=10)
        assert reply["request_id"] == "x" and reply["found"], reply
        print("PASS: Commands do not wait for an inspection")
    finally:
        bridge.stop()


def test_restart():
    """Test kernel restart."""
    bridge = KernelBridgeTest()
    try:
        bridge.start()
        bridge.read_message()  # consume ready

        # Start kernel
        bridge.send({"action": "start", "kernel_name": "python3"})
        bridge.wait_for_message("kernel_started", timeout=30)

        # Execute to set a variable
        bridge.send({
            "action": "execute",
            "code": "test_var = 'before_restart'",
            "cell_id": "cell-before-restart"
        })
        while True:
            msg = bridge.read_message(timeout=10)
            if msg and msg.get("type") == "status" and msg.get("state") == "idle":
                break

        # Restart - collect all messages until we see 'restarted'
        bridge.send({"action": "restart"})

        # Read messages until we get 'restarted' or timeout
        restarted = False
        start = time.time()
        while time.time() - start < 60:
            msg = bridge.read_message(timeout=1)
            if msg and msg.get("type") == "restarted":
                restarted = True
                break

        assert restarted, "Restart did not complete"

        # Wait a moment for kernel to be ready
        time.sleep(1)

        # Try to access the variable (should fail)
        bridge.send({
            "action": "execute",
            "code": "test_var",
            "cell_id": "cell-after-restart"
        })

        # Should get error (variable doesn't exist)
        messages = []
        while True:
            msg = bridge.read_message(timeout=10)
            if msg is None:
                break
            messages.append(msg)
            if msg.get("type") == "status" and msg.get("state") == "idle":
                break

        error_msg = next(
            (m for m in messages if m["type"] == "output" and
             m["output"]["output_type"] == "error"),
            None
        )
        assert error_msg is not None, "Variable should not exist after restart"

        print("PASS: Kernel restart works")
    finally:
        bridge.stop()


def report(**result):
    """Tell tests/run_all.lua how a test went, if it started this file."""
    if path := os.environ.get("IPYNB_TEST_RESULTS"):
        with open(path, "a") as results:
            results.write(json.dumps(result) + "\n")


def run_test(test) -> str | None:
    """Run one test and return its error, if any."""
    print(f"\n--- {test.__name__} ---")
    try:
        test()
        return None
    except AssertionError as e:
        print(f"FAIL: {e}")
        return str(e)
    except Exception as e:
        print(f"ERROR: {e}")
        return repr(e)


def run_all_tests():
    """Run all tests."""
    tests = [
        test_fast_output_finds_requesting_cell,
        test_messages_from_two_threads_do_not_share_a_line,
        test_shutdown_while_the_same_thread_is_sending,
        test_large_stderr_is_read_and_only_its_end_kept,
        test_failed_restart_says_which_command_failed,
        test_a_kernel_that_was_started_elsewhere_is_never_restarted,
        test_a_connected_kernel_is_asked_to_interrupt_and_need_not_answer,
        test_after_a_break_an_answer_that_overtakes_a_cell_does_not_end_it,
        test_after_a_break_the_bridge_asks_until_it_hears_an_answer,
        test_late_output_finds_its_run,


        test_output_waits_for_neovim_and_arrives_complete,
        test_only_the_end_waits_when_neovim_cuts_the_output,
        test_each_run_of_a_cell_has_its_own_limits,
        test_output_that_neovim_never_takes_is_limited,
        test_many_small_pieces_are_limited_too,
        test_clear_output_and_display_ids_are_passed_on,
        test_cleared_output_does_not_wait_for_neovim,
        test_long_text_clears_the_cell_once,
        test_a_cell_is_still_cleared_when_the_output_that_does_it_is_dropped,
        test_the_last_update_of_a_display_arrives_and_earlier_ones_do_not_wait,
        test_updates_of_ever_new_displays_are_limited,
        test_every_order_of_displays_updates_and_clears_ends_in_the_same_state,
        test_bridge_ready,
        test_ping_pong,
        test_kernel_start,
        test_code_execution,
        test_execution_count,
        test_execute_result,
        test_error_handling,
        test_skipped_request_has_no_duration,
        test_stdin_input_request_reply,
        test_interrupt,
        test_interrupt_ends_a_top_level_await,
        test_inspect_does_not_wait_for_a_cell_that_just_started,
        test_commands_do_not_wait_for_an_inspection,
        test_restart,
    ]

    print("=" * 60)
    print("Running kernel bridge tests")
    print("=" * 60)

    passed = 0
    failed = 0

    retries = os.environ.get("IPYNB_TEST_RETRIES", "").split(",")

    for test in tests:
        name = test.__name__
        error = run_test(test)
        if error is not None and name in retries:
            report(status="retry", name=name, error=error)
            error = run_test(test)
        if error is None:
            report(status="pass", name=name)
            passed += 1
        else:
            report(status="fail", name=name, error=error)
            failed += 1

    report(status="done")
    print("\n" + "=" * 60)
    print(f"Results: {passed} passed, {failed} failed")
    print("=" * 60)

    return failed == 0


if __name__ == "__main__":
    success = run_all_tests()
    sys.exit(0 if success else 1)
