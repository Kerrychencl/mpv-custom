#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""MPV External Danmaku / Subtitle Picker with topmost Windows OpenFileDialog."""
import argparse, os, subprocess, sys

TITLE = '請選擇外部彈幕或字幕檔案 (支援任意不同檔名與路徑)'
TK_TYPES = [
    ('所有彈幕與字幕 (*.xml;*.ass;*.json;*.srt;*.vtt)', ('*.xml', '*.ass', '*.json', '*.srt', '*.vtt')),
    ('Bilibili XML 彈幕 (*.xml)', '*.xml'),
    ('ASS 彈幕與字幕 (*.ass)', '*.ass'),
    ('JSON 彈幕檔案 (*.json)', '*.json'),
    ('SRT/VTT 字幕 (*.srt;*.vtt)', ('*.srt', '*.vtt')),
    ('所有檔案 (*.*)', '*.*'),
]

def pick_tkinter(init_dir):
    try:
        import tkinter as tk
        from tkinter import filedialog
        root = tk.Tk()
        root.attributes('-alpha', 0.0)
        root.attributes('-topmost', True)
        root.geometry('0x0+0+0')
        root.lift(); root.focus_force(); root.update()
        path = filedialog.askopenfilename(parent=root, title=TITLE, initialdir=init_dir, filetypes=TK_TYPES)
        root.destroy()
        return path
    except Exception:
        return None

def pick_powershell(init_dir):
    try:
        safe_dir = str(init_dir).replace("'", "''") if init_dir else ''
        init_ps = f"$f.InitialDirectory = '{safe_dir}'" if safe_dir else ''
        ps = (
            "Add-Type -AssemblyName System.Windows.Forms;"
            f"$f=New-Object System.Windows.Forms.OpenFileDialog;$f.Title='{TITLE}';"
            "$f.Filter='所有彈幕與字幕 (*.xml;*.ass;*.json;*.srt;*.vtt)|*.xml;*.ass;*.json;*.srt;*.vtt|Bilibili XML 彈幕 (*.xml)|*.xml|ASS 彈幕與字幕 (*.ass)|*.ass|所有檔案 (*.*)|*.*';"
            f"{init_ps};$top=New-Object System.Windows.Forms.Form;$top.TopMost=$true;"
            "if($f.ShowDialog($top)-eq'OK'){[Console]::OutputEncoding=[Text.Encoding]::UTF8;Write-Output $f.FileName}"
        )
        res = subprocess.run(['powershell', '-NoProfile', '-Command', ps], capture_output=True, text=True, encoding='utf-8')
        return res.stdout.strip()
    except Exception:
        return None

def main():
    p = argparse.ArgumentParser(description="MPV Danmaku / Subtitle File Picker")
    p.add_argument("candidate", nargs="?", default="")
    p.add_argument("--dir", default="")
    p.add_argument("--out", default="")
    args = p.parse_args()

    cand = (args.dir or args.candidate or "").strip('"\'').rstrip('\\/')
    init_dir = os.path.dirname(cand) if os.path.isfile(cand) else (cand if os.path.isdir(cand) else None)
    path = pick_tkinter(init_dir)
    if path is None:
        path = pick_powershell(init_dir)
    if not path:
        return
    norm = os.path.normpath(path.strip('"\' \t\r\n'))
    if args.out:
        try:
            with open(args.out, "w", encoding="utf-8") as f:
                f.write(norm)
        except Exception:
            pass
    try:
        sys.stdout.write(norm)
        sys.stdout.flush()
    except Exception:
        pass

if __name__ == '__main__':
    main()
