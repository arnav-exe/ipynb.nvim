#!/usr/bin/env python3
"""
Jupyter kernel bridge for ipynb.nvim

Communicates with Neovim via JSON over stdin/stdout.
Uses jupyter_client to manage kernel connections.
"""

import asyncio
from collections import Counter, OrderedDict, deque
from datetime import datetime
import json
import os
import signal
import subprocess
import sys
import threading
import queue
import time
import uuid
from typing import Optional, Dict, Any

from inspect_parsers import get_parser


try:
    import jupyter_client
    import zmq
    from zmq.utils.monitor import recv_monitor_message
except ImportError:
    print(json.dumps({
        "type": "error",
        "error": "jupyter_client not installed. Install with: pip install jupyter_client"
    }), flush=True)
    sys.exit(1)


class KernelBridge:
    """Manages a Jupyter kernel connection and handles message passing."""

    # Say so when a kernel that we only connected to is out of reach for longer.
    MAX_SECONDS_SILENT = 10
    # How long a kernel that we only connected to may take to confirm an interrupt
    MAX_SECONDS_TO_INTERRUPT = 2

    # These are sent in this order, so they wait behind output that Neovim is not ready for.
    IN_ORDER = {"output", "update_display", "status", "execute_input", "restarted", "kernel_died"}
    # Printed text is sent in parts of at most this many characters.
    MAX_TEXT = 1 << 16
    # The sizes below are roughly the memory that messages can need, here and in Neovim: BASE_SIZE
    # for each message, 4 bytes for each printed character, and 1 for each character of other data.
    BASE_SIZE = 1000
    # Output that is sent before Neovim says that it has received it
    MAX_AHEAD = 1 << 22
    # Output of one run that waits for Neovim. It is more than Neovim keeps, so what fits there is never dropped.
    MAX_WAITING = 220 << 20
    # What is left of it when there is more, or when Neovim already cuts the output of the run
    END_WAITING = 1 << 18
    # Display ids to remember, more than a cell in Neovim keeps
    MAX_DISPLAYS = 20_000

    def __init__(self):
        self.kernel_manager: Optional[jupyter_client.KernelManager] = None
        self.kernel_client: Optional[jupyter_client.KernelClient] = None
        self.kernel_name: str = "python3"
        self.kernel_language: Optional[str] = None
        self.execution_count: int = 0
        self.pending_executions: Dict[str, Dict[str, Any]] = {}
        self.executions_lock = threading.Lock()
        # The last run of each cell that has ended: a thread or task that it started can still print.
        self.ended_executions: Dict[str, Dict[str, Any]] = {}
        self.last_executed: Dict[str, Any] = {}
        # Re-entrant: SIGTERM can stop the main thread while it holds the lock,
        # and shutdown() then sends one more message.
        self.send_lock = threading.RLock()
        self.pause_iopub = threading.Event()
        self.iopub_thread: Optional[threading.Thread] = None
        self.stdin_thread: Optional[threading.Thread] = None
        self.pending_input_requests: Dict[str, Dict[str, Any]] = {}
        self.running = True
        self.shutting_down = False
        self.owns_kernel = False
        self.connection_events: Optional[zmq.Socket] = None
        self.lost_since: Optional[float] = None
        self.seconds_lost = 0
        self.said_lost = False
        self.quiet_answers = 0
        self.ask_again: Optional[tuple] = None  # when, and how long to wait after that
        self.connection_file_existed = False
        self.kernel_session: Optional[str] = None
        self.kernel_stderr = bytearray()
        self.stderr_thread: Optional[threading.Thread] = None
        self.output_queue = queue.Queue()
        self.commands: "queue.Queue[Optional[str]]" = queue.Queue()
        self.inspection: Optional[tuple] = None  # msg_id, request_id and deadline of the one that has no answer yet
        self.interrupt_request: Optional[tuple] = None  # the same for an interrupt of a kernel that is not ours
        self.waiting: deque = deque()
        self.waiting_changed = threading.Condition()
        self.waiting_size: Counter = Counter()  # by run
        # By display id: the update that waits, the last output that waits (and whether there are others), and
        # for the ids used last, whether Neovim can have an output with it
        self.waiting_updates: Dict[str, Dict[str, Any]] = {}
        self.waiting_displays: Dict[str, tuple] = {}
        self.known_displays: "OrderedDict[str, bool]" = OrderedDict()
        self.sent_ahead = 0
        self.cut_runs: set = set()
        threading.Thread(target=self._send_waiting, daemon=True).start()

    def read_commands(self):
        """Read what Neovim sends in a thread, so that a command is noticed while the kernel has yet to answer another."""
        def reader():
            try:
                # Not sys.stdin itself: Python closes it at exit, and would fail while this thread reads it.
                with open(sys.stdin.fileno(), encoding=sys.stdin.encoding, errors=sys.stdin.errors, closefd=False) as stdin:
                    for line in stdin:
                        self.commands.put(line)
            finally:
                self.commands.put(None)

        threading.Thread(target=reader, daemon=True).start()

    def next_command(self) -> Optional[str]:
        """Wait for a command, or None at the end. Meanwhile, look for the answers of the kernel."""
        while self.inspection or self.interrupt_request:
            try:
                return self.commands.get_nowait()
            except queue.Empty:
                pass
            if self.interrupt_request:
                self._poll_interrupt()
            if self.inspection:
                self._poll_inspection()
        return self.commands.get()

    def send_message(self, msg: Dict[str, Any]):
        """Send a message to Neovim, after the output before it if it has to stay in order."""
        if msg["type"] not in self.IN_ORDER:
            self._write_message(msg)
            return
        with self.waiting_changed:
            if msg["type"] == "output":
                self._add_output(msg)
            elif msg["type"] == "update_display":
                self._add_update(msg)
            else:
                self.waiting.append(msg)
            self.waiting_changed.notify()

    @staticmethod
    def _run_of(msg: Dict[str, Any]) -> tuple:
        """Which run an output belongs to. One cell can have two: one that prints, and one that waits."""
        return msg.get("cell_id"), msg.get("run")

    def _add_output(self, msg: Dict[str, Any]):
        """Let an output wait for Neovim. The kernel cannot wait: ZMQ would drop its messages.

        A cell can print faster than Neovim takes it, and without end. Then only
        the end of what waits is kept, and the next message says what is missing.
        """
        run, output = self._run_of(msg), msg.get("output")
        if msg.get("clear"):
            self._drop_cleared(run)
        if not output:
            self._add_sized(msg, 0)
        elif output["output_type"] == "stream":
            text, last = output["text"], self.waiting[-1] if self.waiting else {}
            if (all(last.get(key) == value for key, value in msg.items() if key != "output")
                    and last.get("output", {}).get("name") == output["name"]
                    and len(last["output"]["text"]) + len(text) <= self.MAX_TEXT):
                last["output"]["text"] += text
                last["size"] += 4 * len(text)
                self.waiting_size[run] += 4 * len(text)
            else:
                for start in range(0, len(text), self.MAX_TEXT):
                    part = text[start:start + self.MAX_TEXT]
                    self._add_sized({**msg, "output": {**output, "text": part}}, 4 * len(part))
                    msg.pop("clear", None)
        elif output["output_type"] == "error":
            self.waiting.append(msg)  # without a size, it is never dropped
        else:
            self._add_sized(msg, self._size_of(output["data"]))
            display_id = msg.get("display_id")
            if display_id is not None:
                others = display_id in self.waiting_displays or self.known_displays.get(display_id, False)
                self.waiting_displays[display_id] = (msg, others)
        self._limit_waiting(run)

    def _limit_waiting(self, run: tuple):
        most = 2 * self.END_WAITING if run in self.cut_runs else self.MAX_WAITING
        if self.waiting_size[run] > most:
            self._drop_waiting(run)

    @staticmethod
    def _size_of(data: Dict[str, Any]) -> int:
        return sum(len(value if isinstance(value, str) else json.dumps(value)) for value in data.values())

    def _add_update(self, msg: Dict[str, Any]):
        """Let an update of a display wait for Neovim.

        It replaces what the last output with this id shows, if that still waits, and an earlier update. So
        there is at most one for each display that Neovim has, and none for output that is dropped.
        """
        display_id = msg["display_id"]
        display, others = self.waiting_displays.get(display_id, (None, self.known_displays.get(display_id, True)))
        if display:
            self._change_waiting(display, msg)
            self._limit_waiting(self._run_of(display))
        if display_id in self.waiting_updates:
            self._change_waiting(self.waiting_updates[display_id], msg)
        elif others:
            msg["run"] = "updates"  # so that they have a limit of their own
            self.waiting_updates[display_id] = msg
            self._add_sized(msg, self._size_of(msg["data"]))
        self._limit_waiting((None, "updates"))

    def _change_waiting(self, msg: Dict[str, Any], new: Dict[str, Any]):
        """Replace what a waiting output or update shows."""
        self.waiting_size[self._run_of(msg)] -= msg["size"]
        msg.get("output", msg).update(data=new["data"], metadata=new["metadata"])
        msg["size"] = self.BASE_SIZE + self._size_of(new["data"])
        self.waiting_size[self._run_of(msg)] += msg["size"]

    def _end_waiting(self, msg: Dict[str, Any], sent: bool):
        """Update what is known about the waiting messages after one was sent or dropped."""
        self.waiting_size[self._run_of(msg)] -= msg.get("size", 0)
        display_id = msg.get("display_id")
        if self.waiting_updates.get(display_id) is msg:
            del self.waiting_updates[display_id]
        if "output" not in msg or display_id is None:
            return
        display, others = self.waiting_displays.get(display_id, (None, True))
        self.known_displays[display_id] = sent or others
        if len(self.known_displays) > self.MAX_DISPLAYS:
            self.known_displays.popitem(last=False)
        if display is msg:
            del self.waiting_displays[display_id]
            if not sent and others:
                # The other outputs still have to show the same, also those that wait
                if display_id in self.waiting_updates:
                    update = self.waiting_updates[display_id]
                    self.waiting.remove(update)
                    self._end_waiting(update, sent=False)
                self._add_update({"type": "update_display", "display_id": display_id,
                                  "data": msg["output"]["data"], "metadata": msg["output"]["metadata"]})

    def _drop_cleared(self, run: tuple):
        """Drop all waiting output of a run, which clear_output() has removed."""
        kept, dropped = deque(), []
        for msg in self.waiting:
            (dropped if msg["type"] == "output" and self._run_of(msg) == run else kept).append(msg)
        self.waiting = kept
        for msg in dropped:
            self._end_waiting(msg, sent=False)

    def _add_sized(self, msg: Dict[str, Any], size: int):
        msg["size"] = self.BASE_SIZE + size
        self.waiting.append(msg)
        self.waiting_size[self._run_of(msg)] += msg["size"]

    def _drop_waiting(self, run: tuple):
        """Drop the waiting output of a run, except the end."""
        missing, kept, dropped, dropping, clear = Counter(), deque(), [], True, False
        size = self.waiting_size[run]
        for msg in self.waiting:
            if dropping and msg.get("size") and self._run_of(msg) == run:
                missing.update(msg.pop("missing", {}))
                clear = msg.pop("clear", clear)
                size -= msg["size"]
                dropping = size >= self.END_WAITING
                if dropping:
                    dropped.append(msg)
                    if "output" in msg:
                        text = msg["output"].get("text")
                        missing.update({"outputs": 1} if text is None else {"lines": text.count("\n"), "text": len(text)})
                    continue
                if missing:
                    msg["missing"] = dict(missing)
            if clear and msg["type"] == "output" and self._run_of(msg) == run:
                msg["clear"], clear = True, False  # an error too, which has to stay
            kept.append(msg)
        self.waiting = kept
        for msg in dropped:
            self._end_waiting(msg, sent=False)

    def _send_waiting(self):
        """Send the messages that wait, but only as much output as Neovim is ready for."""
        def is_ready():
            if not self.waiting or not self.waiting[0].get("size"):
                return bool(self.waiting)
            # Most of what a cut run prints is thrown away, so do not keep Neovim busy with it.
            cut = self._run_of(self.waiting[0]) in self.cut_runs
            return self.sent_ahead < (self.END_WAITING if cut else self.MAX_AHEAD)

        while True:
            with self.waiting_changed:
                self.waiting_changed.wait_for(is_ready)
                msg = self.waiting.popleft()
                self.sent_ahead += msg.get("size", 0)
                self._end_waiting(msg, sent=True)
            try:
                self._write_message(msg)
            except (OSError, ValueError):
                return  # Neovim closed our stdout

    def output_received(self, size: int, run: tuple, cut: bool):
        """Neovim has received output of this size, and is cutting what this run prints or not."""
        with self.waiting_changed:
            self.sent_ahead -= size
            if cut:
                self.cut_runs.add(run)
                self._drop_waiting(run)
            else:
                self.cut_runs.discard(run)
            self.waiting_changed.notify()

    def _write_message(self, msg: Dict[str, Any]):
        """Write a JSON message to stdout."""
        # Unbuffered (PYTHONUNBUFFERED), print writes the text and the newline
        # separately, and another thread's message could get in between.
        with self.send_lock:
            print(json.dumps(msg), flush=True)

    def _launch_kernel(self, launch):
        """Call launch, keeping the new kernel's output away from our own.

        The kernel must not inherit our stdout, which carries the messages for
        Neovim, or our stderr, which Neovim shows as notifications. What cells
        write there still arrives over IOPub. Only the end of stderr is kept, to
        explain a failed start.
        """
        read_fd, write_fd = os.pipe()
        tail = self.kernel_stderr = bytearray()

        # Reads until the kernel is gone: a full pipe would block it.
        def reader():
            with open(read_fd, "rb", buffering=0) as pipe:
                for chunk in iter(lambda: pipe.read(65536), b""):
                    tail.extend(chunk)
                    del tail[:-4000]

        self.stderr_thread = threading.Thread(target=reader, daemon=True)
        self.stderr_thread.start()
        try:
            launch(stdout=subprocess.DEVNULL, stderr=write_fd)
        finally:
            os.close(write_fd)

    def _wait_for_launched_kernel(self):
        """Wait until the kernel answers. If it does not, say what it wrote to stderr."""
        try:
            self.kernel_client.wait_for_ready(timeout=30)
        except RuntimeError as e:
            self.stderr_thread.join(timeout=1)  # ends when the kernel is dead
            lines = self.kernel_stderr.decode(errors="replace").strip().splitlines()
            raise RuntimeError("\n".join([str(e), *lines[-10:]])) from e

    def start_kernel(self, kernel_name: str = "python3") -> bool:
        """Start a new Jupyter kernel."""
        try:
            self.kernel_name = kernel_name
            self.kernel_manager = jupyter_client.KernelManager(kernel_name=kernel_name)
            self.owns_kernel = True
            self._launch_kernel(self.kernel_manager.start_kernel)
            self.kernel_client = self.kernel_manager.client()
            self.kernel_client.start_channels()

            # Wait for kernel to be ready
            self._wait_for_launched_kernel()

            # Start iopub listener thread
            self._start_iopub_listener()
            self._start_stdin_listener()

            # Get language from kernelspec
            language = None
            try:
                language = self.kernel_manager.kernel_spec.language
            except Exception:
                pass
            self.kernel_language = language

            self.send_message({
                "type": "kernel_started",
                "kernel_name": kernel_name,
                "kernel_id": self.kernel_manager.kernel_id or "unknown",
                "language": language
            })
            return True
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Failed to start kernel: {str(e)}"
            })
            return False

    def connect_to_kernel(self, connection_file: str) -> bool:
        """Connect to an existing kernel via connection file."""
        try:
            self.kernel_manager = jupyter_client.KernelManager(connection_file=connection_file)
            self.kernel_manager.load_connection_file()
            self.connection_file_existed = True
            self.kernel_client = self.kernel_manager.client()
            self.kernel_client.start_channels()
            monitor = self.kernel_client.iopub_channel.socket.get_monitor_socket(
                zmq.EVENT_DISCONNECTED | zmq.EVENT_HANDSHAKE_SUCCEEDED
            )
            # jupyter_client 7 has asyncio sockets, whose poll() does not answer directly.
            self.connection_events = zmq.Socket.shadow(monitor.underlying)
            self.kernel_client.wait_for_ready(timeout=30)
            self.settle_executions()

            self._start_iopub_listener()
            self._start_stdin_listener()

            language = None
            try:
                language = self.kernel_manager.kernel_spec.language
            except Exception:
                pass
            self.kernel_language = language

            self.send_message({
                "type": "kernel_connected",
                "connection_file": connection_file
            })
            return True
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Failed to connect to kernel: {str(e)}"
            })
            return False

    def _cause_of_death(self) -> Optional[str]:
        """What to tell the user if the kernel is gone, or None if it is still there."""
        if not self.owns_kernel:
            # Only the owner can see the process. A lost connection proves nothing,
            # and neither does a missing heartbeat: some kernels answer it only
            # between two cells. But an owner removes the file of a kernel that ended.
            self._follow_connection()
            exists = os.path.exists(self.kernel_manager.connection_file)
            if not self.lost_since:
                self.connection_file_existed = exists
            elif self.connection_file_existed and not exists:
                return "The kernel has ended. Use :NotebookKernelStart"
            return None
        if self.kernel_manager.is_alive():
            return None
        code = asyncio.run(self.kernel_manager.provisioner.poll())
        if code == -9:
            cause = "killed, maybe out of memory"
        elif code < 0:
            cause = signal.strsignal(-code) or f"signal {-code}"
        else:
            cause = f"exit code {code}"
        return f"Kernel died ({cause}). Use :NotebookKernelStart"

    def _follow_connection(self):
        """Notice when the connection to a kernel that is not ours breaks and returns.

        ZMQ restores it by itself, but what the kernel sent meanwhile is lost.
        """
        while self.connection_events.poll(0):
            if recv_monitor_message(self.connection_events)["event"] == zmq.EVENT_DISCONNECTED:
                self.lost_since = self.lost_since or time.monotonic()
                self.quiet_answers = 0
                self.ask_again = None
                self.last_executed = {}  # Another cell may run without us hearing of it.
                with self.executions_lock:
                    for info in self.pending_executions.values():
                        info["in_break"] = info["output_missing"] = True
            elif self.lost_since:
                self.seconds_lost = max(1, round(time.monotonic() - self.lost_since))
                self.lost_since = None
                with self.executions_lock:
                    running = [info for info in self.pending_executions.values() if "started_at" in info]
                for info in running:
                    self._say_output_is_missing(info)
                self.send_message({"type": "connection_back", "said_lost": self.said_lost})
                self.said_lost = False
                self._ask_to_settle()

        if self.ask_again and time.monotonic() > self.ask_again[0]:
            self._ask_to_settle(self.ask_again[1])
        if self.lost_since and not self.said_lost and time.monotonic() - self.lost_since > self.MAX_SECONDS_SILENT:
            self.said_lost = True
            self.send_message({"type": "connection_lost"})

    def _say_output_is_missing(self, info: Dict[str, Any]):
        """Say once, among the outputs of a cell that ran during a break, that some may be missing."""
        if info.pop("output_missing", False) and info["cell_id"]:
            self.send_message({
                "type": "output",
                "cell_id": info["cell_id"],
                "run": info.get("run"),
                "output": {
                    "output_type": "stream",
                    "name": "stderr",
                    "text": f"[No connection to the kernel for {self.seconds_lost} s. Anything printed meanwhile is missing.]\n"
                }
            })

    def _ask_to_settle(self, seconds: float = 1):
        """Have settle_executions called, and again if no answer is heard within that time.

        The first answer is lost if the kernel gives it before our subscription
        has reached it. But it can also be waiting for a long cell, so ask less
        and less often.
        """
        self.ask_again = (time.monotonic() + seconds, 2 * seconds)
        self.send_message({"type": "settle"})

    def settle_executions(self):
        """Ask the kernel something, to learn from the answer what we missed in a break."""
        with self.executions_lock:
            msg_id = self.kernel_client.kernel_info()
            self.pending_executions[msg_id] = {"cell_id": None, "settles": True}

    def _catch_up(self, msg: Dict[str, Any], msg_id: str, exec_info: Dict[str, Any]):
        """Work out from a message what we missed in a break."""
        busy = msg["msg_type"] == "status" and msg["content"]["execution_state"] == "busy"
        exec_info.pop("ended", None)
        if exec_info.get("in_break") and not exec_info.get("settles"):
            self.quiet_answers = 0
            # The kernel runs them in order, so the earlier ones have ended. Keep
            # them, in case that this one was sent just after the connection broke.
            for info in self._executions_before(msg_id).values():
                if "in_break" in info and not info.get("ended"):
                    info["ended"] = True
                    self.send_message({"type": "status", "state": "idle", "cell_id": info["cell_id"], "run": info.get("run")})
        if busy:
            exec_info.pop("output_missing", None)
        elif exec_info.get("settles"):
            if msg["msg_type"] == "status" and "in_break" not in exec_info:
                self._settle(msg_id, msg["header"].get("session"))
        elif exec_info.get("output_missing"):
            if "started_at" not in exec_info:  # It started during the break.
                self.send_message({"type": "status", "state": "busy", "cell_id": exec_info["cell_id"], "run": exec_info.get("run")})
            self._say_output_is_missing(exec_info)

    def _executions_before(self, msg_id: str) -> Dict[str, Dict[str, Any]]:
        with self.executions_lock:
            requests = list(self.pending_executions.items())
        return dict(requests[:[key for key, _ in requests].index(msg_id)])

    def _settle(self, msg_id: str, session: Optional[str]):
        """Handle the answer to settle_executions."""
        self.ask_again = None
        restarted = self.kernel_session not in (None, session)
        self.kernel_session = session
        # What we sent before the break came over another connection, and
        # ipykernel 6 reads both in turn. So this answer can overtake a cell, but
        # not a second time: then the cell would have been heard in between.
        self.quiet_answers += 1
        over = {
            key: info for key, info in self._executions_before(msg_id).items()
            if "in_break" not in info or restarted or self.quiet_answers >= 2
        }
        with self.executions_lock:
            for key in over:
                self._end_execution(key)
            waiting = any("in_break" in info for info in self.pending_executions.values())
        if restarted:  # by its owner
            self.ended_executions.clear()
            self.pending_input_requests.clear()
            self.send_message({"type": "restarted"})
        for info in over.values():
            if not (restarted and "in_break" in info):
                self._say_output_is_missing(info)
                self.send_message({"type": "status", "state": "idle", "cell_id": info["cell_id"], "run": info.get("run")})
        if waiting:
            self._ask_to_settle()

    def _end_execution(self, msg_id: str):
        """Stop tracking an execution, but keep the cell for what a thread or task of it prints later."""
        info = self.pending_executions.pop(msg_id)
        if not info["cell_id"]:
            return
        if "started_at" in info and not info.get("executed") and "in_break" not in info:
            info = self.last_executed  # The kernel skipped it, so see _find_execution.
        # What an earlier run of the same cell prints is not shown any more.
        self.ended_executions = {
            key: ended for key, ended in self.ended_executions.items()
            if ended is info or ended.get("cell_id") != info.get("cell_id")
        }
        self.ended_executions[msg_id] = info

    def _find_execution(self, parent_header: Dict[str, Any]) -> Dict[str, Any]:
        """Find the execution that an output belongs to.

        Since ipykernel 7.1, the output of a thread names the latest request of
        any kind, unless the thread itself has chosen one. If that request ran no
        cell, an inspection for example, the output goes to the last cell that ran.
        """
        msg_id = parent_header.get("msg_id", "")
        with self.executions_lock:
            info = self.pending_executions.get(msg_id) or self.ended_executions.get(msg_id, {})
        if (
            not info.get("cell_id")
            and parent_header.get("msg_type") != "execute_request"
            and parent_header.get("session") == self.kernel_client.session.session
        ):
            return self.last_executed
        return info

    def _start_iopub_listener(self):
        """Start a thread to listen for iopub messages."""
        def listener():
            while self.running and self.kernel_client and not self.pause_iopub.is_set():
                try:
                    msg = self.kernel_client.get_iopub_msg(timeout=0.5)
                    if not self.owns_kernel:
                        self._follow_connection()
                    self._handle_iopub_message(msg)
                except queue.Empty:
                    cause = self._cause_of_death()
                    # Not if a restart or shutdown() ends it.
                    if cause and self.running and not self.pause_iopub.is_set():
                        self.send_message({"type": "kernel_died", "error": cause})
                        return
                except Exception as e:
                    if self.running:
                        self.send_message({
                            "type": "error",
                            "error": f"IOPub listener error: {str(e)}"
                        })

        self.iopub_thread = threading.Thread(target=listener, daemon=True)
        self.iopub_thread.start()

    def _start_stdin_listener(self):
        """Start a thread to listen for stdin messages."""
        def listener():
            while self.running and self.kernel_client:
                try:
                    msg = self.kernel_client.get_stdin_msg(timeout=0.5)
                    self._handle_stdin_message(msg)
                except queue.Empty:
                    continue
                except Exception as e:
                    if self.running:
                        self.send_message({
                            "type": "error",
                            "error": f"Stdin listener error: {str(e)}"
                        })

        self.stdin_thread = threading.Thread(target=listener, daemon=True)
        self.stdin_thread.start()

    def _clear_input_requests_for_msg(self, msg_id: str):
        """Remove pending stdin requests associated with an execution message."""
        to_remove = [
            request_id
            for request_id, request in self.pending_input_requests.items()
            if request.get("msg_id") == msg_id
        ]
        for request_id in to_remove:
            self.pending_input_requests.pop(request_id, None)

    def _handle_iopub_message(self, msg: Dict[str, Any]):
        """Handle a message from the iopub channel."""
        msg_type = msg.get("msg_type", "")
        content = msg.get("content", {})
        parent_header = msg.get("parent_header", {})
        msg_id = parent_header.get("msg_id", "")

        # Find the cell this message belongs to
        with self.executions_lock:
            exec_info = self.pending_executions.get(msg_id, {})

        if msg_type == "status" and parent_header.get("msg_type") == "interrupt_request":
            return  # The kernel answers it beside a running cell, so this does not say that it is idle.

        if exec_info and not self.owns_kernel and not self.lost_since:
            self._catch_up(msg, msg_id, exec_info)

        if msg_type not in ("status", "execute_input"):
            exec_info = self._find_execution(parent_header)
        cell_id = exec_info.get("cell_id")
        run = exec_info.get("run")

        extra = {}
        display_id = (content.get("transient") or {}).get("display_id")
        if isinstance(display_id, str):
            extra["display_id"] = display_id
        shows_something = msg_type in ("execute_result", "display_data", "error") or content.get("text")
        if shows_something and exec_info.pop("clear_next", False):
            extra["clear"] = True

        if msg_type == "status":
            execution_state = content.get("execution_state", "")
            status = {"type": "status", "state": execution_state, "cell_id": cell_id, "run": run}
            timestamp = msg.get("header", {}).get("date")
            if cell_id and isinstance(timestamp, datetime):
                if execution_state == "busy":
                    exec_info["started_at"] = timestamp
                elif execution_state == "idle" and "started_at" in exec_info and exec_info.get("executed"):
                    duration = (timestamp - exec_info["started_at"]).total_seconds()
                    if duration >= 0:
                        status["duration_ms"] = round(duration * 1000)
            self.send_message(status)
            if execution_state == "idle":
                with self.executions_lock:
                    if msg_id in self.pending_executions:
                        self._end_execution(msg_id)
                self._clear_input_requests_for_msg(msg_id)

        elif msg_type == "stream":
            self.send_message({
                "type": "output",
                "cell_id": cell_id,
                "run": run,
                **extra,
                "output": {
                    "output_type": "stream",
                    "name": content.get("name", "stdout"),
                    "text": content.get("text", "")
                }
            })

        elif msg_type == "execute_result":
            self.send_message({
                "type": "output",
                "cell_id": cell_id,
                "run": run,
                **extra,
                "output": {
                    "output_type": "execute_result",
                    "execution_count": content.get("execution_count"),
                    "data": content.get("data", {}),
                    "metadata": content.get("metadata", {})
                }
            })

        elif msg_type == "display_data":
            self.send_message({
                "type": "output",
                "cell_id": cell_id,
                "run": run,
                **extra,
                "output": {
                    "output_type": "display_data",
                    "data": content.get("data", {}),
                    "metadata": content.get("metadata", {})
                }
            })

        elif msg_type == "error":
            self.send_message({
                "type": "output",
                "cell_id": cell_id,
                "run": run,
                **extra,
                "output": {
                    "output_type": "error",
                    "ename": content.get("ename", "Error"),
                    "evalue": content.get("evalue", ""),
                    "traceback": content.get("traceback", [])
                }
            })

        elif msg_type == "update_display_data" and extra:
            self.send_message({
                "type": "update_display",
                **extra,
                "data": content.get("data", {}),
                "metadata": content.get("metadata", {})
            })

        elif msg_type == "clear_output":
            if content.get("wait"):
                exec_info["clear_next"] = True  # when the next output arrives, so that nothing flickers
            else:
                self.send_message({"type": "output", "cell_id": cell_id, "run": run, "clear": True})

        elif msg_type == "execute_input":
            # Execution started. A request that the kernel skips, because an earlier one
            # failed, gets busy and idle too, but never this.
            exec_info["executed"] = True
            self.last_executed = exec_info
            self.send_message({
                "type": "execute_input",
                "cell_id": cell_id,
                "run": run,
                "execution_count": content.get("execution_count")
            })

    def _handle_stdin_message(self, msg: Dict[str, Any]):
        """Handle a message from the stdin channel."""
        if msg.get("msg_type") != "input_request":
            return

        content = msg.get("content", {})
        parent_header = msg.get("parent_header", {})
        parent_msg_id = parent_header.get("msg_id", "")

        with self.executions_lock:
            exec_info = self.pending_executions.get(parent_msg_id, {})
        cell_id = exec_info.get("cell_id")

        request_id = uuid.uuid4().hex
        self.pending_input_requests[request_id] = {
            "msg_id": parent_msg_id,
            "cell_id": cell_id,
        }

        self.send_message({
            "type": "input_request",
            "request_id": request_id,
            "cell_id": cell_id,
            "run": exec_info.get("run"),
            "prompt": content.get("prompt", ""),
            "password": bool(content.get("password", False)),
        })

    def execute(
        self,
        code: str,
        cell_id: str,
        user_expressions: Optional[Dict[str, str]] = None,
        run: Optional[int] = None,
        stop_on_error: bool = True,
    ) -> Optional[str]:
        """Execute code in the kernel with optional user_expressions for namespace capture.

        The messages about it repeat run, because the same cell can be sent again
        before this execution has ended.
        """
        if not self.kernel_client:
            self.send_message({
                "type": "error",
                "error": "No kernel connected",
                "cell_id": cell_id
            })
            return None

        try:
            # A fast reply can reach either listener before execute() returns its ID.
            with self.executions_lock:
                msg_id = self.kernel_client.execute(
                    code, user_expressions=user_expressions or {}, stop_on_error=stop_on_error
                )
                self.pending_executions[msg_id] = {
                    "cell_id": cell_id,
                    "run": run,
                    "code": code,
                    "has_user_expressions": bool(user_expressions)
                }
                if self.lost_since or self.ask_again:  # not heard, or not for sure
                    self.pending_executions[msg_id]["output_missing"] = True
            self.send_message({
                "type": "execute_request",
                "cell_id": cell_id,
                "msg_id": msg_id
            })

            # If user_expressions provided, wait for execute_reply on shell channel
            if user_expressions:
                self._wait_for_execute_reply(msg_id, cell_id)

            return msg_id
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Execution failed: {str(e)}",
                "cell_id": cell_id
            })
            return None

    def _wait_for_execute_reply(self, msg_id: str, cell_id: str):
        """Wait for execute_reply on shell channel and extract user_expressions results."""
        try:
            # Poll shell channel for the execute_reply (with timeout)
            while True:
                reply = self.kernel_client.get_shell_msg(timeout=10)
                if not reply:
                    break
                # Check if this is the reply for our execution
                if reply.get("parent_header", {}).get("msg_id") == msg_id:
                    if reply.get("msg_type") == "execute_reply":
                        content = reply.get("content", {})
                        user_expr_results = content.get("user_expressions", {})

                        # Extract __ns__ result if present
                        ns_result = user_expr_results.get("__ns__", {})
                        if ns_result.get("status") == "ok":
                            ns_data = ns_result.get("data", {}).get("text/plain", "{}")
                            self.send_message({
                                "type": "namespace",
                                "cell_id": cell_id,
                                "namespace_repr": ns_data
                            })
                        elif ns_result.get("status") == "error":
                            # user_expressions evaluation failed, don't crash
                            pass
                        break
        except Exception as e:
            # Don't fail execution if namespace capture fails
            self.send_message({
                "type": "error",
                "error": f"Warning: Failed to capture namespace: {str(e)}"
            })

    def interrupt(self):
        """Interrupt the kernel."""
        self.inspection = None
        if self.kernel_manager:
            try:
                if self.owns_kernel:
                    self.kernel_manager.interrupt_kernel()
                    self._interrupted()
                elif self.lost_since:
                    raise RuntimeError("there is no connection to the kernel")
                else:
                    # Only the kernel itself knows its process: the one that listens on its port can be a
                    # tunnel, or a fork of a kernel that has died. So ask it, and never send a signal.
                    # Its kernelspec would not tell whether it can: ipykernel's says nothing about it.
                    msg = self.kernel_client.session.msg("interrupt_request", {})
                    self.kernel_client.control_channel.send(msg)
                    self.interrupt_request = (msg["header"]["msg_id"], time.monotonic() + self.MAX_SECONDS_TO_INTERRUPT)
            except Exception as e:
                self.send_message({
                    "type": "error",
                    "error": f"Failed to interrupt: {str(e)}"
                })

    def _poll_interrupt(self):
        """Look for the answer of a kernel that is not ours to an interrupt."""
        msg_id, deadline = self.interrupt_request
        error = None
        try:
            reply = self.kernel_client.get_control_msg(timeout=0.05)
            if reply["parent_header"].get("msg_id") != msg_id:
                return
            if reply["content"].get("status") == "error":
                error = reply["content"].get("evalue")
        except queue.Empty:
            if time.monotonic() < deadline:
                return
            error = "the kernel does not answer. Try it where the kernel was started"
        except Exception as e:
            error = str(e)
        self.interrupt_request = None
        if error is None:
            self._interrupted()
        else:
            self.send_message({"type": "error", "error": f"Failed to interrupt: {error}"})

    def _interrupted(self):
        # A cell that waits in a top-level await notices the interrupt only when
        # something else happens in its event loop, such as a request that arrives.
        self.kernel_client.kernel_info()
        self.pending_input_requests.clear()
        self.send_message({"type": "interrupted"})

    def restart(self):
        """Restart the kernel."""
        self.inspection = None
        if not self.owns_kernel:
            # jupyter_client would end it, or start a second one beside it.
            self.send_message({
                "type": "error",
                "error": "Failed to restart: the kernel was started elsewhere",
                "action": "restart"
            })
        elif self.kernel_manager:
            try:
                # wait_for_ready reads IOPub as well as shell. Give it the
                # channel exclusively until the new kernel has answered.
                self.pause_iopub.set()
                if self.iopub_thread:
                    self.iopub_thread.join()
                try:
                    self._launch_kernel(self.kernel_manager.restart_kernel)
                    # Drop what the old kernel sent. wait_for_ready would take an
                    # old reply for a sign that the new kernel is ready.
                    for receive in (self.kernel_client.get_shell_msg, self.kernel_client.get_iopub_msg):
                        try:
                            while True:
                                receive(timeout=0.1)
                        except queue.Empty:
                            pass
                    self._wait_for_launched_kernel()
                finally:
                    self.pause_iopub.clear()
                    self._start_iopub_listener()
                self.execution_count = 0
                with self.executions_lock:
                    self.pending_executions.clear()
                self.ended_executions.clear()
                self.last_executed = {}
                self.pending_input_requests.clear()
                self.send_message({"type": "restarted"})
            except Exception as e:
                self.send_message({
                    "type": "kernel_died",
                    "error": f"Failed to restart: {str(e)}",
                    "action": "restart"
                })

    def shutdown(self):
        """Shutdown the kernel."""
        if self.shutting_down:
            return
        self.shutting_down = True
        self.running = False
        self.pending_input_requests.clear()
        # Kill the kernel first, so nothing below can keep it alive. now=True
        # sends SIGKILL to its process group, which also stops a kernel stuck
        # holding the GIL; kernels we only connected to are not ours to kill,
        # and jupyter_client leaves them running.
        if self.owns_kernel and self.kernel_manager:
            try:
                self.kernel_manager.shutdown_kernel(now=True)
            except Exception:
                pass
        if self.kernel_client:
            try:
                self.kernel_client.stop_channels()
            except Exception:
                pass
        try:
            self.send_message({"type": "shutdown"})
        except (BrokenPipeError, OSError):
            pass  # Neovim already closed our stdout

    def input_reply(self, request_id: str, value: str):
        """Send stdin reply for a pending input request."""
        if not self.kernel_client:
            self.send_message({
                "type": "error",
                "error": "No kernel connected"
            })
            return

        if request_id not in self.pending_input_requests:
            self.send_message({
                "type": "error",
                "error": f"Unknown input request_id: {request_id}"
            })
            return

        try:
            self.kernel_client.input(value)
            self.pending_input_requests.pop(request_id, None)
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Failed to send input reply: {str(e)}"
            })

    def get_kernel_info(self):
        """Get kernel information."""
        if self.kernel_client:
            try:
                info = self.kernel_client.kernel_info()
                self.send_message({
                    "type": "kernel_info",
                    "info": info
                })
            except Exception as e:
                self.send_message({
                    "type": "error",
                    "error": f"Failed to get kernel info: {str(e)}"
                })
        else:
            self.send_message({
                "type": "kernel_info",
                "info": None,
                "connected": False
            })

    def is_alive(self) -> bool:
        """Check if the kernel is alive."""
        if self.kernel_manager:
            return self.kernel_manager.is_alive()
        return False

    def complete(self, code: str, cursor_pos: int):
        """Request code completion."""
        if not self.kernel_client:
            self.send_message({
                "type": "error",
                "error": "No kernel connected"
            })
            return

        try:
            msg_id = self.kernel_client.complete(code, cursor_pos)
            # Completions come back on shell channel
            reply = self.kernel_client.get_shell_msg(timeout=5)
            if reply and reply.get("msg_type") == "complete_reply":
                content = reply.get("content", {})
                self.send_message({
                    "type": "complete_reply",
                    "matches": content.get("matches", []),
                    "cursor_start": content.get("cursor_start", 0),
                    "cursor_end": content.get("cursor_end", cursor_pos),
                    "metadata": content.get("metadata", {})
                })
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Completion failed: {str(e)}"
            })

    def inspect(self, code: str, cursor_pos: int, detail_level: int = 0, request_id: Optional[str] = None):
        """Request variable/object inspection using Jupyter's inspect_request protocol.

        The answer is passed on by _poll_inspection, so that an interrupt does not wait for it.
        """
        if not self.kernel_client:
            self.send_message({
                "type": "error",
                "error": "No kernel connected"
            })
            return

        try:
            with self.executions_lock:
                # The kernel would answer only after the cell, or after an inspection that we gave up waiting for.
                busy = any("ended" not in info for info in self.pending_executions.values())
                if not busy:
                    msg_id = self.kernel_client.inspect(code, cursor_pos, detail_level)
                    self.pending_executions[msg_id] = {"cell_id": None}
        except Exception as e:
            self._answer_inspection(request_id, error=f"Inspection failed: {str(e)}")
            return
        if busy:
            self._answer_inspection(request_id, busy=True)
        else:
            self.inspection = (msg_id, request_id, time.monotonic() + 5)

    def _poll_inspection(self):
        """Look for the answer to the inspection."""
        msg_id, request_id, deadline = self.inspection
        try:
            reply = self.kernel_client.get_shell_msg(timeout=0.05)
            if reply["parent_header"].get("msg_id") != msg_id:
                return
            with self.executions_lock:
                self.pending_executions.pop(msg_id, None)  # Its end can arrive after the next inspection.
            content = reply["content"]
            data = content.get("data", {})
            answer = {
                "found": content.get("found", False),
                # Return raw text/plain for now; no custom parsing
                "sections": get_parser(self.kernel_language, self.kernel_name)(data),
                "data": data,
                "metadata": content.get("metadata", {})
            }
        except queue.Empty:
            if time.monotonic() < deadline:
                return
            answer = {"error": "Inspection failed: the kernel does not answer"}
        except Exception as e:
            answer = {"error": f"Inspection failed: {str(e)}"}
        self.inspection = None
        self._answer_inspection(request_id, **answer)

    def _answer_inspection(self, request_id: Optional[str], **answer):
        self.send_message({
            "type": "inspect_reply",
            "request_id": request_id,
            "found": False,
            "sections": {},
            "data": {},
            "metadata": {},
            **answer
        })


def main():
    """Main entry point - read commands from stdin, send responses to stdout."""
    bridge = KernelBridge()

    # jupyter_client starts the kernel in its own session, so a signal that
    # stops the bridge never reaches the kernel, and a kernel stuck holding
    # the GIL cannot notice its parent is gone. Turn SIGTERM (jobstop, and
    # Neovim stopping its jobs on exit) and SIGHUP into a normal exit instead,
    # so the finally below still shuts the kernel down.
    def exit_on_signal(signum, frame):
        if not bridge.shutting_down:
            raise SystemExit(0)

    for name in ("SIGTERM", "SIGHUP"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), exit_on_signal)

    # Signal ready
    bridge.send_message({"type": "ready"})

    try:
        bridge.read_commands()
        while (line := bridge.next_command()) is not None:
            line = line.strip()
            if not line:
                continue

            try:
                cmd = json.loads(line)
            except json.JSONDecodeError as e:
                bridge.send_message({
                    "type": "error",
                    "error": f"Invalid JSON: {str(e)}"
                })
                continue

            action = cmd.get("action", "")

            if action == "start":
                kernel_name = cmd.get("kernel_name", "python3")
                bridge.start_kernel(kernel_name)

            elif action == "connect":
                connection_file = cmd.get("connection_file")
                if connection_file:
                    bridge.connect_to_kernel(connection_file)
                else:
                    bridge.send_message({
                        "type": "error",
                        "error": "Missing connection_file parameter"
                    })

            elif action == "execute":
                code = cmd.get("code", "")
                cell_id = cmd.get("cell_id")
                if not isinstance(cell_id, str) or not cell_id:
                    bridge.send_message({
                        "type": "error",
                        "error": "Missing required cell_id for execute action"
                    })
                    continue
                user_expressions = cmd.get("user_expressions")
                bridge.execute(
                    code, cell_id, user_expressions, cmd.get("run"), cmd.get("stop_on_error", True)
                )

            elif action == "output_received":
                bridge.output_received(cmd["size"], bridge._run_of(cmd), cmd["cut"])

            elif action == "settle":
                bridge.settle_executions()

            elif action == "interrupt":
                bridge.interrupt()

            elif action == "restart":
                bridge.restart()

            elif action == "shutdown":
                bridge.shutdown()
                break

            elif action == "info":
                bridge.get_kernel_info()

            elif action == "is_alive":
                bridge.send_message({
                    "type": "is_alive",
                    "alive": bridge.is_alive()
                })

            elif action == "complete":
                code = cmd.get("code", "")
                cursor_pos = cmd.get("cursor_pos", len(code))
                bridge.complete(code, cursor_pos)

            elif action == "inspect":
                code = cmd.get("code", "")
                cursor_pos = cmd.get("cursor_pos", len(code))
                detail_level = cmd.get("detail_level", 0)
                request_id = cmd.get("request_id")
                bridge.inspect(code, cursor_pos, detail_level, request_id)

            elif action == "input_reply":
                request_id = cmd.get("request_id")
                value = cmd.get("value", "")
                if not isinstance(request_id, str) or not request_id:
                    bridge.send_message({
                        "type": "error",
                        "error": "Missing required request_id for input_reply action"
                    })
                    continue
                if not isinstance(value, str):
                    value = str(value)
                bridge.input_reply(request_id, value)

            elif action == "ping":
                bridge.send_message({"type": "pong"})

            else:
                bridge.send_message({
                    "type": "error",
                    "error": f"Unknown action: {action}"
                })

    except KeyboardInterrupt:
        pass
    finally:
        bridge.shutdown()


if __name__ == "__main__":
    main()
