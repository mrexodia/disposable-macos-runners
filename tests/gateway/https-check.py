"""Run the runner self-test's HTTPS check from the guest namespace: https-check.py HOST..."""
import importlib.util, subprocess, sys
from importlib.machinery import SourceFileLoader

loader = SourceFileLoader("runner_slot", "../../bin/runner-slot")
runner_slot = importlib.util.module_from_spec(importlib.util.spec_from_loader("runner_slot", loader))
loader.exec_module(runner_slot)

def guest(command):
    return subprocess.run(["ip", "netns", "exec", "guest", "sh", "-c", command],
                          stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)

print(runner_slot.https_problem(guest, sys.argv[1:]))
