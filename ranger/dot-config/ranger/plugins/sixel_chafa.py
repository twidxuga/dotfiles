"""Sixel image previews for ranger 1.9.4, drawn with ../sixel_encode.py or chafa.

Works in WezTerm, inside and outside tmux.
Enable with:  set preview_images_method sixel
In tmux, large previews need a bigger input-buffer-size (see tmux.conf).

Neovim's terminal discards image data, so when ranger runs inside Neovim (for
example through ranger.nvim) on X11, this uses ueberzug's overlay instead.
"""
import json
import os
import select
import shutil
import subprocess
import sys
import threading
import time
from collections import OrderedDict

from ranger.container import settings
from ranger.core.actions import Actions
from ranger.core.loader import Loadable
from ranger.core.shared import FileManagerAware
from ranger.ext import img_display
from ranger.gui.widgets.browsercolumn import BrowserColumn


sys.path.append(os.path.dirname(os.path.dirname(os.path.realpath(__file__))))
try:
    import sixel_encode  # 1024 colours; needs Pillow and numpy
except ImportError:
    sixel_encode = None  # chafa alone: 256 colours

# Used in order until one fits tmux's limit: (scale, chafa options).
_CHAFA = (
    (1, ()),
    (1, ("--dither", "none")),
    (0.75, ("--dither", "none")),
    (0.5, ("--dither", "none")),
)


def _size_limit():
    """tmux silently drops an escape sequence larger than its input-buffer-size."""
    if "TMUX" not in os.environ:
        return float("inf")
    try:
        out = subprocess.run(["tmux", "show", "-sv", "input-buffer-size"],
                             stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                             check=False).stdout
        return int(out) - 1000
    except (OSError, ValueError):
        return 1000000


def _chafa(path, width, height, limit):
    """The image drawn by chafa to fit the given cells, or b"" if it can't."""
    for scale, options in _CHAFA:
        size = "{0}x{1}".format(max(1, int(width * scale)), max(1, int(height * scale)))
        out = subprocess.run(
            ["chafa", "-f", "sixel", "--probe", "off", "--animate", "off",
             *options, "-s", size, path],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, check=False).stdout
        start, end = out.find(b"\x1bP"), out.rfind(b"\x1b\\")
        if start < 0 or end < 0:
            break
        if end - start < limit:
            return out[start:end + 2]
    return b""


class Encoders:
    """Encodes images in background processes and remembers recent results.

    A job is (path, mtime, columns, rows, cell size). The newest request goes
    first, and requests that were scrolled past before they started are dropped.
    """
    WORKERS = 2
    CACHE_BYTES = 64 * 1024 * 1024

    def __init__(self):
        self.ready = threading.Condition()
        self.cache = OrderedDict()
        self.size = 0
        self.queue = []
        self.active = set()
        self.threads = []
        self.limit = None

    def get(self, job):
        """The finished image (b"" if it failed), or None if there is none yet."""
        with self.ready:
            data = self.cache.get(job)
            if data is not None:
                self.cache.move_to_end(job)
            return data

    def request(self, jobs):
        """Replace the waiting jobs with these, most urgent first."""
        with self.ready:
            self.queue = [j for j in jobs if j not in self.cache and j not in self.active]
            if self.queue and not self.threads:
                self.threads = [threading.Thread(target=self._run, daemon=True)
                                for _ in range(self.WORKERS)]
                for thread in self.threads:
                    thread.start()
            self.ready.notify_all()

    def wait(self, job, timeout):
        with self.ready:
            if job not in self.cache:
                self.ready.wait(timeout)

    def _run(self):
        process = None
        while True:
            with self.ready:
                while not self.queue:
                    self.ready.wait()
                job = self.queue.pop(0)
                self.active.add(job)
            data = b""
            try:
                process, data = self._encode(process, job)
            except Exception:  # pylint: disable=broad-except
                process = None  # start a new one next time
            with self.ready:
                self.active.discard(job)
                self.cache[job] = data
                self.size += len(data)
                while self.size > self.CACHE_BYTES and len(self.cache) > 1:
                    self.size -= len(self.cache.popitem(last=False)[1])
                self.ready.notify_all()

    def _encode(self, process, job):
        path, _, width, height, cell = job
        if self.limit is None:
            self.limit = _size_limit()
        data = b""
        if sixel_encode and cell:
            if process is None or process.poll() is not None:
                # It ends by itself when ranger does, as its stdin closes.
                process = subprocess.Popen(
                    [sys.executable, sixel_encode.__file__, "--worker"],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL, start_new_session=True)
            try:
                request = json.dumps([path, width * cell[0], height * cell[1]])
                process.stdin.write(request.encode() + b"\n")
                process.stdin.flush()
                size = int(process.stdout.readline())
                data = process.stdout.read(size)
            except (OSError, ValueError):
                process, data = None, b""
        if not data or len(data) >= self.limit:
            data = _chafa(path, width, height, self.limit)
        return process, data


class _Waiter(Loadable):
    """Keeps ranger's main loop turning, without blocking keys, until the wanted
    image can be shown."""

    def __init__(self, displayer):
        super().__init__(self._generate(displayer), "Loading image")
        self.displayer = displayer

    @staticmethod
    def _generate(displayer):
        while displayer.wanted:
            # No spinning indicator: each step would redraw the terminal.
            displayer.fm.loader.status = " "
            delay = displayer.due - time.monotonic()
            if delay > 0:
                time.sleep(min(delay, 0.01))
            elif displayer.encoders.get(displayer.wanted) is None:
                displayer.encoders.request([displayer.wanted])
                displayer.encoders.wait(displayer.wanted, 0.01)
            else:
                displayer.redraw()
                break
            yield
        displayer.waiter = None

    def destroy(self):
        self.displayer.waiter = None


class ChafaSixelDisplayer(img_display.ImageDisplayer, FileManagerAware):
    # Every image costs CPU time here, in tmux and in the terminal. So while keys
    # come faster than QUICK seconds apart, images are neither encoded nor shown
    # until the keys pause for PAUSE seconds.
    QUICK = 0.15
    PAUSE = 0.1
    # tmux is busy for a moment after an image, which delays the next key.
    BUSY = 0.35
    # Restore an image that ranger painted over at most this often.
    REPAIR = 2
    # Once an image is shown, prepare this many more in the direction of travel.
    AHEAD = 2

    def __init__(self):
        self.encoders = Encoders()
        self.wanted = None  # the job to show
        self.due = 0        # when it may be shown
        self.waiter = None
        self.on_screen = False
        self.shown_file = None
        self.last_request = self.last_shown = 0
        self.last_pointer = 0

    def _job(self, path, width, height, cell):
        return path, os.stat(path).st_mtime_ns, width, height, cell

    def _next_images(self, width, height, cell):
        directory = self.fm.thisdir
        files = directory and directory.files
        if not files:
            return
        pointer = directory.pointer
        step = -1 if pointer < self.last_pointer else 1
        self.last_pointer = pointer
        for offset in range(1, self.AHEAD + 1):
            index = pointer + offset * step
            if 0 <= index < len(files) and _is_image(files[index]):
                try:
                    path = files[index].realpath
                    if os.path.getsize(path) < 50000000:
                        yield self._job(path, width, height, cell)
                except OSError:
                    pass

    def draw(self, path, start_x, start_y, width, height):
        if width < 2 or height < 2:
            return
        height -= 1  # an image on the last row could scroll the screen
        cell = sixel_encode and sixel_encode.cell_size()
        try:
            job = self._job(path, width, height, cell)
        except OSError:
            return
        now = time.monotonic()
        if job != self.wanted:
            quick = (now - self.last_request < self.QUICK
                     or now - self.last_shown < self.BUSY)
            self.last_request = now
            self.wanted = job
            self.due = now + self.PAUSE if quick else now
            self.encoders.request([] if quick else [job])
        elif self.on_screen:
            self.due = max(self.due, self.last_shown + self.REPAIR)
        image = self.encoders.get(job)
        if image is None or now < self.due:
            if not self.waiter:
                self.waiter = _Waiter(self)
                self.fm.loader.add(self.waiter)
                # Otherwise ranger now sleeps for idle_delay, unless a key comes.
                self.fm.ui.set_load_mode(True)
            return
        if not image:
            return
        if select.select([sys.stdin], [], [], 0)[0]:
            # Another key is waiting, so this image would be gone at once.
            self.due = now + self.PAUSE
            self.redraw()
            return
        # Save cursor, move, image, restore cursor: one sequence, bypassing the
        # separate buffers of curses and sys.stdout.
        data = b"\x1b7\x1b[%d;%dH" % (start_y + 1, start_x + 1) + image + b"\x1b8"
        sys.stdout.flush()
        while data:
            data = data[os.write(sys.stdout.fileno(), data):]
        self.on_screen = True
        self.shown_file = self.fm.thisfile
        self.last_shown = time.monotonic()
        self.encoders.request(list(self._next_images(width, height, cell)))

    def painted_over(self):
        """tmux drops an image when text changes anywhere on its lines, for
        example when a file appears in a listed directory. Show it again."""
        if self.on_screen and self.fm.thisfile == self.shown_file:
            self.redraw()

    def redraw(self):
        """Have ranger call draw() again once it has painted the text."""
        browser = self.fm.ui.browser
        for pager in (self.fm.ui.pager, browser.pager, browser.columns[-1]):
            if pager:
                pager.need_redraw_image = True

    def clear(self, start_x, start_y, width, height):
        self.wanted = None
        if self.on_screen:
            # Repainting the cells makes tmux and the terminal drop the image.
            self.on_screen = False
            self.fm.ui.win.redrawwin()
            self.fm.ui.win.refresh()

    def quit(self):
        self.clear(0, 0, 0, 0)


# Screen position (0-based row,col) of the Neovim window whose terminal job is one
# of the given pids. The border is part of a float, so step over it.
_NVIM_POS = """luaeval("(function(pids)
for _, w in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
local ok, pid = pcall(vim.api.nvim_buf_get_var, vim.api.nvim_win_get_buf(w), 'terminal_job_pid')
if ok and vim.tbl_contains(pids, pid) then
local i = vim.fn.getwininfo(w)[1]
local p = vim.api.nvim_win_get_position(w)
local b = vim.api.nvim_win_get_config(w).border
local e = (type(b) == 'table' and b[1] ~= '') and 1 or 0
return (p[1] + e + (i.winbar or 0)) .. ',' .. (p[2] + e + i.textoff)
end end return '0,0' end)({%s})")""".replace("\n", " ")


def _ancestors():
    """This process and its parents: the terminal job may be a shell."""
    pids, pid = [], os.getpid()
    while pid > 1 and len(pids) < 8:
        pids.append(str(pid))
        try:
            with open("/proc/%d/stat" % pid) as stat:
                pid = int(stat.read().rsplit(")", 1)[1].split()[1])
        except (OSError, ValueError, IndexError):
            break
    return pids


class NvimUeberzugDisplayer(img_display.UeberzugImageDisplayer):
    """ueberzug positions images relative to the tmux pane, but ranger only knows
    its position inside Neovim's window, so add that window's offset."""

    def draw(self, path, start_x, start_y, width, height):
        row = col = 0
        try:
            out = subprocess.run(
                ["nvim", "--headless", "--server", os.environ["NVIM"], "--remote-expr",
                 _NVIM_POS % ",".join(_ancestors())],
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,  # some versions answer on stderr
                timeout=1, check=False).stdout
            row, col = (int(n) for n in out.decode().strip().split(","))
        except (OSError, ValueError, subprocess.SubprocessError):
            pass  # no answer: draw without the offset
        super().draw(path, start_x + col, start_y + row, width, height)


def _draw_directory(self):
    _ranger_draw_directory(self)
    displayer = self.fm.image_displayer
    if isinstance(displayer, ChafaSixelDisplayer):
        displayer.painted_over()


_ranger_draw_directory = BrowserColumn._draw_directory  # pylint: disable=protected-access
BrowserColumn._draw_directory = _draw_directory  # pylint: disable=protected-access

# scope.sh takes 0.2 s per image just to look for a rotation tag, so answer for it
# when Pillow can tell that the image can be shown as it is.
_EXTENSIONS = {"jpg", "jpeg", "png", "webp", "gif", "bmp", "tif", "tiff", "avif"}


def _is_image(fobj):
    return fobj.is_file and (fobj.extension or "").lower() in _EXTENSIONS


def _get_preview(self, fobj, width, height):
    path = fobj.realpath
    if (sixel_encode and path and path not in self.previews and _is_image(fobj)
            and self.settings.preview_images and self.settings.use_preview_script
            and self.settings.preview_images_method == "sixel"):
        try:
            with sixel_encode.Image.open(path) as image:
                if image.getexif().get(0x0112, 1) == 1:
                    self.previews[path] = {"loading": False, "directimagepreview": True}
        except Exception:  # pylint: disable=broad-except
            pass  # leave it to scope.sh
    return _ranger_get_preview(self, fobj, width, height)


_ranger_get_preview = Actions.get_preview
Actions.get_preview = _get_preview

if os.environ.get("NVIM") and os.environ.get("DISPLAY") and shutil.which("ueberzug"):
    img_display.register_image_displayer("sixel")(NvimUeberzugDisplayer)
else:
    img_display.register_image_displayer("sixel")(ChafaSixelDisplayer)

_ALLOWED = settings.ALLOWED_VALUES["preview_images_method"]
if "sixel" not in _ALLOWED:
    _ALLOWED.append("sixel")
