"""The window the stream test streams: a colour nothing else on the desktop has,
something always moving, and a title that says which keys arrived.

Every key event goes in the file named on the command line as well, as it came.

F9 puts its keyboard on the French layout, F11 on the Russian one, as if the PC
were set to them, and F8 back on the US one. Not F10: it opens the window's
menu, which swallows the next key."""

import ctypes
import sys
import tkinter

COLOUR = "#c81e5a"
SIZE = 400

root = tkinter.Tk()
root.title("SolStreamTest ready")
root.geometry(f"{SIZE}x{SIZE}+120+90")
root.attributes("-topmost", True)
canvas = tkinter.Canvas(root, width=SIZE, height=SIZE, bg=COLOUR, highlightthickness=0)
canvas.pack(fill="both", expand=True)
block = canvas.create_rectangle(0, SIZE - 60, 60, SIZE, fill="white", outline="")
keys = []
log = open(sys.argv[1], "w", encoding="utf-8", buffering=1)
LAYOUTS = {"F8": "00000409", "F9": "0000040C", "F11": "00000419"}


def note(event):
    layout = ctypes.windll.user32.GetKeyboardLayout(0) & 0xFFFFFFFF
    print(event.type, event.keycode, event.keysym, hex(event.state), hex(layout), file=log)


def pressed(event):
    note(event)
    # 0x4 is Control. Its letter is taken from the key, since the character
    # that comes with it is a control code.
    name = event.keysym if not event.state & 0x4 else "ctrl+" + chr(event.keycode).lower()
    if event.keysym.startswith(("Control", "Shift", "Alt")):
        return
    if name in LAYOUTS:
        # KLF_ACTIVATE | KLF_SUBSTITUTE_OK, for this window's thread.
        ctypes.windll.user32.LoadKeyboardLayoutW(LAYOUTS[name], 0x3)
    keys.append(name)
    root.title("SolStreamTest " + " ".join(keys))


def move(step=0):
    x = (step * 8) % (SIZE - 60)
    canvas.coords(block, x, SIZE - 60, x + 60, SIZE)
    root.after(33, move, step + 1)


root.bind("<KeyPress>", pressed)
root.bind("<KeyRelease>", note)
root.bind("<FocusOut>", lambda event: print("focus out", file=log))
root.bind("<Button-1>", lambda event: root.focus_force())
move()
root.mainloop()
