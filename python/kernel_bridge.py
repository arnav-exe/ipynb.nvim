#!/usr/bin/env python3
"""
Jupyter kernel bridge for ipynb.nvim

Communicates with Neovim via JSON over stdin/stdout.
Uses jupyter_client to manage kernel connections.
"""

import asyncio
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

    # How long a kernel that we only connected to may be out of reach.
    MAX_SECONDS_LOST = 10

    def __init__(self):
        self.kernel_manager: Optional[jupyter_client.KernelManager] = None
        self.kernel_client: Optional[jupyter_client.KernelClient] = None
        self.kernel_name: str = "python3"
        self.kernel_language: Optional[str] = None
        self.execution_count: int = 0
        self.pending_executions: Dict[str, Dict[str, Any]] = {}
        self.executions_lock = threading.Lock()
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
        self.kernel_session: Optional[str] = None
        self.identity_request: Optional[str] = None
        self.kernel_stderr = bytearray()
        self.stderr_thread: Optional[threading.Thread] = None
        self.output_queue = queue.Queue()

    def send_message(self, msg: Dict[str, Any]):
        """Send a JSON message to stdout."""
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
            self.kernel_client = self.kernel_manager.client()
            self.kernel_client.start_channels()
            monitor = self.kernel_client.shell_channel.socket.get_monitor_socket(
                zmq.EVENT_DISCONNECTED | zmq.EVENT_HANDSHAKE_SUCCEEDED
            )
            # jupyter_client 7 has asyncio sockets, whose poll() does not answer directly.
            self.connection_events = zmq.Socket.shadow(monitor.underlying)
            self.kernel_client.wait_for_ready(timeout=30)
            self._ask_identity()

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
            # Only the owner can see the process.
            self._follow_connection()
            if self.lost_since and time.monotonic() - self.lost_since > self.MAX_SECONDS_LOST:
                return "Lost the connection to the kernel. If it still runs, use :NotebookKernelConnect again."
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

    def _ask_identity(self):
        """Ask which kernel answers. The control channel answers during a cell too."""
        msg = self.kernel_client.session.msg("kernel_info_request")
        self.identity_request = msg["header"]["msg_id"]
        self.kernel_client.control_channel.send(msg)

    def _follow_connection(self):
        """Notice when the connection to a kernel that is not ours breaks and returns.

        ZMQ restores it by itself. A missing heartbeat would prove nothing,
        because some kernels answer it only between two cells.
        """
        while self.connection_events.poll(0):
            if recv_monitor_message(self.connection_events)["event"] == zmq.EVENT_DISCONNECTED:
                self.lost_since = self.lost_since or time.monotonic()
                # Their end may never be reported, if it comes before the connection is back.
                with self.executions_lock:
                    for info in self.pending_executions.values():
                        info["sent_before_loss"] = True
            elif self.lost_since:
                self.lost_since = None
                self._ask_identity()

        try:
            session = self.kernel_client.get_control_msg(timeout=0)["header"]["session"]
        except queue.Empty:
            return
        if self.kernel_session not in (None, session):
            # Restarted by its owner. The cells that it was given before are gone.
            with self.executions_lock:
                self.pending_executions = {
                    msg_id: info for msg_id, info in self.pending_executions.items()
                    if not info.get("sent_before_loss")
                }
            self.pending_input_requests.clear()
            self.send_message({"type": "restarted"})
        self.kernel_session = session

    def _start_iopub_listener(self):
        """Start a thread to listen for iopub messages."""
        def listener():
            while self.running and self.kernel_client and not self.pause_iopub.is_set():
                try:
                    msg = self.kernel_client.get_iopub_msg(timeout=0.5)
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
        if msg_id and msg_id == self.identity_request:
            return  # Its "idle" says nothing about the cells.

        # Find the cell this message belongs to
        with self.executions_lock:
            exec_info = self.pending_executions.get(msg_id, {})
        cell_id = exec_info.get("cell_id")

        if msg_type == "status":
            execution_state = content.get("execution_state", "")
            status = {"type": "status", "state": execution_state, "cell_id": cell_id}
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
                # Execution is complete, drop tracking to prevent unbounded growth.
                with self.executions_lock:
                    self.pending_executions.pop(msg_id, None)
                self._clear_input_requests_for_msg(msg_id)

        elif msg_type == "stream":
            self.send_message({
                "type": "output",
                "cell_id": cell_id,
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
                "output": {
                    "output_type": "error",
                    "ename": content.get("ename", "Error"),
                    "evalue": content.get("evalue", ""),
                    "traceback": content.get("traceback", [])
                }
            })

        elif msg_type == "execute_input":
            # Execution started. A request that the kernel skips, because an earlier one
            # failed, gets busy and idle too, but never this.
            exec_info["executed"] = True
            self.send_message({
                "type": "execute_input",
                "cell_id": cell_id,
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
            "prompt": content.get("prompt", ""),
            "password": bool(content.get("password", False)),
        })

    def execute(
        self,
        code: str,
        cell_id: str,
        user_expressions: Optional[Dict[str, str]] = None,
    ) -> Optional[str]:
        """Execute code in the kernel with optional user_expressions for namespace capture."""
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
                msg_id = self.kernel_client.execute(code, user_expressions=user_expressions or {})
                self.pending_executions[msg_id] = {
                    "cell_id": cell_id,
                    "code": code,
                    "has_user_expressions": bool(user_expressions)
                }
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
        if self.kernel_manager:
            try:
                self.kernel_manager.interrupt_kernel()
                self.pending_input_requests.clear()
                self.send_message({"type": "interrupted"})
            except Exception as e:
                self.send_message({
                    "type": "error",
                    "error": f"Failed to interrupt: {str(e)}"
                })

    def restart(self):
        """Restart the kernel."""
        if self.kernel_manager:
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
                self.pending_input_requests.clear()
                self.send_message({"type": "restarted"})
            except Exception as e:
                self.send_message({
                    "type": "kernel_died" if self.owns_kernel else "error",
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

    def _is_running_a_cell(self) -> bool:
        """Whether the kernel has started a cell of ours and not finished it."""
        with self.executions_lock:
            return any(
                "started_at" in info and "sent_before_loss" not in info
                for info in self.pending_executions.values()
            )

    def inspect(self, code: str, cursor_pos: int, detail_level: int = 0, request_id: Optional[str] = None):
        """Request variable/object inspection using Jupyter's inspect_request protocol."""
        if not self.kernel_client:
            self.send_message({
                "type": "error",
                "error": "No kernel connected"
            })
            return

        try:
            msg_id = self.kernel_client.inspect(code, cursor_pos, detail_level)
            # Inspection reply comes back on shell channel - wait for OUR reply.
            # Not while a cell runs: the kernel answers after it, and meanwhile
            # nobody would read an interrupt from Neovim.
            deadline = time.monotonic() + 5
            while not self._is_running_a_cell():
                try:
                    reply = self.kernel_client.get_shell_msg(timeout=0.2)
                except queue.Empty:
                    if time.monotonic() > deadline:
                        raise RuntimeError("the kernel does not answer")
                    continue
                if not reply:
                    break
                # Check if this reply is for our request
                parent_msg_id = reply.get("parent_header", {}).get("msg_id")
                if parent_msg_id != msg_id:
                    # Not our reply, keep waiting
                    continue
                if reply.get("msg_type") == "inspect_reply":
                    content = reply.get("content", {})
                    data = content.get("data", {})
                    sections = {}
                    # Return raw text/plain for now; no custom parsing
                    parser = get_parser(self.kernel_language, self.kernel_name)
                    sections = parser(data)
                    self.send_message({
                        "type": "inspect_reply",
                        "request_id": request_id,
                        "found": content.get("found", False),
                        "sections": sections,
                        "data": data,
                        "metadata": content.get("metadata", {})
                    })
                    return
                break
            # No valid reply found
            self.send_message({
                "type": "inspect_reply",
                "request_id": request_id,
                "found": False,
                "busy": self._is_running_a_cell(),
                "sections": {},
                "data": {},
                "metadata": {}
            })
        except Exception as e:
            self.send_message({
                "type": "error",
                "error": f"Inspection failed: {str(e)}"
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
        for line in sys.stdin:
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
                bridge.execute(code, cell_id, user_expressions)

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
