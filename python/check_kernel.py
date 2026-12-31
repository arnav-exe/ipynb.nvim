#!/usr/bin/env python3
"""
Checks whether kernel_bridge.py can start a kernel, without starting one (for :checkhealth)

Usage: check_kernel.py <kernel name>
Prints the problem and what to do about it, on one line each, or nothing if all is well.
"""

import shutil
import sys
from importlib.util import find_spec


def fail(problem, advice=f"Run: {sys.executable} -m pip install jupyter_client ipykernel"):
    print(" ".join(problem.split()), advice, sep="\n")
    sys.exit(1)


name = sys.argv[1]
try:
    from jupyter_client.kernelspec import NoSuchKernel, get_kernel_spec
except ImportError as error:
    fail(f"jupyter_client can't be loaded: {error}")

try:
    command = get_kernel_spec(name).argv
except NoSuchKernel:
    if name == "python3":
        fail("ipykernel is not installed")
    fail(f"the kernel {name} is not installed",
         "Install it, or choose one from :NotebookListKernels with :NotebookSetKernel")

program = command[0]
# jupyter_client starts these with the Python that it runs in
if program in ("python", "python3", "python%d.%d" % sys.version_info[:2]):
    program = sys.executable
if not shutil.which(program):
    fail(f"the program of the kernel {name} does not exist: {program}",
         "Install the kernel again, or choose another one with :NotebookSetKernel")
if program == sys.executable and "ipykernel_launcher" in command and not find_spec("ipykernel"):
    fail("ipykernel is not installed")
