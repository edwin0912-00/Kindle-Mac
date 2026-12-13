#!/usr/bin/env python3
import os
from PIL import Image, ImageDraw, ImageFont

WIDTH = 1236
HEIGHT = 420
BG_COLOR = 248       # Light gray e-ink background
KEY_BG = 255         # White keys
KEY_ACTIVE_BG = 180  # Darker for active/special keys
TEXT_COLOR = 0       # Crisp black text
BORDER_COLOR = 80    # Dark gray border

FONT_PATH = "/System/Library/Fonts/Supplemental/Arial Bold.ttf"
if not os.path.exists(FONT_PATH):
    FONT_PATH = "/System/Library/Fonts/Helvetica.ttc"

font_key = ImageFont.truetype(FONT_PATH, 28)
font_label = ImageFont.truetype(FONT_PATH, 20)
font_mode = ImageFont.truetype(FONT_PATH, 18)

LAYOUTS = {
    ("en", False): [
        # Row 0
        [("Esc", 82, "esc"), ("1", 78, "1"), ("2", 78, "2"), ("3", 78, "3"), ("4", 78, "4"),
         ("5", 78, "5"), ("6", 78, "6"), ("7", 78, "7"), ("8", 78, "8"), ("9", 78, "9"),
         ("0", 78, "0"), ("-", 78, "-"), ("=", 78, "="), ("Bksp", 128, "backspace")],
        # Row 1
        [("Tab", 100, "tab"), ("q", 78, "q"), ("w", 78, "w"), ("e", 78, "e"), ("r", 78, "r"),
         ("t", 78, "t"), ("y", 78, "y"), ("u", 78, "u"), ("i", 78, "i"), ("o", 78, "o"),
         ("p", 78, "p"), ("[", 78, "["), ("]", 78, "]"), ("\\", 110, "\\")],
        # Row 2
        [("Ctrl", 100, "ctrl"), ("a", 78, "a"), ("s", 78, "s"), ("d", 78, "d"), ("f", 78, "f"),
         ("g", 78, "g"), ("h", 78, "h"), ("j", 78, "j"), ("k", 78, "k"), ("l", 78, "l"),
         (";", 78, ";"), ("'", 78, "'"), ("Enter", 190, "enter")],
        # Row 3
        [("Shift", 130, "shift"), ("z", 78, "z"), ("x", 78, "x"), ("c", 78, "c"), ("v", 78, "v"),
         ("b", 78, "b"), ("n", 78, "n"), ("m", 78, "m"), (",", 78, ","), (".", 78, "."),
         ("/", 78, "/"), ("Up", 80, "up"), ("Shift", 138, "shift")],
        # Row 4 (Clean space row)
        [("Hide", 110, "hide"), ("Cmd", 85, "cmd"), ("Opt", 80, "opt"), ("EN", 80, "lang"),
         ("Space", 450, "space"), ("<", 75, "left"), ("Down", 75, "down"), (">", 75, "right"),
         (".", 75, ".")]
    ],
    ("en", True): [
        # Row 0
        [("Esc", 82, "esc"), ("!", 78, "!"), ("@", 78, "@"), ("#", 78, "#"), ("$", 78, "$"),
         ("%", 78, "%"), ("^", 78, "^"), ("&", 78, "&"), ("*", 78, "*"), ("(", 78, "("),
         (")", 78, ")"), ("_", 78, "_"), ("+", 78, "+"), ("Bksp", 128, "backspace")],
        # Row 1
        [("Tab", 100, "tab"), ("Q", 78, "Q"), ("W", 78, "W"), ("E", 78, "E"), ("R", 78, "R"),
         ("T", 78, "T"), ("Y", 78, "Y"), ("U", 78, "U"), ("I", 78, "I"), ("O", 78, "O"),
         ("P", 78, "P"), ("{", 78, "{"), ("}", 78, "}"), ("|", 110, "|")],
        # Row 2
        [("Ctrl", 100, "ctrl"), ("A", 78, "A"), ("S", 78, "S"), ("D", 78, "D"), ("F", 78, "F"),
         ("G", 78, "G"), ("H", 78, "H"), ("J", 78, "J"), ("K", 78, "K"), ("L", 78, "L"),
         (":", 78, ":"), ('"', 78, '"'), ("Enter", 190, "enter")],
        # Row 3
        [("SHIFT", 130, "shift"), ("Z", 78, "Z"), ("X", 78, "X"), ("C", 78, "C"), ("V", 78, "V"),
         ("B", 78, "B"), ("N", 78, "N"), ("M", 78, "M"), ("<", 78, "<"), (">", 78, ">"),
         ("?", 78, "?"), ("Up", 80, "up"), ("SHIFT", 138, "shift")],
        # Row 4
        [("Hide", 110, "hide"), ("Cmd", 85, "cmd"), ("Opt", 80, "opt"), ("EN", 80, "lang"),
         ("Space", 450, "space"), ("<", 75, "left"), ("Down", 75, "down"), (">", 75, "right"),
         ("?", 75, "?")]
    ],
    ("ua", False): [
        # Row 0
        [("Esc", 82, "esc"), ("1", 78, "1"), ("2", 78, "2"), ("3", 78, "3"), ("4", 78, "4"),
         ("5", 78, "5"), ("6", 78, "6"), ("7", 78, "7"), ("8", 78, "8"), ("9", 78, "9"),
         ("0", 78, "0"), ("-", 78, "-"), ("=", 78, "="), ("Bksp", 128, "backspace")],
        # Row 1
        [("Tab", 90, "tab"), ("й", 74, "й"), ("ц", 74, "ц"), ("у", 74, "у"), ("к", 74, "к"),
         ("е", 74, "е"), ("н", 74, "н"), ("г", 74, "г"), ("ш", 74, "ш"), ("щ", 74, "щ"),
         ("з", 74, "з"), ("х", 74, "х"), ("ї", 74, "ї"), ("ґ", 74, "ґ"), ("\\", 80, "\\")],
        # Row 2
        [("Ctrl", 95, "ctrl"), ("ф", 75, "ф"), ("і", 75, "і"), ("в", 75, "в"), ("а", 75, "а"),
         ("п", 75, "п"), ("р", 75, "р"), ("о", 75, "о"), ("л", 75, "л"), ("д", 75, "д"),
         ("ж", 75, "ж"), ("є", 75, "є"), ("'", 75, "'"), ("Enter", 155, "enter")],
        # Row 3
        [("Shift", 125, "shift"), ("я", 76, "я"), ("ч", 76, "ч"), ("с", 76, "с"), ("м", 76, "м"),
         ("и", 76, "и"), ("т", 76, "т"), ("ь", 76, "ь"), ("б", 76, "б"), ("ю", 76, "ю"),
         (".", 76, "."), ("Up", 80, "up"), ("Shift", 135, "shift")],
        # Row 4
        [("Hide", 110, "hide"), ("Cmd", 85, "cmd"), ("Opt", 80, "opt"), ("UA", 80, "lang"),
         ("Space", 450, "space"), ("<", 75, "left"), ("Down", 75, "down"), (">", 75, "right"),
         (",", 75, ",")]
    ],
    ("ua", True): [
        # Row 0
        [("Esc", 82, "esc"), ("!", 78, "!"), ('"', 78, '"'), ("№", 78, "№"), (";", 78, ";"),
         ("%", 78, "%"), (":", 78, ":"), ("?", 78, "?"), ("*", 78, "*"), ("(", 78, "("),
         (")", 78, ")"), ("_", 78, "_"), ("+", 78, "+"), ("Bksp", 128, "backspace")],
        # Row 1
        [("Tab", 90, "tab"), ("Й", 74, "Й"), ("Ц", 74, "Ц"), ("У", 74, "У"), ("К", 74, "К"),
         ("Е", 74, "Е"), ("Н", 74, "Н"), ("Г", 74, "Г"), ("Ш", 74, "Ш"), ("Щ", 74, "Щ"),
         ("З", 74, "З"), ("Х", 74, "Х"), ("Ї", 74, "Ї"), ("Ґ", 74, "Ґ"), ("/", 80, "/")],
        # Row 2
        [("Ctrl", 95, "ctrl"), ("Ф", 75, "Ф"), ("І", 75, "І"), ("В", 75, "В"), ("А", 75, "А"),
         ("П", 75, "П"), ("Р", 75, "Р"), ("О", 75, "О"), ("Л", 75, "Л"), ("Д", 75, "Д"),
         ("Ж", 75, "Ж"), ("Є", 75, "Є"), ("'", 75, "'"), ("Enter", 155, "enter")],
        # Row 3
        [("SHIFT", 125, "shift"), ("Я", 76, "Я"), ("Ч", 76, "Ч"), ("С", 76, "С"), ("М", 76, "М"),
         ("И", 76, "И"), ("Т", 76, "Т"), ("Ь", 76, "Ь"), ("Б", 76, "Б"), ("Ю", 76, "Ю"),
         (",", 76, ","), ("Up", 80, "up"), ("SHIFT", 135, "shift")],
        # Row 4
        [("Hide", 110, "hide"), ("Cmd", 85, "cmd"), ("Opt", 80, "opt"), ("UA", 80, "lang"),
         ("Space", 450, "space"), ("<", 75, "left"), ("Down", 75, "down"), (">", 75, "right"),
         ("!", 75, "!")]
    ]
}

def render_layout(rows, filename):
    img = Image.new("L", (WIDTH, HEIGHT), color=BG_COLOR)
    draw = ImageDraw.Draw(img)
    draw.line([(0, 0), (WIDTH, 0)], fill=BORDER_COLOR, width=4)
    key_map = []
    y_start = 12
    row_height = 74
    row_gap = 8

    for r_idx, row in enumerate(rows):
        y = y_start + r_idx * (row_height + row_gap)
        h = row_height
        total_row_w = sum(k[1] for k in row) + (len(row) - 1) * 6
        cur_x = (WIDTH - total_row_w) // 2

        for item in row:
            label, w, action = item[0], item[1], item[2]
            x0 = cur_x
            y0 = y
            x1 = cur_x + w
            y1 = y + h
            is_special = action in ("esc", "backspace", "tab", "enter", "ctrl", "shift", "hide", "cmd", "opt", "lang")
            bg = KEY_ACTIVE_BG if (action == "shift" and "SHIFT" in label) else (235 if is_special else KEY_BG)

            draw.rounded_rectangle([x0, y0, x1, y1], radius=8, fill=bg, outline=BORDER_COLOR, width=2)
            draw.line([(x0 + 4, y1 + 1), (x1 - 4, y1 + 1)], fill=120, width=1)

            f = font_label if len(label) > 2 else font_key
            bbox = draw.textbbox((0, 0), label, font=f)
            tw = bbox[2] - bbox[0]
            th = bbox[3] - bbox[1]
            tx = x0 + (w - tw) // 2
            ty = y0 + (h - th) // 2 - 2

            draw.text((tx, ty), label, fill=TEXT_COLOR, font=f)
            key_map.append({"r": r_idx, "x0": x0, "y0": y0, "x1": x1, "y1": y1, "label": label, "action": action})
            cur_x += w + 6

    img.save(filename)
    return key_map

if __name__ == "__main__":
    out_dir = os.path.dirname(os.path.abspath(__file__))
    maps = {}
    for (lang, shift), rows in LAYOUTS.items():
        fname = f"kb_{lang}_{'shift' if shift else 'normal'}.png"
        path = os.path.join(out_dir, fname)
        kmap = render_layout(rows, path)
        maps[f"{lang}_{'shift' if shift else 'normal'}"] = kmap

    lua_path = os.path.join(out_dir, "kb_layout.lua")
    with open(lua_path, "w") as f:
        f.write("-- Auto-generated keyboard hitboxes for Kindle Paperwhite 5\n")
        f.write("local M = {}\n\n")
        for key, klist in maps.items():
            f.write(f"M['{key}'] = {{\n")
            for k in klist:
                act = k['action'].replace('\\', '\\\\').replace('"', '\\"')
                lbl = k['label'].replace('\\', '\\\\').replace('"', '\\"')
                f.write(f"    {{ x0={k['x0']}, y0={k['y0']}, x1={k['x1']}, y1={k['y1']}, action=\"{act}\", label=\"{lbl}\" }},\n")
            f.write("}\n\n")
        f.write("return M\n")
    print(f"Generated {lua_path}")
