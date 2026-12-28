"""The menu bar icon is a single-colour template image; the app icon stays as it is."""

import os
import unittest
from unittest import mock

os.environ.setdefault("QT_QPA_PLATFORM", "offscreen")

from PySide6.QtCore import QSize
from PySide6.QtWidgets import QApplication

from apple.macos.adapters import menu_bar_icon


class MenuBarIconTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.app = QApplication.instance() or QApplication([])

    def test_template_with_normal_and_retina_sizes(self):
        icon = menu_bar_icon.icon()
        self.assertTrue(icon.isMask())
        self.assertEqual(sorted(s.height() for s in icon.availableSizes()), [18, 36])

    def test_only_black_on_transparent_and_nothing_cut_off(self):
        for side in (18, 36):
            image = menu_bar_icon.icon().pixmap(QSize(side, side), 1.0).toImage()
            self.assertEqual(image.width(), side)
            pixels = {(x, y): image.pixelColor(x, y) for x in range(side) for y in range(side)}
            self.assertTrue(any(c.alpha() == 255 for c in pixels.values()))
            for (x, y), color in pixels.items():
                if color.alpha():
                    self.assertEqual((color.red(), color.green(), color.blue()), (0, 0, 0))
                    self.assertTrue(0 < x < side - 1 and 0 < y < side - 1, (side, x, y))

    def test_as_high_as_the_system_icons_beside_it(self):
        image = menu_bar_icon.icon().pixmap(QSize(36, 36), 1.0).toImage()
        rows = [y for y in range(36) if any(image.pixelColor(x, y).alpha() > 127 for x in range(36))]
        self.assertTrue(12.5 <= (rows[-1] - rows[0] + 1) / 2 <= 13.5, rows)

    def test_install_replaces_only_an_existing_tray_icon(self):
        class Window:
            available = True

            def _setup_tray(self):
                self.tray = mock.Mock() if self.available else None

        menu_bar_icon.install(Window)
        window = Window()
        window._setup_tray()
        self.assertTrue(window.tray.setIcon.call_args.args[0].isMask())
        window.available = False
        window._setup_tray()
        self.assertIsNone(window.tray)


if __name__ == "__main__":
    unittest.main()
