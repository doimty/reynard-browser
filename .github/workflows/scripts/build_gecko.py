import os
import signal
import subprocess
import sys
import time

JOB_TIME_LIMIT = 360 * 60
CHECKPOINT_TIME = 45 * 60
SHUTDOWN_GRACE = 120

def build_command():
    if os.environ["GECKO_RESUME"] == "true":
        return ["./engine/firefox/mach", "build"]

    command = ["./tools/development/build-gecko.sh"]
    if os.environ["GECKO_VARIANT"] == "nojemalloc":
        command.append("--disable-jemalloc")
    return command

def group_running(build):
    build.poll()  # Reap the group leader before checking its descendants.
    # Darwin can return EPERM for killpg(pgid, 0) after SIGTERM even when
    # only unreaped processes remain. Inspect the group without signalling
    # it, and ignore zombies, which cannot write to the checkpoint.
    processes = subprocess.check_output(["ps", "-axo", "pgid=,stat="], text=True)
    for line in processes.splitlines():
        pgid, state = line.split()
        if int(pgid) == build.pid and not state.startswith("Z"):
            return True
    return False

def stop(build):
    try:
        os.killpg(build.pid, signal.SIGTERM)
    except (ProcessLookupError, PermissionError):
        if group_running(build):
            raise
        return

    deadline = time.monotonic() + SHUTDOWN_GRACE
    while time.monotonic() < deadline:
        if not group_running(build):
            return
        time.sleep(1)

    if not group_running(build):
        return
    try:
        os.killpg(build.pid, signal.SIGKILL)
    except ProcessLookupError:
        return
    sys.exit("Gecko build did not stop in time to save a checkpoint.")

def main():
    build = subprocess.Popen(build_command(), start_new_session=True)

    if os.environ["GECKO_FINAL_STAGE"] == "true":
        return build.wait()

    deadline = int(os.environ["JOB_STARTED"]) + JOB_TIME_LIMIT - CHECKPOINT_TIME
    try:
        return build.wait(timeout=deadline - time.time())
    except subprocess.TimeoutExpired:
        stop(build)

    with open(os.environ["GITHUB_OUTPUT"], "a") as output:
        output.write("timed_out=true\n")
    return 0

if __name__ == "__main__":
    sys.exit(main())
