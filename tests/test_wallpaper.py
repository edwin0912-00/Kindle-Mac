#!/usr/bin/env python3
"""Tests for kindle-wallpaper processing logic."""
import os
import shutil
import tempfile
import unittest
import importlib.util
from importlib.machinery import SourceFileLoader
from PIL import Image

bin_path = os.path.join(os.path.dirname(__file__), "..", "bin", "kindle-wallpaper")
loader = SourceFileLoader("kindle_wallpaper", bin_path)
spec = importlib.util.spec_from_loader(loader.name, loader)
kw = importlib.util.module_from_spec(spec)
loader.exec_module(kw)


class TestWallpaperProcessing(unittest.TestCase):
    def setUp(self):
        self.test_dir = tempfile.mkdtemp()

    def tearDown(self):
        shutil.rmtree(self.test_dir)

    def test_single_image_process(self):
        img_path = os.path.join(self.test_dir, "test.png")
        im = Image.new("RGB", (1920, 1080), color=(150, 100, 50))
        im.save(img_path)

        out_path = os.path.join(self.test_dir, "out.png")
        kw.process_image(img_path, out_path, contrast=1.35, dither=True, fit_mode="crop")

        self.assertTrue(os.path.exists(out_path))
        with Image.open(out_path) as res:
            self.assertEqual(res.size, (1236, 1648))
            self.assertEqual(res.mode, "L")

    def test_gif_frame_extraction(self):
        gif_path = os.path.join(self.test_dir, "anim.gif")
        frames = [Image.new("RGB", (500, 500), color=(i * 60, 120, 200)) for i in range(3)]
        frames[0].save(gif_path, save_all=True, append_images=frames[1:], duration=100, loop=0)

        out_dir = os.path.join(self.test_dir, "gif_out")
        os.makedirs(out_dir, exist_ok=True)
        count = kw.process_gif(gif_path, out_dir, contrast=1.35, dither=True, fit_mode="crop")

        self.assertEqual(count, 3)
        for i in range(3):
            p = os.path.join(out_dir, f"anim_frame_{i:03d}.png")
            self.assertTrue(os.path.exists(p))
            with Image.open(p) as res:
                self.assertEqual(res.size, (1236, 1648))
                self.assertEqual(res.mode, "L")


if __name__ == "__main__":
    unittest.main()
