#!/usr/bin/env python3
#
# uci_bridge.py - the C64 Ultimate's command interface (UCI) for the C64X
# core: the Ultimate firmware's part, on the MiSTer's Linux side.
#
# The core (rtl/uci_bridge.sv) has the interface's registers at $DF1C-$DF1F
# and its 2 KB buffer, and mirrors them into DDR at 0x30800000; this program
# reads each command there, runs it, and puts the reply back.  It follows
# the Ultimate's firmware (1541ultimate: software/io/command_interface,
# software/filemanager/dos.cc, software/io/network/network_target.cc):
#
#   target 1 and 2  DOS: files on the MiSTer's SD card (and USB drives)
#   target 3        network: TCP and UDP sockets
#
# Paths look as on an Ultimate: /SD/... is /media/fat, /Usb0/... the first
# USB drive.  A DOS target starts in the folder of the file last loaded into
# the core's first file slot (config/C64X_recent_1.cfg), as an Ultimate
# starts where its file browser is; home (COPY_HOME_PATH) is HOME below.
#
# Run it on the MiSTer (python3 is there); /media/fat/linux/user-startup.sh
# can start it at boot.  It does nothing while another core runs, and the
# core shows the interface only while this program runs (a heartbeat).
#
#   python3 uci_bridge.py [-v] [--home /SD/games/C64X/]
#
# This program is free software: you can redistribute it and/or modify it
# under the terms of the GNU General Public License as published by the Free
# Software Foundation, either version 3 of the License, or (at your option)
# any later version.

import errno
import mmap
import os
import shutil
import socket
import struct
import sys
import time

BASE = 0x30800000           # the core's DDR area (uci_bridge.sv)
SIZE = 0x1010000            # header, buffers and 16 MB of REU copy data
C2L = 0x000                 # core -> Linux: the header
L2C = 0x040                 # Linux -> core: the instruction
CMDB = 0x100                # the command
RESPB = 0x800               # the response
STATB = 0xC00               # the status
STAGE = 0x10000             # REU copy data
STAGE_MAX = 0x1000000

HS_TAKE_CMD = 0x01          # the firmware's CMD_IF_HANDSHAKE_OUT bits
HS_TAKE_DATA = 0x02
HS_RESET = 0x87
HS_LAST = 0x10
HS_MORE = 0x30

ST_NEW = 0x01               # the status register's bits
ST_DACC = 0x02
ST_ABORT = 0x04

CORE = "C64X"
CORENAME = "/tmp/CORENAME"
RECENT = "/media/fat/config/C64X_recent_1.cfg"
HOME = "/SD/games/C64X/"
DEVICES = {"SD": "/media/fat", "Usb0": "/media/usb0", "Usb1": "/media/usb1",
           "Usb2": "/media/usb2", "Usb3": "/media/usb3"}

MAX_REPLY = 896
MAX_BLOCK = MAX_REPLY - 1   # CMD_MAX_REPLY_BLOCK
MAX_STATUS = 255

verbose = False


def log(*a):
    if verbose:
        print(time.strftime("%H:%M:%S"), *a, flush=True)


OK = b"00,OK"
UNKNOWN = b"21,UNKNOWN COMMAND"
NOT_IMPL = b"99,FUNCTION NOT IMPLEMENTED"


class Reply:
    """A command's answer: data, status, and whether more follows."""
    def __init__(self, data=b"", status=OK, last=True):
        self.data = data
        self.status = status
        self.last = last


# ---- the shared memory --------------------------------------------------------------

class Shared:
    def __init__(self):
        fd = os.open("/dev/mem", os.O_RDWR | os.O_SYNC)
        self.m = mmap.mmap(fd, SIZE, mmap.MAP_SHARED,
                           mmap.PROT_READ | mmap.PROT_WRITE, offset=BASE)
        os.close(fd)
        self.hb = int.from_bytes(self.m[L2C + 32:L2C + 36], "little")
        # nothing new: DDR can hold an instruction from an earlier session
        ack = self.header()["ack"]
        self.m[L2C:L2C + 4] = struct.pack("<HH", ack, ack ^ 0xFFFF)

    def header(self):
        """The core's header, read until two reads agree."""
        a = self.m[C2L:C2L + 8]
        while True:
            b = self.m[C2L:C2L + 8]
            if a == b:
                break
            a = b
        v = int.from_bytes(a, "little")
        return {"status": v & 0xFF, "cmd_seq": (v >> 8) & 0xFF,
                "cmd_len": (v >> 16) & 0x7FF, "repeats": (v >> 27) & 0x1F,
                "ack": (v >> 32) & 0xFFFF,
                "resets": (v >> 48) & 0xFF, "magic": v >> 56}

    def command(self, n):
        return bytes(self.m[CMDB:CMDB + n])

    def heartbeat(self):
        self.hb = (self.hb + 1) & 0xFFFFFFFF
        self.m[L2C + 32:L2C + 40] = struct.pack("<Q", self.hb)

    def instruct(self, op, hs=0, data=b"", status=b"", reu_addr=0, length=0,
                 timeout=2.0):
        """One instruction to the core; back when the core has done it."""
        if data:
            self.m[RESPB:RESPB + len(data)] = data
        if status:
            self.m[STATB:STATB + len(status)] = status
        seq = (self.header()["ack"] + 1) & 0xFFFF
        if seq == 0:
            seq = 1
        w1 = op | (hs << 8) | (len(data) << 16) | (len(status) << 32)
        self.m[L2C + 8:L2C + 32] = struct.pack("<QQQ", w1, reu_addr & 0xFFFFFF,
                                               length & 0x1FFFFFF)
        self.m[L2C:L2C + 4] = struct.pack("<HH", seq, seq ^ 0xFFFF)
        end = time.time() + timeout
        last_hb = time.time()
        while self.header()["ack"] != seq:
            now = time.time()
            if now > end:
                log("instruction %d not taken" % seq)
                return False
            if now - last_hb > 0.1:
                self.heartbeat()
                last_hb = now
            time.sleep(0.0002)
        return True

    def reply(self, hs, r):
        data = r.data[:MAX_REPLY]
        status = r.status[:MAX_STATUS]
        return self.instruct(1, hs | (HS_LAST if r.last else HS_MORE), data, status)

    def reu_copy(self, reu_addr, data):
        """data (up to 16 MB) into the REU at reu_addr, through the core."""
        self.m[STAGE:STAGE + len(data)] = data
        # the core copies about 1.7 MB a second
        return self.instruct(2, reu_addr=reu_addr, length=len(data),
                             timeout=2.0 + len(data) / 500000.0)


# ---- paths ------------------------------------------------------------------------------

def find_ci(folder, name):
    """name in folder, matched without regard to case (as on FAT)."""
    p = os.path.join(folder, name)
    if os.path.exists(p):
        return p
    try:
        low = name.lower()
        for e in os.listdir(folder):
            if e.lower() == low:
                return os.path.join(folder, e)
    except OSError:
        pass
    return None


def to_real(vpath):
    """An Ultimate path (/SD/x/y/) -> a Linux path, or None."""
    parts = [p for p in vpath.split("/") if p]
    if not parts:
        return None
    dev = None
    for k, v in DEVICES.items():
        if k.lower() == parts[0].lower():
            dev = v
    if dev is None or not os.path.isdir(dev):
        return None
    real = dev
    for p in parts[1:]:
        nxt = find_ci(real, p)
        if nxt is None:
            return None
        real = nxt
    return real


def norm(cur, arg):
    """CHANGE_DIR's argument against the current path -> a new path."""
    if arg.startswith("/"):
        parts = []
    else:
        parts = [p for p in cur.split("/") if p]
    for p in arg.split("/"):
        if p in ("", "."):
            continue
        if p == "..":
            if parts:
                parts.pop()
        else:
            parts.append(p)
    return "/" + "/".join(parts) + ("/" if parts else "")


def start_dir():
    """The folder of the file last loaded in the first slot, as /SD/... ."""
    try:
        with open(RECENT, "rb") as f:
            d = f.read(1024).split(b"\0", 1)[0].decode("latin-1")
        if d and os.path.isdir(os.path.join("/media/fat", d)):
            return "/SD/" + d.strip("/") + "/"
    except OSError:
        pass
    return HOME


def fat_attrib(st_mode):
    return 0x10 if (st_mode & 0o170000) == 0o040000 else 0x20


def fat_datetime(t):
    lt = time.localtime(t)
    date = ((lt.tm_year - 1980) << 9) | (lt.tm_mon << 5) | lt.tm_mday
    tm = (lt.tm_hour << 11) | (lt.tm_min << 5) | (lt.tm_sec // 2)
    return date & 0xFFFF, tm & 0xFFFF


def fs_error(e):
    """FatFs's words for an OSError (FileSystem::get_error_string)."""
    n = e.errno if isinstance(e, OSError) else None
    return {errno.ENOENT: b"FILE DOESN'T EXIST", errno.ENOTDIR: b"PATH DOESN'T EXIST",
            errno.EACCES: b"ACCESS DENIED", errno.EPERM: b"ACCESS DENIED",
            errno.EEXIST: b"FILE EXISTS", errno.EROFS: b"WRITE PROTECTED",
            errno.ENOSPC: b"DISK IS FULL", errno.EINVAL: b"INVALID NAME",
            errno.ENOTEMPTY: b"DIRECTORY NOT EMPTY", errno.EISDIR: b"ACCESS DENIED"
            }.get(n, b"DISK ERROR")


# ---- DOS (targets 1 and 2) ----------------------------------------------------------------

class Dos:
    def __init__(self, shared):
        self.shared = shared
        self.path = start_dir()
        self.file = None
        self.fname = None
        self.state = None       # "file" or "dir" while data is pending
        self.remaining = 0
        self.entries = []

    def c64_reset(self):
        self.close()
        self.state = None
        self.entries = []

    def abort(self):
        self.state = None

    def close(self):
        if self.file:
            try:
                self.file.close()
            except OSError:
                pass
        self.file = None

    def real_dir(self):
        return to_real(self.path)

    def cd(self, arg):
        new = norm(self.path, arg)
        if to_real(new) and os.path.isdir(to_real(new)):
            self.path = new
            return Reply()
        return Reply(status=b"83,NO SUCH DIRECTORY")

    def info(self, real):
        st = os.stat(real)
        d, t = fat_datetime(st.st_mtime)
        name = os.path.basename(real)
        ext = (os.path.splitext(name)[1][1:].upper() + "   ")[:3]
        return (struct.pack("<IHH", st.st_size & 0xFFFFFFFF, d, t) + ext.encode("latin-1")
                + bytes([fat_attrib(st.st_mode)]) + name.encode("latin-1")[:63])

    def command(self, c):
        cmd = c[1] if len(c) > 1 else 0
        arg = c[2:].split(b"\0", 1)[0].decode("latin-1")
        folder = self.real_dir()

        if cmd == 0x01:                                         # IDENTIFY
            return Reply(b"ULTIMATE-II DOS V1.2")

        if cmd == 0x02:                                         # OPEN_FILE
            self.close()
            mode = c[2] if len(c) > 2 else 1
            name = c[3:].split(b"\0", 1)[0].decode("latin-1")
            if folder is None:
                return Reply(status=b"PATH DOESN'T EXIST")
            real = find_ci(folder, name) or os.path.join(folder, name)
            flags = os.O_RDWR if mode & 0x02 else os.O_RDONLY
            if mode & 0x08:
                flags |= os.O_CREAT | os.O_TRUNC
            elif mode & 0x04:
                flags |= os.O_CREAT | os.O_EXCL
            elif mode & 0x10:
                flags |= os.O_CREAT
            try:
                fd = os.open(real, flags, 0o644)
                self.file = os.fdopen(fd, "r+b" if mode & 0x02 else "rb", buffering=0)
                if mode & 0x30 == 0x30:
                    self.file.seek(0, 2)
                self.fname = real
                log("open", real, hex(mode))
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x03:                                         # CLOSE_FILE
            if not self.file:
                return Reply(status=b"84,NO FILE TO CLOSE")
            self.close()
            return Reply()

        if cmd == 0x04:                                         # READ_DATA
            if not self.file:
                return Reply(status=b"85,NO FILE OPEN")
            self.remaining = c[2] | (c[3] << 8) if len(c) > 3 else 0
            self.state = "file"
            return self.more()

        if cmd == 0x05:                                         # WRITE_DATA
            if not self.file:
                return Reply(status=b"85,NO FILE OPEN")
            if len(c) < 4:
                return Reply(status=b"02,REQUEST TRUNCATED")
            try:
                self.file.write(c[4:])
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x06:                                         # FILE_SEEK
            if not self.file:
                return Reply(status=b"85,NO FILE OPEN")
            try:
                self.file.seek(struct.unpack("<I", c[2:6].ljust(4, b"\0"))[0])
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x07:                                         # FILE_INFO
            if not self.file:
                return Reply(status=b"85,NO FILE OPEN")
            try:
                return Reply(self.info(self.fname))
            except OSError:
                return Reply(status=b"82,FILE NOT FOUND")

        if cmd == 0x08:                                         # FILE_STAT
            real = find_ci(folder, arg) if folder else None
            if not real:
                return Reply(status=b"82,FILE NOT FOUND")
            return Reply(self.info(real))

        if cmd == 0x09:                                         # DELETE_FILE
            real = find_ci(folder, arg) if folder else None
            try:
                if not real:
                    raise FileNotFoundError(errno.ENOENT, arg)
                os.remove(real)
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x0A:                                         # RENAME_FILE
            names = c[2:].split(b"\0")
            old = names[0].decode("latin-1")
            new = names[1].decode("latin-1") if len(names) > 1 else ""
            real = find_ci(folder, old) if folder else None
            try:
                if not real or not new:
                    raise FileNotFoundError(errno.ENOENT, old)
                os.rename(real, os.path.join(folder, new))
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x0B:                                         # COPY_FILE
            names = c[2:].split(b"\0")
            name = names[0].decode("latin-1")
            dest = to_real(norm(self.path, names[1].decode("latin-1"))) if len(names) > 1 else None
            real = find_ci(folder, name) if folder else None
            try:
                if not real or not dest:
                    raise FileNotFoundError(errno.ENOENT, name)
                shutil.copyfile(real, os.path.join(dest, os.path.basename(real)))
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x11:                                         # CHANGE_DIR
            return self.cd(arg)

        if cmd == 0x12:                                         # GET_PATH
            return Reply(self.path.encode("latin-1"))

        if cmd == 0x13:                                         # OPEN_DIR
            if folder is None:
                return Reply(status=b"86,CAN'T READ DIRECTORY")
            try:
                names = sorted(os.listdir(folder), key=str.lower)
            except OSError:
                return Reply(status=b"86,CAN'T READ DIRECTORY")
            self.entries = []
            for n in names:
                try:
                    st = os.stat(os.path.join(folder, n))
                except OSError:
                    continue
                self.entries.append(bytes([fat_attrib(st.st_mode)]) + n.encode("latin-1", "replace"))
            if not self.entries:
                return Reply(status=b"01,DIRECTORY EMPTY")
            return Reply()

        if cmd == 0x14:                                         # READ_DIR
            self.state = "dir"
            return self.more()

        if cmd == 0x15:                                         # COPY_UI_PATH
            return Reply(status=NOT_IMPL)

        if cmd == 0x16:                                         # CREATE_DIR
            try:
                if folder is None:
                    raise FileNotFoundError(errno.ENOTDIR, arg)
                os.mkdir(os.path.join(folder, arg))
                return Reply()
            except OSError as e:
                return Reply(status=fs_error(e))

        if cmd == 0x17:                                         # COPY_HOME_PATH
            self.cd(HOME)
            return Reply(self.path.encode("latin-1"))

        if cmd == 0x21:                                         # LOAD_REU
            if not self.file:
                return Reply(status=b"85,NO FILE OPEN")
            addr, length = struct.unpack("<II", c[2:10].ljust(8, b"\0"))
            addr &= 0xFFFFFF
            length &= 0x1FFFFFF
            status = OK
            if addr + length > 0x1000000:
                length = 0x1000000 - addr
                status = b"02,REQUEST TRUNCATED"
            done = 0
            try:
                while done < length:
                    part = self.file.read(min(length - done, STAGE_MAX))
                    if not part:
                        break
                    if not self.shared.reu_copy(addr + done, part):
                        status = b"87,INTERNAL ERROR"
                        break
                    done += len(part)
            except OSError as e:
                status = fs_error(e)
            log("load_reu", hex(addr), hex(done))
            return Reply(("$%6x BYTES LOADED TO REU $%6x" % (done, addr)).encode("latin-1"),
                         status)

        if cmd == 0x22:                                         # SAVE_REU
            return Reply(status=NOT_IMPL)

        if cmd == 0xF0:                                         # ECHO
            return Reply(bytes(c))

        if cmd == 0x26:                                         # GET_TIME
            lt = time.localtime()
            if len(c) > 2 and c[2] == 1:
                s = "%s %4d/%02d/%02d %02d:%02d:%02d" % (
                    ("MON", "TUE", "WED", "THU", "FRI", "SAT", "SUN")[lt.tm_wday],
                    lt.tm_year, lt.tm_mon, lt.tm_mday, lt.tm_hour, lt.tm_min, lt.tm_sec)
            elif len(c) > 2 and c[2] > 1:
                return Reply(status=UNKNOWN)
            else:
                s = "%4d/%02d/%02d %02d:%02d:%02d" % (
                    lt.tm_year, lt.tm_mon, lt.tm_mday, lt.tm_hour, lt.tm_min, lt.tm_sec)
            return Reply(s.encode("latin-1"))

        if cmd in (0x23, 0x24, 0x25, 0x27, 0x41, 0x42):         # disks, clock, RAM disks
            return Reply(status=b"98,FUNCTION PROHIBITED")

        return Reply(status=UNKNOWN)

    def more(self):
        if self.state == "file":
            n = min(self.remaining, 512)
            try:
                data = self.file.read(n)
            except OSError as e:
                self.state = None
                return Reply(status=fs_error(e))
            self.remaining -= len(data)
            last = len(data) != n or self.remaining == 0
            if last:
                self.state = None
            return Reply(data, b"", last)
        if self.state == "dir":
            if not self.entries:
                self.state = None
                return Reply(status=b"87,INTERNAL ERROR")
            e = self.entries.pop(0)
            last = not self.entries
            if last:
                self.state = None
            return Reply(e, OK if last else b"", last)
        return Reply(status=b"81,NOT IN DATA MODE")


# ---- the network (target 3) -----------------------------------------------------------------

class Net:
    def __init__(self):
        self.socks = {}         # handle -> socket
        self.pending = b""      # a read reply's rest
        self.pending_status = OK

    def c64_reset(self):
        for s in self.socks.values():
            try:
                s.close()
            except OSError:
                pass
        self.socks = {}
        self.pending = b""

    def abort(self):
        self.pending = b""

    def handle(self):
        for h in range(1, 256):
            if h not in self.socks:
                return h
        return None

    def ip(self):
        try:
            s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            s.connect(("8.8.8.8", 9))
            a = s.getsockname()[0]
            s.close()
            return a
        except OSError:
            return "0.0.0.0"

    def open(self, c, kind, host_ofs=4, local_port=None):
        port = c[2] | (c[3] << 8)
        host = c[host_ofs:].split(b"\0", 1)[0].decode("latin-1")
        h = self.handle()
        if h is None:
            return Reply(status=b"85,ERROR OPENING SOCKET")
        try:
            addr = socket.gethostbyname(host)
        except OSError:
            return Reply(status=b"84,UNRESOLVED HOST")
        try:
            s = socket.socket(socket.AF_INET, kind)
        except OSError:
            return Reply(status=b"85,ERROR OPENING SOCKET")
        try:
            if local_port is not None:
                s.bind(("0.0.0.0", local_port))
            s.settimeout(10)
            s.connect((addr, port))
            s.setblocking(False)
        except OSError as e:
            s.close()
            if local_port is not None and e.errno == errno.EADDRINUSE:
                return Reply(status=b"89,PORT IN USE")
            return Reply(status=("11,ERROR ON CONNECT: %d" % (e.errno or 0)).encode())
        self.socks[h] = s
        log("socket", h, host, addr, port)
        if local_port is not None:
            bound = s.getsockname()[1]
            return Reply(bytes([h, bound & 0xFF, bound >> 8]))
        return Reply(bytes([h]))

    def command(self, c):
        cmd = c[1] if len(c) > 1 else 0
        self.pending = b""
        if cmd == 0x01:                                         # IDENTIFY
            return Reply(b"ULTIMATE-II NETWORK INTERFACE V1.0")
        if cmd == 0x02:                                         # GET_INTERFACE_COUNT
            return Reply(b"\x01")
        if cmd == 0x05:                                         # GET_IPADDR
            if len(c) != 3:
                return Reply(status=b"81,INVALID PARAMS")
            if c[2] != 0:
                return Reply(status=b"82,PARAMETER(S) OUT OF RANGE")
            a = socket.inet_aton(self.ip())
            return Reply(a + socket.inet_aton("255.255.255.0") + a[:3] + b"\x01")
        if cmd in (0x07, 0x08):                                 # OPEN_TCP, OPEN_UDP
            if len(c) < 5:
                return Reply(status=b"81,INVALID PARAMS")
            return self.open(c, socket.SOCK_STREAM if cmd == 0x07 else socket.SOCK_DGRAM)
        if cmd == 0x0A:                                         # OPEN_UDP_LOCAL
            if len(c) < 7:
                return Reply(status=b"81,INVALID PARAMS")
            if c[2] == 0 and c[3] == 0:
                return Reply(status=b"82,PARAMETER(S) OUT OF RANGE")
            return self.open(c, socket.SOCK_DGRAM, 6, c[4] | (c[5] << 8))
        if cmd == 0x09:                                         # CLOSE_SOCKET
            if len(c) != 3:
                return Reply(status=b"81,INVALID PARAMS")
            s = self.socks.pop(c[2], None)
            if not s:
                return Reply(status=b"12,ERROR ON CLOSE: 9")
            s.close()
            return Reply()
        if cmd == 0x10:                                         # READ_SOCKET
            if len(c) != 5:
                return Reply(status=b"81,INVALID PARAMS")
            n = c[3] | (c[4] << 8)
            if n > 1472:
                return Reply(status=b"82,PARAMETER(S) OUT OF RANGE")
            s = self.socks.get(c[2])
            if not s:
                return Reply(b"\xff\xff", b"02,NO DATA: 9")
            try:
                data = s.recv(n) if s.type == socket.SOCK_STREAM else s.recv(max(n, 1))[:n]
            except BlockingIOError:
                return Reply(b"\xff\xff", b"02,NO DATA: 11")
            except OSError as e:
                return Reply(b"\xff\xff", ("02,NO DATA: %d" % (e.errno or 0)).encode())
            if not data and s.type == socket.SOCK_STREAM:
                self.socks.pop(c[2], None)
                s.close()
                return Reply(b"\x00\x00", b"01,CONNECTION CLOSED BY HOST")
            body = struct.pack("<H", len(data)) + data
            if len(body) <= MAX_BLOCK:
                return Reply(body)
            self.pending = body[MAX_BLOCK:]
            self.pending_status = OK
            return Reply(body[:MAX_BLOCK], b"", False)
        if cmd == 0x11:                                         # WRITE_SOCKET
            if len(c) < 3:
                return Reply(status=b"81,INVALID PARAMS")
            s = self.socks.get(c[2])
            try:
                if not s:
                    raise OSError(errno.EBADF, "bad handle")
                s.setblocking(True)
                s.settimeout(2)
                s.sendall(c[3:])
                s.setblocking(False)
                return Reply(struct.pack("<H", len(c) - 3))
            except OSError as e:
                if s:
                    s.setblocking(False)
                return Reply(b"\xff\xff", ("12,SEND ERROR: %d" % (e.errno or 0)).encode())
        return Reply(status=UNKNOWN)

    def more(self):
        if not self.pending:
            return Reply(status=b"03,MORE DATA NOT SUPPORTED")
        part, self.pending = self.pending[:MAX_BLOCK], self.pending[MAX_BLOCK:]
        last = not self.pending
        return Reply(part, self.pending_status if last else b"", last)


class NoTarget:
    def command(self, c):
        return Reply(b"NO TARGET", UNKNOWN)

    def more(self):
        return Reply(status=b"81,NOT IN DATA MODE")

    def abort(self):
        pass

    def c64_reset(self):
        pass


# ---- the server -------------------------------------------------------------------------------

def core_running():
    try:
        with open(CORENAME) as f:
            return f.read().strip() == CORE
    except OSError:
        return False


def core_loaded_at():
    """Main rewrites CORENAME at every core load, the same core's too."""
    try:
        return os.stat(CORENAME).st_mtime
    except OSError:
        return 0


def recent_mtime():
    try:
        return os.stat(RECENT).st_mtime
    except OSError:
        return 0


def serve():
    shared = None
    loaded = 0
    while True:
        if not core_running():
            shared = None
            time.sleep(1)
            continue
        if shared is not None and core_loaded_at() != loaded:
            log("core reloaded")
            shared = None
        if shared is None:
            loaded = core_loaded_at()
            time.sleep(1)               # the core starts; then its header
            if not core_running():
                continue
            shared = Shared()
            targets = {1: Dos(shared), 2: Dos(shared), 3: Net()}
            none = NoTarget()
            cur = none
            h = shared.header()
            last_cmd = h["cmd_seq"]
            last_resets = h["resets"]
            last_repeats = h["repeats"]
            last_recent = recent_mtime()
            last_hb = 0
            log("core up, header", h)

        now = time.time()
        if now - last_hb > 0.1:
            if not core_running():      # (never write DDR under another core)
                for t in targets.values():
                    t.c64_reset()
                continue
            shared.heartbeat()
            last_hb = now
            m = recent_mtime()
            if m != last_recent:        # a file was loaded: start from its folder
                last_recent = m
                for t in (targets[1], targets[2]):
                    t.path = start_dir()

        h = shared.header()
        if h["magic"] != 0xC9:
            time.sleep(0.01)
            continue
        if h["repeats"] != last_repeats:
            last_repeats = h["repeats"]
            log("bus cycles repeated so far:", last_repeats)
        if h["resets"] != last_resets:
            last_resets = h["resets"]
            log("C64 reset")
            for t in targets.values():
                t.c64_reset()
            cur = none

        st = h["status"]
        if st & ST_ABORT:
            log("abort")
            cur.abort()
            shared.instruct(1, HS_RESET)
            continue
        if st & ST_NEW and h["cmd_seq"] != last_cmd:
            last_cmd = h["cmd_seq"]
            c = shared.command(h["cmd_len"])
            if not c:
                shared.instruct(1, HS_TAKE_CMD | HS_LAST)
                continue
            no_reply = bool(c[0] & 0x80)
            cur = targets.get(c[0] & 0x0F, none)
            try:
                r = cur.command(c)
            except Exception as e:      # a bad command must not stop the server
                log("error", repr(e))
                r = Reply(status=b"87,INTERNAL ERROR")
            log("cmd", len(c), c[:24].hex(), "->", len(r.data), r.status, "last" if r.last else "more")
            if no_reply:
                shared.instruct(1, HS_RESET)
            else:
                shared.reply(HS_TAKE_CMD, r)
            continue
        if st & ST_DACC:
            r = cur.more()
            shared.reply(HS_TAKE_DATA, r)
            continue
        time.sleep(0.0005)


def main():
    global verbose, HOME
    args = sys.argv[1:]
    if "-v" in args:
        verbose = True
    if "--home" in args:
        HOME = norm("/", args[args.index("--home") + 1])
    while True:
        try:
            serve()
        except KeyboardInterrupt:
            return
        except Exception as e:
            print("uci_bridge:", repr(e), flush=True)
            time.sleep(1)


if __name__ == "__main__":
    main()
