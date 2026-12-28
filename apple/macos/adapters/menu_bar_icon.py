"""Single-colour menu bar icon: the app icon's burst, arrow and line without the coloured tile.

It is a template (mask) image, so macOS picks the colour for light, dark and highlighted menu bars.
"""

import math

from PySide6.QtCore import QPointF, QRectF, Qt
from PySide6.QtGui import QColor, QIcon, QPainter, QPen, QPixmap, QPolygonF

# Qt fits menu bar icons into 18 pt and picks the pixmap by its pixel height: one per screen scale.
GRID = 18
SCALES = (1, 2)

CENTER = QPointF(9, 7.4)
RAY_WIDTH = 1.3
# Direction in degrees (clockwise from the right) and length in points, measured on app/icon.ico.
RAYS = ((270, 6.3), (302, 4.6), (343, 5.8), (18, 4.4), (53, 4.0), (128, 3.8), (163, 5.8), (198, 4.3), (232, 6.2))
ARROW = QPolygonF([QPointF(6.9, 11.9), QPointF(11.1, 11.9), QPointF(9, 13.9)])
LINE = QRectF(5.25, 15.5, 7.5, 1.5)


def _pixmap(scale):
    pixmap = QPixmap(GRID * scale, GRID * scale)
    pixmap.fill(Qt.GlobalColor.transparent)
    black = QColor(0, 0, 0)
    painter = QPainter(pixmap)
    painter.setRenderHint(QPainter.RenderHint.Antialiasing)
    painter.scale(scale, scale)
    painter.setPen(QPen(black, RAY_WIDTH, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap))
    for angle, length in RAYS:
        reach = length - RAY_WIDTH / 2      # the round cap adds the rest
        radians = math.radians(angle)
        painter.drawLine(CENTER, CENTER + QPointF(math.cos(radians), math.sin(radians)) * reach)
    painter.drawLine(CENTER, QPointF(CENTER.x(), ARROW[0].y()))
    painter.setBrush(black)
    painter.setPen(QPen(black, 0.8, Qt.PenStyle.SolidLine, Qt.PenCapStyle.RoundCap, Qt.PenJoinStyle.RoundJoin))
    painter.drawPolygon(ARROW)
    painter.setPen(Qt.PenStyle.NoPen)
    painter.drawRoundedRect(LINE, LINE.height() / 2, LINE.height() / 2)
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
