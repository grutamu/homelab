#!/usr/bin/env bash
# Give root on a freshly booted NixOS installer ISO an SSH key, with no console
# and no password. This is how nas-home and nas-test were installed.
#
# The installer auto-logs in as `nixos` on tty1 but accepts no SSH logins until
# someone sets a password or adds a key. Through pve-01's QMP socket this types
# two commands on that console: `sudo su`, then a root shell whose stdin/stdout
# is the VM's serial port (serial0, which tofu/modules/proxmox-vm always adds).
# Everything else goes over the serial socket: install the public key, start
# sshd, wait for a DHCP lease and print it.
#
# Usage: scripts/bootstrap-installer-ssh.sh <vmid> [public-key-file]
#   default key: ~/.ssh/truenas.pub (claude-truenas, also authorized by base.nix)
# Prints INSTALLER_IP=<address> on success.
set -euo pipefail

VMID="${1:?usage: $0 <vmid> [public-key-file]}"
PUBKEY_FILE="${2:-$HOME/.ssh/truenas.pub}"
PVE_HOST="${PVE_HOST:-pve01}"

[[ "$VMID" =~ ^[0-9]+$ ]] || { echo "vmid must be numeric" >&2; exit 2; }
PUBKEY=$(<"$PUBKEY_FILE")
# Strict shape check: the key is interpolated into a remote shell command.
[[ "$PUBKEY" =~ ^ssh-(ed25519|rsa)\ [A-Za-z0-9+/=]+(\ [A-Za-z0-9@._-]+)?$ ]] \
  || { echo "not a plain SSH public key: $PUBKEY_FILE" >&2; exit 2; }

ssh -o BatchMode=yes -o IdentityAgent=none "$PVE_HOST" \
  "python3 - $VMID $(printf '%q' "$PUBKEY")" <<'PY'
import json, re, select, socket, sys, time

vmid, pubkey = sys.argv[1], sys.argv[2]
QMP = f"/var/run/qemu-server/{vmid}.qmp"
SERIAL = f"/var/run/qemu-server/{vmid}.serial0"

KEYMAP = {" ": ["spc"], "\n": ["ret"], "/": ["slash"], "-": ["minus"],
          ".": ["dot"], "<": ["shift", "comma"], ">": ["shift", "dot"]}
for c in "abcdefghijklmnopqrstuvwxyz0123456789":
    KEYMAP[c] = [c]
for c in "ABCDEFGHIJKLMNOPQRSTUVWXYZ":
    KEYMAP[c] = ["shift", c.lower()]

def qmp(sock, obj):
    sock.sendall((json.dumps(obj) + "\n").encode())
    buf = b""
    while True:
        while b"\n" not in buf:
            buf += sock.recv(4096)
        line, buf = buf.split(b"\n", 1)
        msg = json.loads(line.decode("utf-8", "replace"))
        if "return" in msg or "error" in msg:
            return msg

def type_on_console(text):
    # Short-lived QMP session: pvestatd and qm share this socket.
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    sock.connect(QMP)
    sock.recv(4096)  # greeting
    qmp(sock, {"execute": "qmp_capabilities"})
    for ch in text:
        keys = [{"type": "qcode", "data": k} for k in KEYMAP[ch]]
        qmp(sock, {"execute": "send-key", "arguments": {"keys": keys}})
        time.sleep(0.02)
    sock.close()

ser = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
ser.connect(SERIAL)
ser.setblocking(False)

def serial_run(script, marker, timeout):
    # Markers are emitted as "A""B" so the tty echo of the input never matches.
    ser.sendall(script.encode())
    out, deadline = b"", time.time() + timeout
    while time.time() < deadline:
        r, _, _ = select.select([ser], [], [], 0.5)
        if r:
            chunk = ser.recv(4096)
            out += chunk
            if marker.encode() in out:
                return out.decode("utf-8", "replace")
    return None

# 1. Bridge a root shell onto the serial port. Retry until the installer has
#    booted far enough to autologin and answer.
for attempt in range(1, 21):
    type_on_console("sudo su\n")
    time.sleep(1)
    type_on_console("sh < /dev/ttyS0 > /dev/ttyS0\n")
    time.sleep(1)
    if serial_run('echo "BRIDGE""-READY"\n', "BRIDGE-READY", 5):
        print(f"serial root shell up (attempt {attempt})", file=sys.stderr)
        break
    time.sleep(10)
else:
    sys.exit("installer never answered on the serial bridge (is VM %s booted from the ISO?)" % vmid)

# 2. Authorize the key, start sshd, wait for a DHCP lease.
payload = f"""exec 2>&1
mkdir -p /root/.ssh && chmod 700 /root/.ssh
printf '%s\\n' '{pubkey}' > /root/.ssh/authorized_keys && chmod 600 /root/.ssh/authorized_keys
systemctl start sshd
for i in $(seq 1 60); do ip -4 -o addr show scope global | grep -q . && break; sleep 1; done
ip -4 -br addr show scope global
echo "BOOT""STRAPPED"
"""
out = serial_run(payload, "BOOTSTRAPPED", 90)
if not out:
    sys.exit("bootstrap payload did not finish on the serial console")
addrs = re.findall(r"^\S+\s+UP\s+(\d+\.\d+\.\d+\.\d+)/\d+", out.replace("\r", ""), re.M)
if not addrs:
    sys.exit("no IPv4 lease on the installer:\n" + out)
print(f"INSTALLER_IP={addrs[0]}")
ser.close()
PY
