# Render the upstream 「星芒落点」 icon full-bleed for iOS using upstream's own drawing code.
# Usage (repo root): QT_QPA_PLATFORM=offscreen .venv/bin/python ios/Scripts/render_app_icon.py 图标设计/星芒落点/draw_icon.py ios/LinkDownloader/Resources/Assets.xcassets/AppIcon.appiconset/AppIcon.png
# iOS masks the icon itself, so the tile is drawn full-bleed and opaque (no squircle, no border); shapes and colors are upstream's.
import sys, importlib.util
from PySide6.QtCore import QRectF
from PySide6.QtGui import QImage, QPainterPath
spec = importlib.util.spec_from_file_location('draw_icon', sys.argv[1]); d = importlib.util.module_from_spec(spec); spec.loader.exec_module(d)
size = 1024
img = d.new_image(size); p = d.painter(img)
tile = QRectF(0, 0, size, size)
area = QPainterPath(); area.addRect(tile)
d.paint_background(p, tile, area)
spark, tray = d.Glyph(False).path(size, 0, 0)
d.paint_shadow(p, [spark, tray], size)
d.paint_glyph(p, tile, False)
p.end()
assert img.convertToFormat(QImage.Format_RGB32).save(sys.argv[2])
