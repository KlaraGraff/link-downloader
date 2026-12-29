"""Single-colour menu bar icon: the app icon's burst, arrow and line, simplified to outline strokes.

Drawn like the system symbols beside it: one stroke weight, few details, 13.5 pt high. It is a template (mask)
image, so macOS picks its colour together with the other menu bar icons; the app never chooses one.
"""

import math

from PySide6.QtCore import QPointF, Qt
from PySide6.QtGui import QColor, QIcon, QPainter, QPen, QPixmap, QPolygonF

# Qt fits menu bar icons into 18 pt and picks the pixmap by its pixel height: one per screen scale.
GRID = 18
SCALES = (1, 2)

STROKE = 1.5
# The stem's centre is off by a quarter point, so its edges fall on whole Retina pixels.
CENTER = QPointF(9.25, 7)
# Direction in degrees (clockwise from the right) and length in points.
RAYS = ((188, 5), (222, 4.9), (270, 5), (318, 4.9), (352, 5))
TIP = QPointF(9.25, 12.05)
HEAD = 2.4
LINE = (QPointF(6, 14.75), QPointF(12.5, 14.75))


def _pixmap(scale):
    pixmap = QPixmap(GRID * scale, GRID * scale)
    pixmap.fill(Qt.GlobalColor.transparent)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    painter.scale(scale, scale)
    painter.setPen(QPen(QColor(0, 0, 0), STROKE, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap,
                        Qt.PenJoinStyle.RoundJoin))
    for angle, length in RAYS:
        reach = length - STROKE / 2      # the round cap adds the rest
        radians = math.radians(angle)
        painter.drawLine(CENTER, CENTER + QPointF(math.cos(radians), math.sin(radians)) * reach)
    painter.drawLine(CENTER, TIP)
    painter.drawPolyline(QPolygonF([TIP + QPointF(-HEAD, -HEAD), TIP, TIP + QPointF(HEAD, -HEAD)]))
    painter.drawLine(*LINE)
    painter.end()
    return pixmap


def icon():
    result = QIcon()
    for scale in SCALES:
        result.addPixmap(_pixmap(scale))
    result.setIsMask(True)
    return result


def install(window_class):
    setup_tray = window_class._setup_tray

    def mac_setup_tray(self):
        setup_tray(self)
        if self.tray:
            self.tray.setIcon(icon())

    window_class._setup_tray = mac_setup_tray
